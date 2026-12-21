defmodule Waarn.Provider.Vertex do
  @behaviour Waarn.Provider

  require Logger

  alias Waarn.CloudAuth.GcpTokenCache
  alias Waarn.Security

  @cloud_platform_scope "https://www.googleapis.com/auth/cloud-platform"

  @impl true
  def chat_completion(deployment, params) do
    with {:ok, token} <- fetch_access_token(deployment),
         {:ok, url} <- vertex_url(deployment, ":generateContent") do
      body = translate_chat_request(params)

      case Waarn.Security.pinned_post(url, req_options(deployment, token, json: body)) do
        {:ok, %Req.Response{status: status, body: resp_body}} when status in 200..299 ->
          {:ok, translate_chat_response(resp_body, deployment.model_name)}

        {:ok, %Req.Response{status: status, body: resp_body}} ->
          {:error, {:upstream_error, status, resp_body}}

        {:error, reason} ->
          {:error, {:transport_error, reason}}
      end
    end
  end

  @impl true
  def chat_completion_stream(deployment, params, acc, on_chunk) when is_function(on_chunk, 2) do
    with {:ok, token} <- fetch_access_token(deployment),
         {:ok, url} <- vertex_url(deployment, ":streamGenerateContent?alt=sse") do
      body = translate_chat_request(params)
      completion_id = generate_id("chatcmpl")
      created = System.system_time(:second)

      into_fun = fn {:data, chunk}, {req, resp} ->
        if resp.status in 200..299 do
          buffer = Req.Response.get_private(resp, :sse_buffer, "") <> chunk
          current_acc = Req.Response.get_private(resp, :stream_acc, acc)
          {events, rest} = split_sse_events(buffer)

          result =
            Enum.reduce_while(events, {:ok, current_acc}, fn event, {:ok, inner_acc} ->
              case translate_sse_event(event, completion_id, created, deployment.model_name) do
                nil ->
                  {:cont, {:ok, inner_acc}}

                frame ->
                  case on_chunk.(frame, inner_acc) do
                    {:ok, next_acc} -> {:cont, {:ok, next_acc}}
                    {:error, reason} -> {:halt, {:error, reason}}
                  end
              end
            end)

          resp = Req.Response.put_private(resp, :sse_buffer, rest)

          case result do
            {:ok, next_acc} ->
              {:cont, {req, Req.Response.put_private(resp, :stream_acc, next_acc)}}

            {:error, _} ->
              {:halt, {req, resp}}
          end
        else
          err_body = Req.Response.get_private(resp, :error_body, "") <> chunk
          {:cont, {req, Req.Response.put_private(resp, :error_body, err_body)}}
        end
      end

      case Waarn.Security.pinned_post(
             url,
             req_options(deployment, token, json: body, into: into_fun)
           ) do
        {:ok, %Req.Response{status: status} = resp} when status in 200..299 ->
          final_acc = Req.Response.get_private(resp, :stream_acc, acc)

          case on_chunk.("data: [DONE]\n\n", final_acc) do
            {:ok, done_acc} -> {:ok, done_acc}
            {:error, _} -> {:ok, final_acc}
          end

        {:ok, %Req.Response{status: status} = resp} ->
          raw = Req.Response.get_private(resp, :error_body, "")
          {:error, {:upstream_error, status, decode_json_or_raw(raw)}}

        {:error, reason} ->
          {:error, {:transport_error, reason}}
      end
    end
  end

  @impl true
  def embeddings(deployment, params) do
    with {:ok, token} <- fetch_access_token(deployment),
         {:ok, url} <- vertex_url(deployment, ":predict") do
      inputs = normalize_embedding_inputs(Map.get(params, "input"))
      instances = Enum.map(inputs, fn text -> %{"content" => text} end)

      case Waarn.Security.pinned_post(
             url,
             req_options(deployment, token, json: %{"instances" => instances})
           ) do
        {:ok, %Req.Response{status: status, body: resp_body}} when status in 200..299 ->
          {:ok, translate_embeddings_response(resp_body, deployment.model_name)}

        {:ok, %Req.Response{status: status, body: resp_body}} ->
          {:error, {:upstream_error, status, resp_body}}

        {:error, reason} ->
          {:error, {:transport_error, reason}}
      end
    end
  end

  @impl true
  def image_generation(deployment, params) do
    with {:ok, token} <- fetch_access_token(deployment),
         {:ok, url} <- vertex_url(deployment, ":predict") do
      body = %{
        "instances" => [%{"prompt" => Map.get(params, "prompt", "")}],
        "parameters" => %{"sampleCount" => Map.get(params, "n", 1)}
      }

      case Waarn.Security.pinned_post(url, req_options(deployment, token, json: body)) do
        {:ok, %Req.Response{status: status, body: resp_body}} when status in 200..299 ->
          data =
            resp_body
            |> Map.get("predictions", [])
            |> Enum.map(fn pred -> %{"b64_json" => pred["bytesBase64Encoded"]} end)

          {:ok, %{"created" => System.system_time(:second), "data" => data}}

        {:ok, %Req.Response{status: status, body: resp_body}} ->
          {:error, {:upstream_error, status, resp_body}}

        {:error, reason} ->
          {:error, {:transport_error, reason}}
      end
    end
  end

  def translate_chat_request(params) do
    messages = Map.get(params, "messages", [])
    {system_parts, conversation_messages} = extract_system_messages(messages)

    contents =
      conversation_messages
      |> Enum.map(&translate_message/1)
      |> Enum.reject(&is_nil/1)

    generation_config = build_generation_config(params)

    %{"contents" => contents}
    |> maybe_put("systemInstruction", build_system_instruction(system_parts))
    |> maybe_put("generationConfig", generation_config)
    |> maybe_put("tools", translate_tools(params["tools"]))
    |> maybe_put("toolConfig", translate_tool_choice(params["tool_choice"]))
  end

  def translate_chat_response(resp_body, model_name) do
    candidates = Map.get(resp_body, "candidates", [])
    usage = Map.get(resp_body, "usageMetadata", %{})

    choices =
      candidates
      |> Enum.with_index()
      |> Enum.map(fn {candidate, idx} ->
        {text, tool_calls} = extract_candidate_parts(candidate)

        message =
          %{"role" => "assistant", "content" => text}
          |> maybe_put("tool_calls", if(tool_calls == [], do: nil, else: tool_calls))

        %{
          "index" => idx,
          "message" => message,
          "finish_reason" => map_finish_reason(candidate["finishReason"], tool_calls)
        }
      end)

    %{
      "id" => generate_id("chatcmpl"),
      "object" => "chat.completion",
      "created" => System.system_time(:second),
      "model" => model_name,
      "choices" => choices,
      "usage" => translate_usage(usage)
    }
  end

  defp translate_sse_event(event, completion_id, created, model_name) do
    case String.trim(event) do
      "data: " <> json_str ->
        case Jason.decode(json_str) do
          {:ok, decoded} when is_map(decoded) ->
            chunk_payload = build_stream_chunk(decoded, completion_id, created, model_name)
            "data: " <> Jason.encode!(chunk_payload) <> "\n\n"

          _ ->
            nil
        end

      _ ->
        nil
    end
  end

  defp build_stream_chunk(decoded, completion_id, created, model_name) do
    candidates = Map.get(decoded, "candidates", [])

    choices =
      candidates
      |> Enum.with_index()
      |> Enum.map(fn {candidate, idx} ->
        {text, tool_calls} = extract_candidate_parts(candidate)

        delta =
          %{"role" => "assistant"}
          |> maybe_put("content", text)
          |> maybe_put("tool_calls", if(tool_calls == [], do: nil, else: tool_calls))

        %{
          "index" => idx,
          "delta" => delta,
          "finish_reason" => map_finish_reason(candidate["finishReason"], tool_calls)
        }
      end)

    %{
      "id" => completion_id,
      "object" => "chat.completion.chunk",
      "created" => created,
      "model" => model_name,
      "choices" => choices
    }
    |> maybe_put("usage", maybe_translate_usage(decoded["usageMetadata"]))
  end

  defp translate_embeddings_response(resp_body, model_name) do
    predictions = Map.get(resp_body, "predictions", [])

    {data, total_tokens} =
      predictions
      |> Enum.with_index()
      |> Enum.map_reduce(0, fn {pred, idx}, acc ->
        embedding = get_in(pred, ["embeddings", "values"]) || []
        tokens = get_in(pred, ["embeddings", "statistics", "token_count"]) || 0

        item = %{
          "object" => "embedding",
          "index" => idx,
          "embedding" => embedding
        }

        {item, acc + trunc(tokens)}
      end)

    %{
      "object" => "list",
      "data" => data,
      "model" => model_name,
      "usage" => %{
        "prompt_tokens" => total_tokens,
        "total_tokens" => total_tokens
      }
    }
  end

  defp extract_system_messages(messages) do
    Enum.split_with(messages, fn msg -> msg["role"] in ["system", "developer"] end)
  end

  defp build_system_instruction([]), do: nil

  defp build_system_instruction(system_msgs) do
    parts =
      system_msgs
      |> Enum.flat_map(fn msg -> content_to_parts(msg["content"]) end)

    %{"parts" => parts}
  end

  defp translate_message(%{"role" => "user", "content" => content}) do
    %{"role" => "user", "parts" => content_to_parts(content)}
  end

  defp translate_message(%{"role" => "assistant"} = msg) do
    text_parts = content_to_parts(msg["content"])

    tool_parts =
      msg
      |> Map.get("tool_calls", [])
      |> Enum.map(fn tc ->
        fn_obj = tc["function"] || %{}
        args = decode_tool_args(fn_obj["arguments"])
        %{"functionCall" => %{"name" => fn_obj["name"], "args" => args}}
      end)

    %{"role" => "model", "parts" => text_parts ++ tool_parts}
  end

  defp translate_message(%{"role" => "tool"} = msg) do
    response =
      case msg["content"] do
        content when is_binary(content) ->
          case Jason.decode(content) do
            {:ok, map} when is_map(map) -> map
            _ -> %{"result" => content}
          end

        content when is_map(content) ->
          content

        other ->
          %{"result" => other}
      end

    %{
      "role" => "user",
      "parts" => [
        %{
          "functionResponse" => %{
            "name" => msg["name"] || msg["tool_call_id"] || "tool",
            "response" => response
          }
        }
      ]
    }
  end

  defp translate_message(_), do: nil

  defp content_to_parts(nil), do: []
  defp content_to_parts(""), do: []
  defp content_to_parts(text) when is_binary(text), do: [%{"text" => text}]

  defp content_to_parts(parts) when is_list(parts) do
    parts
    |> Enum.map(fn
      %{"type" => "text", "text" => text} ->
        %{"text" => text}

      %{"type" => "image_url", "image_url" => %{"url" => "data:" <> rest}} ->
        case String.split(rest, ";base64,", parts: 2) do
          [mime, b64] -> %{"inlineData" => %{"mimeType" => mime, "data" => b64}}
          _ -> nil
        end

      %{"type" => "image_url", "image_url" => %{"url" => url}} ->
        %{"fileData" => %{"fileUri" => url}}

      _ ->
        nil
    end)
    |> Enum.reject(&is_nil/1)
  end

  defp build_generation_config(params) do
    config =
      %{}
      |> maybe_put("temperature", params["temperature"])
      |> maybe_put("topP", params["top_p"])
      |> maybe_put("maxOutputTokens", params["max_tokens"] || params["max_completion_tokens"])
      |> maybe_put("stopSequences", normalize_stop(params["stop"]))
      |> maybe_put_response_format(params["response_format"])
      |> maybe_put_thinking_config(params)

    if map_size(config) == 0, do: nil, else: config
  end

  defp maybe_put_thinking_config(config, params) do
    effort = params["reasoning_effort"] || get_in(params, ["reasoning", "effort"])

    case normalize_thinking_level(effort) do
      nil -> config
      level -> Map.put(config, "thinkingConfig", %{"thinkingLevel" => level})
    end
  end

  defp normalize_thinking_level(level) when is_binary(level) do
    case level |> String.trim() |> String.upcase() do
      "" -> nil
      normalized -> normalized
    end
  end

  defp normalize_thinking_level(_), do: nil

  defp maybe_put_response_format(config, %{"type" => "json_object"}) do
    Map.put(config, "responseMimeType", "application/json")
  end

  defp maybe_put_response_format(config, %{
         "type" => "json_schema",
         "json_schema" => %{"schema" => schema}
       }) do
    config
    |> Map.put("responseMimeType", "application/json")
    |> Map.put("responseSchema", schema)
  end

  defp maybe_put_response_format(config, _), do: config

  defp translate_tools(nil), do: nil
  defp translate_tools([]), do: nil

  defp translate_tools(tools) when is_list(tools) do
    declarations =
      tools
      |> Enum.map(fn
        %{"type" => "function", "function" => fn_def} ->
          %{
            "name" => fn_def["name"],
            "description" => fn_def["description"] || ""
          }
          |> maybe_put("parameters", fn_def["parameters"])

        _ ->
          nil
      end)
      |> Enum.reject(&is_nil/1)

    case declarations do
      [] -> nil
      decls -> [%{"functionDeclarations" => decls}]
    end
  end

  defp translate_tool_choice(nil), do: nil
  defp translate_tool_choice("auto"), do: %{"functionCallingConfig" => %{"mode" => "AUTO"}}
  defp translate_tool_choice("none"), do: %{"functionCallingConfig" => %{"mode" => "NONE"}}
  defp translate_tool_choice("required"), do: %{"functionCallingConfig" => %{"mode" => "ANY"}}

  defp translate_tool_choice(%{"type" => "function", "function" => %{"name" => name}}) do
    %{
      "functionCallingConfig" => %{
        "mode" => "ANY",
        "allowedFunctionNames" => [name]
      }
    }
  end

  defp translate_tool_choice(_), do: nil

  defp extract_candidate_parts(candidate) do
    parts = get_in(candidate, ["content", "parts"]) || []

    texts =
      parts
      |> Enum.filter(&Map.has_key?(&1, "text"))
      |> Enum.map(& &1["text"])

    tool_calls =
      parts
      |> Enum.filter(&Map.has_key?(&1, "functionCall"))
      |> Enum.with_index()
      |> Enum.map(fn {%{"functionCall" => fc}, idx} ->
        %{
          "index" => idx,
          "id" => generate_id("call"),
          "type" => "function",
          "function" => %{
            "name" => fc["name"],
            "arguments" => Jason.encode!(fc["args"] || %{})
          }
        }
      end)

    text =
      case texts do
        [] -> nil
        list -> Enum.join(list, "")
      end

    {text, tool_calls}
  end

  defp map_finish_reason(nil, _), do: nil
  defp map_finish_reason(_reason, tool_calls) when tool_calls != [], do: "tool_calls"
  defp map_finish_reason("STOP", _), do: "stop"
  defp map_finish_reason("MAX_TOKENS", _), do: "length"
  defp map_finish_reason("SAFETY", _), do: "content_filter"
  defp map_finish_reason("RECITATION", _), do: "content_filter"
  defp map_finish_reason(_, _), do: "stop"

  defp translate_usage(usage) when is_map(usage) do
    prompt = Map.get(usage, "promptTokenCount", 0)
    completion = Map.get(usage, "candidatesTokenCount", 0)
    total = Map.get(usage, "totalTokenCount", prompt + completion)

    base = %{
      "prompt_tokens" => prompt,
      "completion_tokens" => completion,
      "total_tokens" => total
    }

    case Map.get(usage, "thoughtsTokenCount") do
      thoughts when is_integer(thoughts) ->
        Map.put(base, "completion_tokens_details", %{"reasoning_tokens" => thoughts})

      _ ->
        base
    end
  end

  defp maybe_translate_usage(nil), do: nil
  defp maybe_translate_usage(usage), do: translate_usage(usage)

  defp normalize_stop(nil), do: nil
  defp normalize_stop(stop) when is_binary(stop), do: [stop]
  defp normalize_stop(stops) when is_list(stops), do: stops

  defp normalize_embedding_inputs(input) when is_binary(input), do: [input]
  defp normalize_embedding_inputs(inputs) when is_list(inputs), do: inputs
  defp normalize_embedding_inputs(_), do: []

  defp decode_tool_args(args) when is_map(args), do: args

  defp decode_tool_args(args) when is_binary(args) do
    case Jason.decode(args) do
      {:ok, decoded} when is_map(decoded) -> decoded
      _ -> %{}
    end
  end

  defp decode_tool_args(_), do: %{}

  defp vertex_url(deployment, action) do
    project_id =
      blank_to_nil(deployment[:project_id]) ||
        blank_to_nil(System.get_env("VERTEX_PROJECT_ID")) ||
        blank_to_nil(System.get_env("GOOGLE_CLOUD_PROJECT"))

    location =
      blank_to_nil(deployment[:location]) ||
        blank_to_nil(System.get_env("VERTEX_LOCATION")) ||
        "us-central1"

    model = deployment[:model]

    cond do
      is_binary(deployment[:api_base]) and deployment[:api_base] != "" ->
        base = String.trim_trailing(deployment[:api_base], "/")

        with :ok <- validate_optional_host_segment(project_id),
             :ok <- Security.validate_host_segment(location),
             :ok <- Security.validate_model_segment(model),
             url =
               "#{base}/v1/projects/#{project_id}/locations/#{location}/publishers/google/models/#{model}#{action}",
             :ok <- Security.validate_upstream_url(url) do
          {:ok, url}
        else
          {:error, reason} ->
            {:error, {:config_error, "invalid vertex endpoint (#{reason})"}}
        end

      is_nil(project_id) ->
        {:error, {:config_error, "missing project_id for vertex deployment"}}

      true ->
        with :ok <- Security.validate_host_segment(project_id),
             :ok <- Security.validate_host_segment(location),
             :ok <- Security.validate_model_segment(model) do
          host =
            if location == "global" do
              "https://aiplatform.googleapis.com"
            else
              "https://#{location}-aiplatform.googleapis.com"
            end

          url =
            "#{host}/v1/projects/#{project_id}/locations/#{location}/publishers/google/models/#{model}#{action}"

          case Security.validate_upstream_url(url) do
            :ok -> {:ok, url}
            {:error, reason} -> {:error, {:config_error, "invalid vertex endpoint (#{reason})"}}
          end
        else
          {:error, reason} ->
            {:error, {:config_error, "invalid vertex endpoint (#{reason})"}}
        end
    end
  end

  defp validate_optional_host_segment(nil), do: :ok
  defp validate_optional_host_segment(value), do: Security.validate_host_segment(value)

  defp fetch_access_token(%{access_token: token}) when is_binary(token) and token != "" do
    {:ok, token}
  end

  defp fetch_access_token(%{credentials_file: path}) when is_binary(path) and path != "" do
    with {:ok, safe_path} <- Security.validate_credentials_path(path),
         {:ok, token} <-
           GcpTokenCache.fetch({:credentials_file, safe_path}, fn ->
             with {:ok, raw} <- File.read(safe_path),
                  {:ok, creds} <- Jason.decode(raw),
                  {:ok, source} <- credentials_source(creds) do
               goth_fetch(source)
             end
           end) do
      {:ok, token}
    else
      {:error, :gcp_wif_disabled} ->
        {:error,
         {:config_error, "gcp workload identity auth is disabled (set WAARN_GCP_WIF_AUTH=true)"}}

      {:error, reason} ->
        Logger.warning("vertex credentials error: #{inspect(reason)}")
        {:error, {:config_error, "vertex credentials unavailable or invalid"}}
    end
  end

  defp fetch_access_token(_deployment) do
    if gcp_wif_auth_enabled?() do
      case GcpTokenCache.fetch(:adc, fn ->
             goth_fetch({:default, scopes: [@cloud_platform_scope]})
           end) do
        {:ok, token} ->
          {:ok, token}

        {:error, reason} ->
          Logger.warning("vertex adc auth error: #{inspect(reason)}")
          {:error, {:config_error, "vertex authentication failed"}}
      end
    else
      {:error,
       {:config_error,
        "missing credentials for vertex deployment (configure a credential or set WAARN_GCP_WIF_AUTH=true)"}}
    end
  end

  defp credentials_source(
         %{
           "type" => "external_account",
           "token_url" => token_url,
           "audience" => audience,
           "subject_token_type" => subject_token_type,
           "credential_source" => credential_source
         } = creds
       )
       when is_binary(token_url) and token_url != "" and is_binary(audience) and audience != "" and
              is_binary(subject_token_type) and subject_token_type != "" and
              is_map(credential_source) do
    if gcp_wif_auth_enabled?() do
      {:ok, {:workload_identity, creds, scopes: [@cloud_platform_scope]}}
    else
      {:error, :gcp_wif_disabled}
    end
  end

  defp credentials_source(%{"private_key" => private_key, "client_email" => client_email} = creds)
       when is_binary(private_key) and private_key != "" and is_binary(client_email) and
              client_email != "" do
    {:ok, {:service_account, creds, scopes: [@cloud_platform_scope]}}
  end

  defp credentials_source(%{"refresh_token" => refresh_token} = creds)
       when is_binary(refresh_token) and refresh_token != "" do
    {:ok, {:refresh_token, creds, []}}
  end

  defp credentials_source(_), do: {:error, :unsupported_credentials_format}

  defp gcp_wif_auth_enabled? do
    Application.get_env(:waarn, :gcp_wif_auth, false) == true
  end

  defp goth_fetch(source) do
    Goth.Token.fetch(%{source: source})
  rescue
    e -> {:error, e}
  end

  defp blank_to_nil(val) when is_binary(val) do
    case String.trim(val) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp blank_to_nil(_), do: nil

  defp req_options(deployment, token, extra) do
    custom_headers =
      deployment
      |> Map.get(:headers, %{})
      |> Enum.map(fn {k, v} -> {to_string(k), to_string(v)} end)

    headers = [{"authorization", "Bearer #{token}"} | custom_headers]

    [
      finch: [name: Waarn.Finch],
      headers: headers,
      receive_timeout: 120_000,
      retry: false,
      redirect: false
    ] ++ extra
  end

  defp split_sse_events(buffer) do
    normalized = String.replace(buffer, "\r\n", "\n")
    parts = String.split(normalized, "\n\n")

    case parts do
      [only] -> {[], only}
      many -> {Enum.slice(many, 0..-2//1), List.last(many)}
    end
  end

  defp decode_json_or_raw(raw) do
    case Jason.decode(raw) do
      {:ok, decoded} -> decoded
      _ -> raw
    end
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp generate_id(prefix) do
    suffix =
      :crypto.strong_rand_bytes(12)
      |> Base.url_encode64(padding: false)

    "#{prefix}-#{suffix}"
  end
end
