defmodule Waarn.Provider.Bedrock do
  @behaviour Waarn.Provider

  @impl true
  def chat_completion(deployment, params) do
    with {:ok, creds} <- aws_credentials(deployment),
         {:ok, url} <-
           bedrock_url(
             deployment,
             "/model/#{URI.encode(deployment.model, &URI.char_unreserved?/1)}/converse",
             creds.region
           ) do
      body = translate_converse_request(params)
      raw_body = Jason.encode!(body)

      case signed_post(url, raw_body, creds, deployment) do
        {:ok, %Req.Response{status: status, body: resp_body}} when status in 200..299 ->
          {:ok, translate_converse_response(resp_body, deployment.model_name)}

        {:ok, %Req.Response{status: status, body: resp_body}} ->
          {:error, {:upstream_error, status, resp_body}}

        {:error, reason} ->
          {:error, {:transport_error, reason}}
      end
    end
  end

  @impl true
  def chat_completion_stream(deployment, params, acc, on_chunk) when is_function(on_chunk, 2) do
    case chat_completion(deployment, params) do
      {:ok, resp} ->
        choice = List.first(resp["choices"] || []) || %{}
        msg = choice["message"] || %{}

        chunk = %{
          "id" => resp["id"],
          "object" => "chat.completion.chunk",
          "created" => resp["created"],
          "model" => resp["model"],
          "choices" => [
            %{
              "index" => 0,
              "delta" => msg,
              "finish_reason" => choice["finish_reason"]
            }
          ],
          "usage" => resp["usage"]
        }

        with {:ok, acc1} <- on_chunk.("data: " <> Jason.encode!(chunk) <> "\n\n", acc),
             {:ok, acc2} <- on_chunk.("data: [DONE]\n\n", acc1) do
          {:ok, acc2}
        else
          {:error, reason} -> {:error, {:transport_error, reason}}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl true
  def embeddings(deployment, params) do
    with {:ok, creds} <- aws_credentials(deployment),
         {:ok, url} <-
           bedrock_url(
             deployment,
             "/model/#{URI.encode(deployment.model, &URI.char_unreserved?/1)}/invoke",
             creds.region
           ) do
      input_text = normalize_embedding_input(params["input"])
      raw_body = Jason.encode!(%{"inputText" => input_text})

      case signed_post(url, raw_body, creds, deployment) do
        {:ok, %Req.Response{status: status, body: resp_body}} when status in 200..299 ->
          tokens = Map.get(resp_body, "inputTextTokenCount", 0)

          {:ok,
           %{
             "object" => "list",
             "model" => deployment.model_name,
             "data" => [
               %{
                 "object" => "embedding",
                 "index" => 0,
                 "embedding" => Map.get(resp_body, "embedding", [])
               }
             ],
             "usage" => %{"prompt_tokens" => tokens, "total_tokens" => tokens}
           }}

        {:ok, %Req.Response{status: status, body: resp_body}} ->
          {:error, {:upstream_error, status, resp_body}}

        {:error, reason} ->
          {:error, {:transport_error, reason}}
      end
    end
  end

  def translate_converse_request(params) do
    messages = Map.get(params, "messages", [])
    {system_msgs, conv_msgs} = Enum.split_with(messages, &(&1["role"] in ["system", "developer"]))

    system_blocks =
      system_msgs
      |> Enum.map(&extract_text(&1["content"]))
      |> Enum.reject(&(&1 == ""))
      |> Enum.map(&%{"text" => &1})

    translated_messages =
      conv_msgs
      |> Enum.map(&translate_message/1)
      |> Enum.reject(&is_nil/1)

    inference_config =
      %{}
      |> maybe_put("temperature", params["temperature"])
      |> maybe_put("topP", params["top_p"])
      |> maybe_put("maxTokens", params["max_tokens"] || params["max_completion_tokens"])
      |> maybe_put("stopSequences", normalize_stop(params["stop"]))

    %{"messages" => translated_messages}
    |> maybe_put("system", if(system_blocks == [], do: nil, else: system_blocks))
    |> maybe_put(
      "inferenceConfig",
      if(map_size(inference_config) == 0, do: nil, else: inference_config)
    )
    |> maybe_put("toolConfig", translate_tool_config(params["tools"], params["tool_choice"]))
  end

  def translate_converse_response(resp_body, model_name) do
    blocks = get_in(resp_body, ["output", "message", "content"]) || []

    texts =
      blocks
      |> Enum.filter(&Map.has_key?(&1, "text"))
      |> Enum.map(& &1["text"])

    tool_calls =
      blocks
      |> Enum.filter(&Map.has_key?(&1, "toolUse"))
      |> Enum.with_index()
      |> Enum.map(fn {%{"toolUse" => tu}, idx} ->
        %{
          "index" => idx,
          "id" => tu["toolUseId"] || generate_id("call"),
          "type" => "function",
          "function" => %{
            "name" => tu["name"],
            "arguments" => Jason.encode!(tu["input"] || %{})
          }
        }
      end)

    content = if texts == [], do: nil, else: Enum.join(texts, "")

    message =
      %{"role" => "assistant", "content" => content}
      |> maybe_put("tool_calls", if(tool_calls == [], do: nil, else: tool_calls))

    usage = Map.get(resp_body, "usage", %{})
    input_tokens = Map.get(usage, "inputTokens", 0)
    output_tokens = Map.get(usage, "outputTokens", 0)
    total_tokens = Map.get(usage, "totalTokens", input_tokens + output_tokens)

    %{
      "id" => generate_id("chatcmpl"),
      "object" => "chat.completion",
      "created" => System.system_time(:second),
      "model" => model_name,
      "choices" => [
        %{
          "index" => 0,
          "message" => message,
          "finish_reason" => map_stop_reason(resp_body["stopReason"])
        }
      ],
      "usage" => %{
        "prompt_tokens" => input_tokens,
        "completion_tokens" => output_tokens,
        "total_tokens" => total_tokens
      }
    }
  end

  defp translate_message(%{"role" => "user", "content" => content}) do
    %{"role" => "user", "content" => [%{"text" => extract_text(content)}]}
  end

  defp translate_message(%{"role" => "assistant"} = msg) do
    text_blocks =
      case extract_text(msg["content"]) do
        "" -> []
        text -> [%{"text" => text}]
      end

    tool_blocks =
      msg
      |> Map.get("tool_calls", [])
      |> Enum.map(fn tc ->
        fn_obj = tc["function"] || %{}

        %{
          "toolUse" => %{
            "toolUseId" => tc["id"] || generate_id("call"),
            "name" => fn_obj["name"],
            "input" => decode_json_map(fn_obj["arguments"])
          }
        }
      end)

    %{"role" => "assistant", "content" => text_blocks ++ tool_blocks}
  end

  defp translate_message(%{"role" => "tool"} = msg) do
    %{
      "role" => "user",
      "content" => [
        %{
          "toolResult" => %{
            "toolUseId" => msg["tool_call_id"] || "",
            "content" => [%{"text" => extract_text(msg["content"])}]
          }
        }
      ]
    }
  end

  defp translate_message(_), do: nil

  defp translate_tool_config(nil, _), do: nil
  defp translate_tool_config([], _), do: nil

  defp translate_tool_config(tools, tool_choice) when is_list(tools) do
    specs =
      tools
      |> Enum.map(fn
        %{"type" => "function", "function" => fn_def} ->
          %{
            "toolSpec" => %{
              "name" => fn_def["name"],
              "description" => fn_def["description"] || "",
              "inputSchema" => %{"json" => fn_def["parameters"] || %{"type" => "object"}}
            }
          }

        _ ->
          nil
      end)
      |> Enum.reject(&is_nil/1)

    case specs do
      [] ->
        nil

      list ->
        %{"tools" => list}
        |> maybe_put("toolChoice", translate_tool_choice(tool_choice))
    end
  end

  defp translate_tool_choice(nil), do: nil
  defp translate_tool_choice("auto"), do: %{"auto" => %{}}
  defp translate_tool_choice("required"), do: %{"any" => %{}}

  defp translate_tool_choice(%{"type" => "function", "function" => %{"name" => name}}) do
    %{"tool" => %{"name" => name}}
  end

  defp translate_tool_choice(_), do: nil

  defp map_stop_reason("end_turn"), do: "stop"
  defp map_stop_reason("stop_sequence"), do: "stop"
  defp map_stop_reason("max_tokens"), do: "length"
  defp map_stop_reason("tool_use"), do: "tool_calls"
  defp map_stop_reason("guardrail_intervened"), do: "content_filter"
  defp map_stop_reason("content_filtered"), do: "content_filter"
  defp map_stop_reason(_), do: "stop"

  defp signed_post(url, raw_body, creds, deployment) do
    uri = URI.parse(url)
    host_header = if uri.port in [80, 443, nil], do: uri.host, else: "#{uri.host}:#{uri.port}"

    base_headers =
      [
        {"host", host_header},
        {"content-type", "application/json"}
      ] ++
        maybe_session_header(creds.session_token)

    signed_headers =
      :aws_signature.sign_v4(
        creds.access_key_id,
        creds.secret_access_key,
        creds.region,
        "bedrock",
        :calendar.universal_time(),
        "POST",
        url,
        base_headers,
        raw_body
      )

    custom_headers =
      deployment
      |> Map.get(:headers, %{})
      |> Enum.map(fn {k, v} -> {to_string(k), to_string(v)} end)

    Waarn.Security.pinned_post(url,
      finch: [name: Waarn.Finch],
      headers: signed_headers ++ custom_headers,
      body: raw_body,
      receive_timeout: 120_000,
      retry: false,
      redirect: false
    )
  end

  defp maybe_session_header(nil), do: []
  defp maybe_session_header(""), do: []
  defp maybe_session_header(token), do: [{"x-amz-security-token", token}]

  defp aws_credentials(deployment) do
    dep_access_key = blank_to_nil(deployment[:aws_access_key_id])
    dep_secret_key = blank_to_nil(deployment[:aws_secret_access_key])
    dep_session_token = blank_to_nil(deployment[:aws_session_token])

    cond do
      dep_access_key && dep_secret_key ->
        {:ok,
         %{
           access_key_id: dep_access_key,
           secret_access_key: dep_secret_key,
           session_token: dep_session_token,
           region: resolve_region(deployment, nil)
         }}

      dep_access_key ->
        {:error, {:config_error, "missing aws_secret_access_key for bedrock deployment"}}

      dep_secret_key ->
        {:error, {:config_error, "missing aws_access_key_id for bedrock deployment"}}

      true ->
        env_or_ambient_credentials(deployment)
    end
  end

  defp env_or_ambient_credentials(deployment) do
    env_access_key = blank_to_nil(System.get_env("AWS_ACCESS_KEY_ID"))
    env_secret_key = blank_to_nil(System.get_env("AWS_SECRET_ACCESS_KEY"))
    env_session_token = blank_to_nil(System.get_env("AWS_SESSION_TOKEN"))

    cond do
      env_access_key && env_secret_key ->
        {:ok,
         %{
           access_key_id: env_access_key,
           secret_access_key: env_secret_key,
           session_token: env_session_token,
           region: resolve_region(deployment, nil)
         }}

      env_access_key ->
        {:error, {:config_error, "missing aws_secret_access_key for bedrock deployment"}}

      env_secret_key ->
        {:error, {:config_error, "missing aws_access_key_id for bedrock deployment"}}

      true ->
        ambient_aws_credentials(deployment)
    end
  end

  defp ambient_aws_credentials(deployment) do
    if aws_iam_auth_enabled?() do
      case fetch_ambient_credentials() do
        %{access_key_id: access_key, secret_access_key: secret_key} = creds
        when is_binary(access_key) and access_key != "" and is_binary(secret_key) and
               secret_key != "" ->
          {:ok,
           %{
             access_key_id: access_key,
             secret_access_key: secret_key,
             session_token: blank_to_nil(Map.get(creds, :token)),
             region: resolve_region(deployment, Map.get(creds, :region))
           }}

        _ ->
          {:error, {:config_error, "missing aws credentials for bedrock deployment"}}
      end
    else
      {:error,
       {:config_error,
        "missing aws credentials for bedrock deployment (configure a credential or set WAARN_AWS_IAM_AUTH=true)"}}
    end
  end

  defp aws_iam_auth_enabled? do
    Application.get_env(:waarn, :aws_iam_auth, false) == true
  end

  defp fetch_ambient_credentials do
    Waarn.CloudAuth.AwsCredentials.get_credentials()
  end

  defp resolve_region(deployment, cred_region) do
    blank_to_nil(deployment[:region]) ||
      blank_to_nil(System.get_env("AWS_REGION")) ||
      blank_to_nil(System.get_env("AWS_DEFAULT_REGION")) ||
      blank_to_nil(cred_region) ||
      "us-east-1"
  end

  defp blank_to_nil(val) when is_binary(val) do
    case String.trim(val) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp blank_to_nil(_), do: nil

  defp bedrock_url(deployment, path, region) do
    case blank_to_nil(deployment[:api_base]) do
      nil ->
        with :ok <- Waarn.Security.validate_host_segment(region),
             url = "https://bedrock-runtime.#{region}.amazonaws.com" <> path,
             :ok <- Waarn.Security.validate_upstream_url(url) do
          {:ok, url}
        else
          {:error, reason} ->
            {:error, {:config_error, "invalid bedrock endpoint (#{reason})"}}
        end

      custom ->
        url = String.trim_trailing(custom, "/") <> path

        case Waarn.Security.validate_upstream_url(url) do
          :ok -> {:ok, url}
          {:error, reason} -> {:error, {:config_error, "invalid bedrock endpoint (#{reason})"}}
        end
    end
  end

  defp extract_text(text) when is_binary(text), do: text

  defp extract_text(parts) when is_list(parts) do
    parts
    |> Enum.filter(&(&1["type"] == "text"))
    |> Enum.map_join("", & &1["text"])
  end

  defp extract_text(_), do: ""

  defp normalize_embedding_input(input) when is_binary(input), do: input
  defp normalize_embedding_input([first | _]) when is_binary(first), do: first
  defp normalize_embedding_input(_), do: ""

  defp normalize_stop(nil), do: nil
  defp normalize_stop(stop) when is_binary(stop), do: [stop]
  defp normalize_stop(stops) when is_list(stops), do: stops

  defp decode_json_map(val) when is_map(val), do: val

  defp decode_json_map(val) when is_binary(val) do
    case Jason.decode(val) do
      {:ok, map} when is_map(map) -> map
      _ -> %{}
    end
  end

  defp decode_json_map(_), do: %{}

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp generate_id(prefix) do
    suffix =
      :crypto.strong_rand_bytes(12)
      |> Base.url_encode64(padding: false)

    "#{prefix}-#{suffix}"
  end
end
