defmodule Waarn.Sink.StreamCapture do
  @default_max_bytes 262_144

  defstruct id: nil,
            model: nil,
            created: nil,
            buffer: "",
            content_iodata: [],
            content_bytes: 0,
            max_bytes: @default_max_bytes,
            truncated: false,
            finish_reason: nil,
            tool_calls: %{},
            usage: nil

  def new(max_bytes \\ @default_max_bytes) when is_integer(max_bytes) and max_bytes > 0 do
    %__MODULE__{max_bytes: max_bytes}
  end

  def ingest(%__MODULE__{} = state, chunk) when is_binary(chunk) do
    combined = state.buffer <> chunk
    lines = String.split(combined, "\n")
    {complete_lines, [remainder]} = Enum.split(lines, -1)

    next_state = %{state | buffer: remainder}
    Enum.reduce(complete_lines, next_state, &process_line/2)
  end

  def ingest(%__MODULE__{} = state, _chunk), do: state

  def finalize(%__MODULE__{} = state) do
    state =
      if state.buffer != "" do
        process_line(state.buffer, %{state | buffer: ""})
      else
        state
      end

    content = IO.iodata_to_binary(Enum.reverse(state.content_iodata))

    tool_calls =
      state.tool_calls
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map(fn {_idx, tc} ->
        %{
          "id" => tc.id,
          "type" => tc.type,
          "function" => %{
            "name" => tc.name,
            "arguments" => IO.iodata_to_binary(Enum.reverse(tc.arguments))
          }
        }
      end)

    message =
      %{"role" => "assistant", "content" => content}
      |> maybe_put_tool_calls(tool_calls)

    response =
      %{
        "id" => state.id,
        "object" => "chat.completion",
        "created" => state.created,
        "model" => state.model,
        "choices" => [
          %{
            "index" => 0,
            "message" => message,
            "finish_reason" => state.finish_reason
          }
        ]
      }
      |> maybe_put("usage", state.usage)

    %{response: response, usage: state.usage || %{}, truncated: state.truncated}
  end

  defp process_line(line, state) do
    trimmed = String.trim(line)

    case trimmed do
      "data: [DONE]" ->
        state

      "data: " <> payload ->
        case Jason.decode(payload) do
          {:ok, frame} when is_map(frame) -> apply_frame(frame, state)
          _ -> state
        end

      _ ->
        state
    end
  end

  defp apply_frame(frame, state) do
    state = %{
      state
      | id: state.id || frame["id"],
        model: state.model || frame["model"],
        created: state.created || frame["created"],
        usage: frame["usage"] || state.usage
    }

    case frame["choices"] do
      [choice | _] when is_map(choice) ->
        state =
          if choice["finish_reason"] do
            %{state | finish_reason: choice["finish_reason"]}
          else
            state
          end

        delta = choice["delta"] || %{}

        state
        |> append_content(delta["content"])
        |> append_tool_calls(delta["tool_calls"])

      _ ->
        state
    end
  end

  defp append_content(state, text) when is_binary(text) and text != "" do
    remaining = state.max_bytes - state.content_bytes

    cond do
      remaining <= 0 ->
        %{state | truncated: true}

      byte_size(text) <= remaining ->
        %{
          state
          | content_iodata: [text | state.content_iodata],
            content_bytes: state.content_bytes + byte_size(text)
        }

      true ->
        slice = trim_utf8(binary_part(text, 0, remaining))

        %{
          state
          | content_iodata: [slice | state.content_iodata],
            content_bytes: state.content_bytes + byte_size(slice),
            truncated: true
        }
    end
  end

  defp append_content(state, _), do: state

  defp append_tool_calls(state, calls) when is_list(calls) do
    Enum.reduce(calls, state, fn call, acc ->
      idx = Map.get(call, "index", 0)
      func = Map.get(call, "function") || %{}
      arg_chunk = Map.get(func, "arguments") || ""

      existing =
        Map.get(acc.tool_calls, idx, %{
          id: nil,
          type: "function",
          name: "",
          arguments: []
        })

      {next_args, next_bytes, next_truncated} =
        append_bounded_arg(existing.arguments, arg_chunk, acc.content_bytes, acc.max_bytes)

      updated = %{
        id: call["id"] || existing.id,
        type: call["type"] || existing.type,
        name:
          if(is_binary(func["name"]) and func["name"] != "",
            do: func["name"],
            else: existing.name
          ),
        arguments: next_args
      }

      %{
        acc
        | tool_calls: Map.put(acc.tool_calls, idx, updated),
          content_bytes: next_bytes,
          truncated: acc.truncated or next_truncated
      }
    end)
  end

  defp append_tool_calls(state, _), do: state

  defp append_bounded_arg(args, "", current_bytes, _max_bytes), do: {args, current_bytes, false}

  defp append_bounded_arg(args, chunk, current_bytes, max_bytes) when is_binary(chunk) do
    remaining = max_bytes - current_bytes

    cond do
      remaining <= 0 ->
        {args, current_bytes, true}

      byte_size(chunk) <= remaining ->
        {[chunk | args], current_bytes + byte_size(chunk), false}

      true ->
        slice = trim_utf8(binary_part(chunk, 0, remaining))
        {[slice | args], current_bytes + byte_size(slice), true}
    end
  end

  defp append_bounded_arg(args, _, current_bytes, _max_bytes), do: {args, current_bytes, false}

  defp trim_utf8(<<>>), do: <<>>

  defp trim_utf8(bin) do
    if String.valid?(bin), do: bin, else: trim_utf8(binary_part(bin, 0, byte_size(bin) - 1))
  end

  defp maybe_put_tool_calls(msg, []), do: msg
  defp maybe_put_tool_calls(msg, calls), do: Map.put(msg, "tool_calls", calls)

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, val), do: Map.put(map, key, val)
end
