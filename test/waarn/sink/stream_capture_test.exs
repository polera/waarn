defmodule Waarn.Sink.StreamCaptureTest do
  use ExUnit.Case, async: true

  alias Waarn.Sink.StreamCapture

  test "reassembles split SSE chunks, tool calls, finish reason, and usage" do
    chunk_1 =
      "data: {\"id\":\"chatcmpl-9\",\"created\":1700000000,\"model\":\"gpt-4o\",\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"Hel\"}}]}\n\n"

    chunk_2_a =
      "data: {\"id\":\"chatcmpl-9\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"lo \",\"tool_calls\":[{\"index\":0,\"id\":\"call_1\",\"type\":\"function\",\"function\":{\"name\":\"get_weather\",\"arguments\":\"{\\\"city\\\":\"}}]}}]}"

    chunk_2_b =
      "\n\ndata: {\"id\":\"chatcmpl-9\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"world\",\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"\\\"NYC\\\"}\"}}]},\"finish_reason\":\"tool_calls\"}],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":8,\"total_tokens\":18}}\n\ndata: [DONE]\n\n"

    result =
      StreamCapture.new(4096)
      |> StreamCapture.ingest(chunk_1)
      |> StreamCapture.ingest(chunk_2_a)
      |> StreamCapture.ingest(chunk_2_b)
      |> StreamCapture.finalize()

    assert result.truncated == false

    assert result.usage == %{
             "prompt_tokens" => 10,
             "completion_tokens" => 8,
             "total_tokens" => 18
           }

    assert result.response["id"] == "chatcmpl-9"
    assert result.response["model"] == "gpt-4o"

    [choice] = result.response["choices"]
    assert choice["finish_reason"] == "tool_calls"
    assert choice["message"]["content"] == "Hello world"

    [tool_call] = choice["message"]["tool_calls"]
    assert tool_call["id"] == "call_1"
    assert tool_call["function"]["name"] == "get_weather"
    assert tool_call["function"]["arguments"] == "{\"city\":\"NYC\"}"
  end

  test "enforces max_bytes ceiling and marks capture truncated" do
    frame =
      "data: {\"id\":\"chatcmpl-cap\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"abcdefghij\"}}]}\n\n"

    result =
      StreamCapture.new(12)
      |> StreamCapture.ingest(frame)
      |> StreamCapture.ingest(frame)
      |> StreamCapture.finalize()

    assert result.truncated == true
    [choice] = result.response["choices"]
    assert byte_size(choice["message"]["content"]) == 12
    assert choice["message"]["content"] == "abcdefghijab"
  end
end
