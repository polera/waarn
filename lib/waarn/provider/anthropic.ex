defmodule Waarn.Provider.Anthropic do
  @behaviour Waarn.Provider

  @default_base_url "https://api.anthropic.com"
  @default_version "2023-06-01"
  @default_max_tokens 4096

  @impl true
  def chat_completion(deployment, params) do
    url = endpoint_url(deployment, "/v1/messages")
    body = translate_chat_request(params, deployment.model) |> Map.put("stream", false)

    case Waarn.Security.pinned_post(url, req_options(deployment, json: body)) do
      {:ok, %Req.Response{status: status, body: resp_body}} when status in 200..299 ->
        {:ok, translate_chat_response(resp_body, deployment.model_name)}

      {:ok, %Req.Response{status: status, body: resp_body}} ->
        {:error, {:upstream_error, status, resp_body}}

      {:error, reason} ->
        {:error, {:transport_error, reason}}
    end
  end

  @impl true
  def chat_completion_stream(deployment, params, acc, on_chunk) when is_function(on_chunk, 2) do
    url = endpoint_url(deployment, "/v1/messages")
    body = translate_chat_request(params, deployment.model) |> Map.put("stream", true)
    completion_id = generate_id("chatcmpl")
    created = System.system_time(:second)

    into_fun = fn {:data, chunk}, {req, resp} ->
      if resp.status in 200..299 do
        buffer = Req.Response.get_private(resp, :sse_buffer, "") <> chunk
        current_acc = Req.Response.get_private(resp, :stream_acc, acc)

        stream_state =
          Req.Response.get_private(resp, :anthropic_state, %{tool_index: -1, input_tokens: 0})

        {events, rest} = split_sse_events(buffer)

        result =
          Enum.reduce_while(events, {:ok, current_acc, stream_state}, fn event,
                                                                         {:ok, inner_acc, st} ->
            {frames, next_st} =
              translate_sse_event(event, completion_id, created, deployment.model_name, st)

            Enum.reduce_while(frames, {:ok, inner_acc}, fn frame, {:ok, f_acc} ->
              case on_chunk.(frame, f_acc) do
                {:ok, next_f_acc} -> {:cont, {:ok, next_f_acc}}
                {:error, reason} -> {:halt, {:error, reason}}
              end
            end)
            |> case do
              {:ok, next_acc} -> {:cont, {:ok, next_acc, next_st}}
              {:error, reason} -> {:halt, {:error, reason}}
            end
          end)

        resp = Req.Response.put_private(resp, :sse_buffer, rest)

        case result do
          {:ok, next_acc, next_st} ->
            resp =
              resp
              |> Req.Response.put_private(:stream_acc, next_acc)
              |> Req.Response.put_private(:anthropic_state, next_st)

            {:cont, {req, resp}}

          {:error, _} ->
            {:halt, {req, resp}}
        end
      else
        err_body = Req.Response.get_private(resp, :error_body, "") <> chunk
        {:cont, {req, Req.Response.put_private(resp, :error_body, err_body)}}
      end
    end

    case Waarn.Security.pinned_post(url, req_options(deployment, json: body, into: into_fun)) do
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

  @impl true
  def embeddings(_deployment, _params) do
    {:error,
     {:upstream_error, 400, %{"error" => %{"message" => "anthropic does not support embeddings"}}}}
  end

  def translate_chat_request(params, model) do
    messages = Map.get(params, "messages", [])
    {system_msgs, conv_msgs} = Enum.split_with(messages, &(&1["role"] in ["system", "developer"]))

    system_text =
      system_msgs
      |> Enum.map(&extract_text_content(&1["content"]))
      |> Enum.reject(&(&1 == ""))
      |> Enum.join("\n")

    translated_messages =
      conv_msgs
      |> Enum.map(&translate_message/1)
      |> Enum.reject(&is_nil/1)

    %{
      "model" => model,
      "max_tokens" =>
        params["max_tokens"] || params["max_completion_tokens"] || @default_max_tokens,
      "messages" => translated_messages
    }
    |> maybe_put("system", if(system_text == "", do: nil, else: system_text))
    |> maybe_put("temperature", params["temperature"])
    |> maybe_put("top_p", params["top_p"])
    |> maybe_put("stop_sequences", normalize_stop(params["stop"]))
    |> maybe_put("tools", translate_tools(params["tools"]))
    |> maybe_put("tool_choice", translate_tool_choice(params["tool_choice"]))
  end

  def translate_chat_response(resp_body, model_name) do
    blocks = Map.get(resp_body, "content", [])

    texts =
      blocks
      |> Enum.filter(&(&1["type"] == "text"))
      |> Enum.map(& &1["text"])

    tool_calls =
      blocks
      |> Enum.filter(&(&1["type"] == "tool_use"))
      |> Enum.with_index()
      |> Enum.map(fn {block, idx} ->
        %{
          "index" => idx,
          "id" => block["id"] || generate_id("call"),
          "type" => "function",
          "function" => %{
            "name" => block["name"],
            "arguments" => Jason.encode!(block["input"] || %{})
          }
        }
      end)

    content = if texts == [], do: nil, else: Enum.join(texts, "")

    message =
      %{"role" => "assistant", "content" => content}
      |> maybe_put("tool_calls", if(tool_calls == [], do: nil, else: tool_calls))

    usage = Map.get(resp_body, "usage", %{})
    input_tokens = Map.get(usage, "input_tokens", 0)
    output_tokens = Map.get(usage, "output_tokens", 0)

    %{
      "id" => resp_body["id"] || generate_id("chatcmpl"),
      "object" => "chat.completion",
      "created" => System.system_time(:second),
      "model" => model_name,
      "choices" => [
        %{
          "index" => 0,
          "message" => message,
          "finish_reason" => map_stop_reason(resp_body["stop_reason"])
        }
      ],
      "usage" => %{
        "prompt_tokens" => input_tokens,
        "completion_tokens" => output_tokens,
        "total_tokens" => input_tokens + output_tokens
      }
    }
  end

  defp translate_sse_event(event, completion_id, created, model_name, state) do
    data_line =
      event
      |> String.split("\n")
      |> Enum.find(&String.starts_with?(&1, "data: "))

    case data_line do
      "data: " <> json_str ->
        case Jason.decode(json_str) do
          {:ok,
           %{
             "type" => "message_start",
             "message" => %{"usage" => %{"input_tokens" => input_tokens}}
           }}
          when is_integer(input_tokens) ->
            {[], %{state | input_tokens: input_tokens}}

          {:ok,
           %{"type" => "content_block_start", "content_block" => %{"type" => "tool_use"} = block}} ->
            next_idx = state.tool_index + 1

            chunk =
              build_chunk(
                completion_id,
                created,
                model_name,
                %{
                  "role" => "assistant",
                  "tool_calls" => [
                    %{
                      "index" => next_idx,
                      "id" => block["id"] || generate_id("call"),
                      "type" => "function",
                      "function" => %{"name" => block["name"], "arguments" => ""}
                    }
                  ]
                },
                nil
              )

            {[encode_sse(chunk)], %{state | tool_index: next_idx}}

          {:ok,
           %{
             "type" => "content_block_delta",
             "delta" => %{"type" => "text_delta", "text" => text}
           }} ->
            chunk = build_chunk(completion_id, created, model_name, %{"content" => text}, nil)
            {[encode_sse(chunk)], state}

          {:ok,
           %{
             "type" => "content_block_delta",
             "delta" => %{"type" => "input_json_delta", "partial_json" => partial}
           }} ->
            chunk =
              build_chunk(
                completion_id,
                created,
                model_name,
                %{
                  "tool_calls" => [
                    %{
                      "index" => max(state.tool_index, 0),
                      "function" => %{"arguments" => partial}
                    }
                  ]
                },
                nil
              )

            {[encode_sse(chunk)], state}

          {:ok, %{"type" => "message_delta", "delta" => delta} = payload} ->
            finish_reason = map_stop_reason(delta["stop_reason"])
            chunk = build_chunk(completion_id, created, model_name, %{}, finish_reason)

            chunk =
              case payload["usage"] do
                %{"output_tokens" => out} when is_integer(out) ->
                  inp = state.input_tokens

                  Map.put(chunk, "usage", %{
                    "prompt_tokens" => inp,
                    "completion_tokens" => out,
                    "total_tokens" => inp + out
                  })

                _ ->
                  chunk
              end

            {[encode_sse(chunk)], state}

          _ ->
            {[], state}
        end

      _ ->
        {[], state}
    end
  end

  defp build_chunk(id, created, model_name, delta, finish_reason) do
    %{
      "id" => id,
      "object" => "chat.completion.chunk",
      "created" => created,
      "model" => model_name,
      "choices" => [
        %{
          "index" => 0,
          "delta" => delta,
          "finish_reason" => finish_reason
        }
      ]
    }
  end

  defp encode_sse(payload), do: "data: " <> Jason.encode!(payload) <> "\n\n"

  defp translate_message(%{"role" => "user", "content" => content}) do
    %{"role" => "user", "content" => translate_user_content(content)}
  end

  defp translate_message(%{"role" => "assistant"} = msg) do
    text_blocks =
      case msg["content"] do
        text when is_binary(text) and text != "" -> [%{"type" => "text", "text" => text}]
        _ -> []
      end

    tool_blocks =
      msg
      |> Map.get("tool_calls", [])
      |> Enum.map(fn tc ->
        fn_obj = tc["function"] || %{}

        %{
          "type" => "tool_use",
          "id" => tc["id"] || generate_id("call"),
          "name" => fn_obj["name"],
          "input" => decode_json_map(fn_obj["arguments"])
        }
      end)

    %{"role" => "assistant", "content" => text_blocks ++ tool_blocks}
  end

  defp translate_message(%{"role" => "tool"} = msg) do
    %{
      "role" => "user",
      "content" => [
        %{
          "type" => "tool_result",
          "tool_use_id" => msg["tool_call_id"] || "",
          "content" => extract_text_content(msg["content"])
        }
      ]
    }
  end

  defp translate_message(_), do: nil

  defp translate_user_content(text) when is_binary(text), do: text

  defp translate_user_content(parts) when is_list(parts) do
    parts
    |> Enum.map(fn
      %{"type" => "text", "text" => text} ->
        %{"type" => "text", "text" => text}

      %{"type" => "image_url", "image_url" => %{"url" => "data:" <> rest}} ->
        case String.split(rest, ";base64,", parts: 2) do
          [mime, b64] ->
            %{
              "type" => "image",
              "source" => %{"type" => "base64", "media_type" => mime, "data" => b64}
            }

          _ ->
            nil
        end

      _ ->
        nil
    end)
    |> Enum.reject(&is_nil/1)
  end

  defp translate_user_content(nil), do: ""

  defp translate_tools(nil), do: nil
  defp translate_tools([]), do: nil

  defp translate_tools(tools) when is_list(tools) do
    tools
    |> Enum.map(fn
      %{"type" => "function", "function" => fn_def} ->
        %{
          "name" => fn_def["name"],
          "description" => fn_def["description"] || "",
          "input_schema" => fn_def["parameters"] || %{"type" => "object"}
        }

      _ ->
        nil
    end)
    |> Enum.reject(&is_nil/1)
  end

  defp translate_tool_choice(nil), do: nil
  defp translate_tool_choice("auto"), do: %{"type" => "auto"}
  defp translate_tool_choice("required"), do: %{"type" => "any"}
  defp translate_tool_choice("none"), do: %{"type" => "none"}

  defp translate_tool_choice(%{"type" => "function", "function" => %{"name" => name}}) do
    %{"type" => "tool", "name" => name}
  end

  defp translate_tool_choice(_), do: nil

  defp map_stop_reason(nil), do: nil
  defp map_stop_reason("end_turn"), do: "stop"
  defp map_stop_reason("stop_sequence"), do: "stop"
  defp map_stop_reason("max_tokens"), do: "length"
  defp map_stop_reason("tool_use"), do: "tool_calls"
  defp map_stop_reason(_), do: "stop"

  defp extract_text_content(text) when is_binary(text), do: text

  defp extract_text_content(parts) when is_list(parts) do
    parts
    |> Enum.filter(&(&1["type"] == "text"))
    |> Enum.map_join("", & &1["text"])
  end

  defp extract_text_content(_), do: ""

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

  defp endpoint_url(deployment, path) do
    base =
      case deployment[:api_base] do
        nil -> @default_base_url
        "" -> @default_base_url
        custom -> String.trim_trailing(custom, "/")
      end

    base <> path
  end

  defp req_options(deployment, extra) do
    version = deployment[:anthropic_version] || @default_version

    custom_headers =
      deployment
      |> Map.get(:headers, %{})
      |> Enum.map(fn {k, v} -> {to_string(k), to_string(v)} end)

    headers =
      [
        {"x-api-key", deployment[:api_key] || ""},
        {"anthropic-version", version}
      ] ++ custom_headers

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
