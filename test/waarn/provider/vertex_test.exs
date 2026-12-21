defmodule Waarn.Provider.VertexTest do
  use ExUnit.Case, async: true

  alias Waarn.Provider.Vertex

  setup do
    bypass = Bypass.open()

    deployment = %{
      model_name: "gemini-flash",
      provider: :vertex,
      model: "gemini-2.5-flash",
      project_id: "test-proj",
      location: "us-central1",
      api_base: "http://localhost:#{bypass.port}",
      access_token: "ya29.test-token",
      headers: %{}
    }

    {:ok, bypass: bypass, deployment: deployment}
  end

  test "translates OpenAI chat request with tools and JSON schema to Vertex and maps response", %{
    bypass: bypass,
    deployment: deployment
  } do
    expected_path =
      "/v1/projects/test-proj/locations/us-central1/publishers/google/models/gemini-2.5-flash:generateContent"

    Bypass.expect_once(bypass, "POST", expected_path, fn conn ->
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer ya29.test-token"]
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      body = Jason.decode!(raw)

      assert body["systemInstruction"] == %{"parts" => [%{"text" => "Be concise."}]}

      assert body["contents"] == [
               %{"role" => "user", "parts" => [%{"text" => "Weather in NYC?"}]}
             ]

      assert body["generationConfig"]["temperature"] == 0.2
      assert body["generationConfig"]["maxOutputTokens"] == 256
      assert body["generationConfig"]["responseMimeType"] == "application/json"

      assert [
               %{
                 "functionDeclarations" => [
                   %{
                     "name" => "get_weather",
                     "description" => "Get weather",
                     "parameters" => %{"type" => "object"}
                   }
                 ]
               }
             ] = body["tools"]

      assert body["toolConfig"] == %{"functionCallingConfig" => %{"mode" => "AUTO"}}

      vertex_resp = %{
        "candidates" => [
          %{
            "content" => %{
              "role" => "model",
              "parts" => [
                %{
                  "functionCall" => %{
                    "name" => "get_weather",
                    "args" => %{"city" => "NYC"}
                  }
                }
              ]
            },
            "finishReason" => "STOP"
          }
        ],
        "usageMetadata" => %{
          "promptTokenCount" => 12,
          "candidatesTokenCount" => 8,
          "totalTokenCount" => 20
        }
      }

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(200, Jason.encode!(vertex_resp))
    end)

    params = %{
      "model" => "gemini-flash",
      "temperature" => 0.2,
      "max_tokens" => 256,
      "response_format" => %{"type" => "json_object"},
      "tool_choice" => "auto",
      "tools" => [
        %{
          "type" => "function",
          "function" => %{
            "name" => "get_weather",
            "description" => "Get weather",
            "parameters" => %{"type" => "object"}
          }
        }
      ],
      "messages" => [
        %{"role" => "system", "content" => "Be concise."},
        %{"role" => "user", "content" => "Weather in NYC?"}
      ]
    }

    assert {:ok, resp} = Vertex.chat_completion(deployment, params)
    assert resp["object"] == "chat.completion"
    assert resp["model"] == "gemini-flash"

    assert resp["usage"] == %{
             "prompt_tokens" => 12,
             "completion_tokens" => 8,
             "total_tokens" => 20
           }

    [choice] = resp["choices"]
    assert choice["finish_reason"] == "tool_calls"
    [tool_call] = choice["message"]["tool_calls"]
    assert tool_call["function"]["name"] == "get_weather"
    assert Jason.decode!(tool_call["function"]["arguments"]) == %{"city" => "NYC"}
  end

  test "translates Vertex SSE stream into OpenAI chat.completion.chunk frames", %{
    bypass: bypass,
    deployment: deployment
  } do
    expected_path =
      "/v1/projects/test-proj/locations/us-central1/publishers/google/models/gemini-2.5-flash:streamGenerateContent"

    Bypass.expect_once(bypass, "POST", expected_path, fn conn ->
      assert conn.query_string == "alt=sse"

      event1 =
        Jason.encode!(%{
          "candidates" => [
            %{"content" => %{"role" => "model", "parts" => [%{"text" => "Hello"}]}}
          ]
        })

      event2 =
        Jason.encode!(%{
          "candidates" => [
            %{
              "content" => %{"role" => "model", "parts" => [%{"text" => " world"}]},
              "finishReason" => "STOP"
            }
          ],
          "usageMetadata" => %{
            "promptTokenCount" => 4,
            "candidatesTokenCount" => 2,
            "totalTokenCount" => 6
          }
        })

      conn =
        conn
        |> Plug.Conn.put_resp_content_type("text/event-stream")
        |> Plug.Conn.send_chunked(200)

      {:ok, conn} = Plug.Conn.chunk(conn, "data: #{event1}\n\n")
      {:ok, conn} = Plug.Conn.chunk(conn, "data: #{event2}\n\n")
      conn
    end)

    on_chunk = fn chunk, acc ->
      {:ok, acc ++ [chunk]}
    end

    params = %{
      "model" => "gemini-flash",
      "stream" => true,
      "messages" => [%{"role" => "user", "content" => "Say hi"}]
    }

    assert {:ok, [frame1, frame2, "data: [DONE]\n\n"]} =
             Vertex.chat_completion_stream(deployment, params, [], on_chunk)

    assert "data: " <> json1 = String.trim(frame1)
    assert "data: " <> json2 = String.trim(frame2)

    parsed1 = Jason.decode!(json1)
    parsed2 = Jason.decode!(json2)

    assert parsed1["object"] == "chat.completion.chunk"
    assert parsed1["model"] == "gemini-flash"
    assert get_in(parsed1, ["choices", Access.at(0), "delta", "content"]) == "Hello"
    assert get_in(parsed2, ["choices", Access.at(0), "delta", "content"]) == " world"
    assert get_in(parsed2, ["choices", Access.at(0), "finish_reason"]) == "stop"
    assert parsed2["usage"]["total_tokens"] == 6
  end

  test "translates Vertex embeddings response to OpenAI format", %{
    bypass: bypass,
    deployment: deployment
  } do
    expected_path =
      "/v1/projects/test-proj/locations/us-central1/publishers/google/models/gemini-2.5-flash:predict"

    Bypass.expect_once(bypass, "POST", expected_path, fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)

      assert Jason.decode!(raw) == %{
               "instances" => [%{"content" => "alpha"}, %{"content" => "beta"}]
             }

      vertex_resp = %{
        "predictions" => [
          %{"embeddings" => %{"values" => [0.1, 0.2], "statistics" => %{"token_count" => 2}}},
          %{"embeddings" => %{"values" => [0.3, 0.4], "statistics" => %{"token_count" => 3}}}
        ]
      }

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(200, Jason.encode!(vertex_resp))
    end)

    assert {:ok, resp} =
             Vertex.embeddings(deployment, %{
               "model" => "gemini-flash",
               "input" => ["alpha", "beta"]
             })

    assert resp["object"] == "list"
    assert resp["model"] == "gemini-flash"
    assert length(resp["data"]) == 2
    assert get_in(resp, ["data", Access.at(1), "embedding"]) == [0.3, 0.4]
    assert resp["usage"] == %{"prompt_tokens" => 5, "total_tokens" => 5}
  end

  test "maps reasoning_effort and nested reasoning.effort to Vertex thinkingConfig and reports thought tokens" do
    base = %{"messages" => [%{"role" => "user", "content" => "Solve this"}]}

    assert Vertex.translate_chat_request(base)["generationConfig"] == nil

    assert Vertex.translate_chat_request(Map.put(base, "reasoning_effort", "xhigh"))[
             "generationConfig"
           ] == %{"thinkingConfig" => %{"thinkingLevel" => "XHIGH"}}

    assert Vertex.translate_chat_request(Map.put(base, "reasoning_effort", "minimal"))[
             "generationConfig"
           ] == %{"thinkingConfig" => %{"thinkingLevel" => "MINIMAL"}}

    assert Vertex.translate_chat_request(Map.put(base, "reasoning", %{"effort" => "low"}))[
             "generationConfig"
           ] == %{"thinkingConfig" => %{"thinkingLevel" => "LOW"}}

    assert Vertex.translate_chat_request(Map.put(base, "reasoning_effort", "   "))[
             "generationConfig"
           ] == nil

    resp =
      Vertex.translate_chat_response(
        %{
          "candidates" => [
            %{"content" => %{"parts" => [%{"text" => "42"}]}, "finishReason" => "STOP"}
          ],
          "usageMetadata" => %{
            "promptTokenCount" => 10,
            "candidatesTokenCount" => 5,
            "thoughtsTokenCount" => 128,
            "totalTokenCount" => 143
          }
        },
        "gemini-4-helium"
      )

    assert resp["usage"] == %{
             "prompt_tokens" => 10,
             "completion_tokens" => 5,
             "total_tokens" => 143,
             "completion_tokens_details" => %{"reasoning_tokens" => 128}
           }
  end
end
