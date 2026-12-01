defmodule Waarn.Provider.OpenAITest do
  use ExUnit.Case, async: true

  alias Waarn.Provider.OpenAI

  setup do
    bypass = Bypass.open()

    deployment = %{
      model_name: "fast-gpt",
      provider: :openai,
      model: "gpt-4o-mini",
      api_base: "http://localhost:#{bypass.port}/v1",
      api_key: "sk-test-key",
      headers: %{}
    }

    {:ok, bypass: bypass, deployment: deployment}
  end

  test "forwards chat completion and rewrites model name", %{
    bypass: bypass,
    deployment: deployment
  } do
    Bypass.expect_once(bypass, "POST", "/v1/chat/completions", fn conn ->
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer sk-test-key"]
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      body = Jason.decode!(raw)
      assert body["model"] == "gpt-4o-mini"
      assert body["stream"] == false

      response = %{
        "id" => "chatcmpl-123",
        "object" => "chat.completion",
        "created" => 1_700_000_000,
        "model" => "gpt-4o-mini",
        "choices" => [
          %{
            "index" => 0,
            "message" => %{"role" => "assistant", "content" => "hello"},
            "finish_reason" => "stop"
          }
        ],
        "usage" => %{"prompt_tokens" => 5, "completion_tokens" => 2, "total_tokens" => 7}
      }

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(200, Jason.encode!(response))
    end)

    params = %{
      "model" => "fast-gpt",
      "messages" => [%{"role" => "user", "content" => "hi"}]
    }

    assert {:ok, resp} = OpenAI.chat_completion(deployment, params)
    assert resp["model"] == "fast-gpt"
    assert get_in(resp, ["choices", Access.at(0), "message", "content"]) == "hello"
  end

  test "streams SSE chat completion chunks and rewrites model name", %{
    bypass: bypass,
    deployment: deployment
  } do
    Bypass.expect_once(bypass, "POST", "/v1/chat/completions", fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      assert Jason.decode!(raw)["stream"] == true

      chunk1 =
        Jason.encode!(%{
          "id" => "chatcmpl-1",
          "object" => "chat.completion.chunk",
          "model" => "gpt-4o-mini",
          "choices" => [%{"index" => 0, "delta" => %{"content" => "hel"}, "finish_reason" => nil}]
        })

      chunk2 =
        Jason.encode!(%{
          "id" => "chatcmpl-1",
          "object" => "chat.completion.chunk",
          "model" => "gpt-4o-mini",
          "choices" => [
            %{"index" => 0, "delta" => %{"content" => "lo"}, "finish_reason" => "stop"}
          ]
        })

      conn =
        conn
        |> Plug.Conn.put_resp_content_type("text/event-stream")
        |> Plug.Conn.send_chunked(200)

      {:ok, conn} = Plug.Conn.chunk(conn, "data: #{chunk1}\n\n")
      {:ok, conn} = Plug.Conn.chunk(conn, "data: #{chunk2}\n\ndata: [DONE]\n\n")
      conn
    end)

    on_chunk = fn chunk, acc ->
      {:ok, acc ++ [chunk]}
    end

    params = %{
      "model" => "fast-gpt",
      "stream" => true,
      "messages" => [%{"role" => "user", "content" => "hi"}]
    }

    assert {:ok, [frame1, frame2, "data: [DONE]\n\n"]} =
             OpenAI.chat_completion_stream(deployment, params, [], on_chunk)

    assert "data: " <> json1 = String.trim(frame1)
    assert "data: " <> json2 = String.trim(frame2)
    assert Jason.decode!(json1)["model"] == "fast-gpt"
    assert get_in(Jason.decode!(json1), ["choices", Access.at(0), "delta", "content"]) == "hel"
    assert get_in(Jason.decode!(json2), ["choices", Access.at(0), "delta", "content"]) == "lo"
  end

  test "propagates upstream rate limit errors", %{bypass: bypass, deployment: deployment} do
    Bypass.expect_once(bypass, "POST", "/v1/chat/completions", fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(429, Jason.encode!(%{"error" => %{"message" => "rate limit exceeded"}}))
    end)

    assert {:error, {:upstream_error, 429, %{"error" => %{"message" => "rate limit exceeded"}}}} =
             OpenAI.chat_completion(deployment, %{"model" => "fast-gpt", "messages" => []})
  end

  test "forwards embeddings request", %{bypass: bypass, deployment: deployment} do
    Bypass.expect_once(bypass, "POST", "/v1/embeddings", fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      assert Jason.decode!(raw)["model"] == "gpt-4o-mini"

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(
        200,
        Jason.encode!(%{
          "object" => "list",
          "model" => "gpt-4o-mini",
          "data" => [%{"object" => "embedding", "index" => 0, "embedding" => [0.1, 0.2]}],
          "usage" => %{"prompt_tokens" => 3, "total_tokens" => 3}
        })
      )
    end)

    assert {:ok, resp} =
             OpenAI.embeddings(deployment, %{"model" => "fast-gpt", "input" => "hello"})

    assert resp["model"] == "fast-gpt"
    assert get_in(resp, ["data", Access.at(0), "embedding"]) == [0.1, 0.2]
  end
end
