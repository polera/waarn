defmodule Waarn.Provider.AnthropicTest do
  use ExUnit.Case, async: true

  alias Waarn.Provider.Anthropic

  setup do
    bypass = Bypass.open()

    deployment = %{
      model_name: "claude-alias",
      provider: :anthropic,
      model: "claude-sonnet-4-20250514",
      api_base: "http://localhost:#{bypass.port}",
      api_key: "sk-ant-test",
      anthropic_version: "2023-06-01",
      headers: %{}
    }

    {:ok, bypass: bypass, deployment: deployment}
  end

  test "translates OpenAI request with system and tools to Anthropic and maps tool_use response",
       %{
         bypass: bypass,
         deployment: deployment
       } do
    Bypass.expect_once(bypass, "POST", "/v1/messages", fn conn ->
      assert Plug.Conn.get_req_header(conn, "x-api-key") == ["sk-ant-test"]
      assert Plug.Conn.get_req_header(conn, "anthropic-version") == ["2023-06-01"]

      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      body = Jason.decode!(raw)

      assert body["model"] == "claude-sonnet-4-20250514"
      assert body["system"] == "Be helpful."
      assert body["max_tokens"] == 512
      assert body["messages"] == [%{"role" => "user", "content" => "Lookup order 42"}]
      assert [%{"name" => "get_order", "input_schema" => %{"type" => "object"}}] = body["tools"]
      assert body["tool_choice"] == %{"type" => "auto"}

      anthropic_resp = %{
        "id" => "msg_01",
        "type" => "message",
        "role" => "assistant",
        "model" => "claude-sonnet-4-20250514",
        "content" => [
          %{
            "type" => "tool_use",
            "id" => "toolu_01",
            "name" => "get_order",
            "input" => %{"id" => 42}
          }
        ],
        "stop_reason" => "tool_use",
        "usage" => %{"input_tokens" => 15, "output_tokens" => 10}
      }

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(200, Jason.encode!(anthropic_resp))
    end)

    params = %{
      "model" => "claude-alias",
      "max_tokens" => 512,
      "tool_choice" => "auto",
      "tools" => [
        %{
          "type" => "function",
          "function" => %{
            "name" => "get_order",
            "description" => "Get order",
            "parameters" => %{"type" => "object"}
          }
        }
      ],
      "messages" => [
        %{"role" => "system", "content" => "Be helpful."},
        %{"role" => "user", "content" => "Lookup order 42"}
      ]
    }

    assert {:ok, resp} = Anthropic.chat_completion(deployment, params)
    assert resp["model"] == "claude-alias"

    assert resp["usage"] == %{
             "prompt_tokens" => 15,
             "completion_tokens" => 10,
             "total_tokens" => 25
           }

    [choice] = resp["choices"]
    assert choice["finish_reason"] == "tool_calls"
    [tc] = choice["message"]["tool_calls"]
    assert tc["id"] == "toolu_01"
    assert tc["function"]["name"] == "get_order"
    assert Jason.decode!(tc["function"]["arguments"]) == %{"id" => 42}
  end

  test "translates Anthropic SSE stream into OpenAI chat.completion.chunk frames", %{
    bypass: bypass,
    deployment: deployment
  } do
    Bypass.expect_once(bypass, "POST", "/v1/messages", fn conn ->
      e1 =
        "event: content_block_delta\ndata: " <>
          Jason.encode!(%{
            "type" => "content_block_delta",
            "delta" => %{"type" => "text_delta", "text" => "Hi "}
          })

      e2 =
        "event: content_block_delta\ndata: " <>
          Jason.encode!(%{
            "type" => "content_block_delta",
            "delta" => %{"type" => "text_delta", "text" => "there"}
          })

      e3 =
        "event: message_delta\ndata: " <>
          Jason.encode!(%{
            "type" => "message_delta",
            "delta" => %{"stop_reason" => "end_turn"},
            "usage" => %{"output_tokens" => 3}
          })

      conn =
        conn
        |> Plug.Conn.put_resp_content_type("text/event-stream")
        |> Plug.Conn.send_chunked(200)

      {:ok, conn} = Plug.Conn.chunk(conn, e1 <> "\n\n" <> e2 <> "\n\n" <> e3 <> "\n\n")
      conn
    end)

    assert {:ok, [f1, f2, f3, "data: [DONE]\n\n"]} =
             Anthropic.chat_completion_stream(
               deployment,
               %{
                 "model" => "claude-alias",
                 "messages" => [%{"role" => "user", "content" => "hi"}]
               },
               [],
               fn chunk, acc -> {:ok, acc ++ [chunk]} end
             )

    assert "data: " <> j1 = String.trim(f1)
    assert "data: " <> j2 = String.trim(f2)
    assert "data: " <> j3 = String.trim(f3)

    assert get_in(Jason.decode!(j1), ["choices", Access.at(0), "delta", "content"]) == "Hi "
    assert get_in(Jason.decode!(j2), ["choices", Access.at(0), "delta", "content"]) == "there"
    assert get_in(Jason.decode!(j3), ["choices", Access.at(0), "finish_reason"]) == "stop"
  end
end
