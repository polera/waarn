defmodule WaarnWeb.GatewayTest do
  use WaarnWeb.ConnCase, async: false

  setup %{conn: conn} do
    Waarn.Auth.reset()
    {:ok, %{key: api_key}} = Waarn.Auth.generate_key()

    on_exit(fn -> Waarn.Auth.reset() end)

    bypass = Bypass.open()

    Waarn.Config.put_models([
      %{
        model_name: "gpt-alias",
        provider: :openai,
        model: "gpt-4o-mini",
        api_base: "http://localhost:#{bypass.port}/v1",
        api_key: "sk-test",
        headers: %{}
      },
      %{
        model_name: "vertex-alias",
        provider: :vertex,
        model: "gemini-2.5-flash",
        project_id: "proj-1",
        location: "us-central1",
        api_base: "http://localhost:#{bypass.port}",
        access_token: "ya29.test",
        headers: %{}
      }
    ])

    {:ok, conn: put_req_header(conn, "authorization", "Bearer #{api_key}"), bypass: bypass}
  end

  test "GET /health returns ok", %{conn: conn} do
    conn = get(conn, "/health")
    assert json_response(conn, 200) == %{"status" => "ok"}
  end

  test "ops router serves OpenAPI spec, Swagger UI, and metrics while main port omits them", %{
    conn: conn
  } do
    assert get(conn, "/metrics").status == 404
    assert get(build_conn(), "/swaggerui").status == 404

    openapi_conn = Plug.Test.conn(:get, "/api/openapi") |> WaarnWeb.OpsEndpoint.call([])
    spec = Jason.decode!(openapi_conn.resp_body)

    assert openapi_conn.status == 200
    assert spec["info"]["title"] == "waarn AI Gateway"
    assert Map.has_key?(spec["paths"], "/v1/chat/completions")
    assert Map.has_key?(spec["paths"], "/v1/embeddings")
    assert Map.has_key?(spec["paths"], "/v1/models")
    assert Map.has_key?(spec["paths"], "/v1/model/info")
    assert Map.has_key?(spec["paths"], "/v1/responses")
    assert Map.has_key?(spec["paths"], "/v1/messages")

    swagger_conn = Plug.Test.conn(:get, "/swaggerui") |> WaarnWeb.OpsEndpoint.call([])
    assert swagger_conn.status == 200
    assert swagger_conn.resp_body =~ "/api/openapi"
  end

  test "GET /v1/models lists configured models", %{conn: conn} do
    conn = get(conn, "/v1/models")
    resp = json_response(conn, 200)

    assert resp["object"] == "list"
    ids = Enum.map(resp["data"], & &1["id"]) |> Enum.sort()
    assert ids == ["gpt-alias", "vertex-alias"]
  end

  test "GET /v1/model/info returns LiteLLM-shaped metadata including reasoning effort levels", %{
    conn: conn,
    bypass: bypass
  } do
    Waarn.Config.put_models([
      %{
        model_name: "gemini-4-helium",
        provider: :vertex,
        model: "gemini-4-helium",
        project_id: "proj-1",
        location: "global",
        api_base: "http://localhost:#{bypass.port}",
        access_token: "ya29.test",
        headers: %{},
        model_info: %{
          "supports_function_calling" => true,
          "supports_vision" => true,
          "supports_pdf_input" => true,
          "max_input_tokens" => 1_048_576,
          "max_output_tokens" => 65_536,
          "reasoning_effort_levels" => ["minimal", "low", "medium", "high", "xhigh"],
          "default_reasoning_effort" => "high"
        }
      },
      %{
        model_name: "gpt-alias",
        provider: :openai,
        model: "gpt-4o-mini",
        api_base: "http://localhost:#{bypass.port}/v1",
        api_key: "sk-test",
        headers: %{}
      }
    ])

    resp = conn |> get("/v1/model/info") |> json_response(200)
    by_name = Map.new(resp["data"], &{&1["model_name"], &1})

    helium = Map.fetch!(by_name, "gemini-4-helium")
    assert helium["litellm_params"] == %{"model" => "vertex/gemini-4-helium"}
    assert helium["model_info"]["id"] == "gemini-4-helium"
    assert helium["model_info"]["mode"] == "chat"
    assert helium["model_info"]["supports_reasoning"] == true
    assert helium["model_info"]["supports_function_calling"] == true
    assert helium["model_info"]["supports_vision"] == true
    assert helium["model_info"]["supports_pdf_input"] == true
    assert helium["model_info"]["max_input_tokens"] == 1_048_576
    assert helium["model_info"]["max_output_tokens"] == 65_536

    assert helium["model_info"]["reasoning_effort_levels"] == [
             "minimal",
             "low",
             "medium",
             "high",
             "xhigh"
           ]

    assert helium["model_info"]["default_reasoning_effort"] == "high"
    assert "reasoning_effort" in helium["model_info"]["supported_openai_params"]
    refute Map.has_key?(helium["model_info"], "input_cost_per_token")

    gpt = Map.fetch!(by_name, "gpt-alias")
    assert gpt["litellm_params"] == %{"model" => "openai/gpt-4o-mini"}
    assert gpt["model_info"]["mode"] == "chat"
    assert_in_delta gpt["model_info"]["input_cost_per_token"], 0.15 / 1_000_000.0, 1.0e-12
    assert_in_delta gpt["model_info"]["output_cost_per_token"], 0.60 / 1_000_000.0, 1.0e-12
  end

  test "POST /v1/responses forwards reasoning.effort to Vertex thinkingConfig", %{
    conn: conn,
    bypass: bypass
  } do
    path =
      "/v1/projects/proj-1/locations/us-central1/publishers/google/models/gemini-2.5-flash:generateContent"

    Bypass.expect_once(bypass, "POST", path, fn upstream ->
      {:ok, raw, upstream} = Plug.Conn.read_body(upstream)
      body = Jason.decode!(raw)

      assert body["generationConfig"]["thinkingConfig"] == %{"thinkingLevel" => "XHIGH"}

      upstream
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(
        200,
        Jason.encode!(%{
          "candidates" => [
            %{
              "content" => %{"role" => "model", "parts" => [%{"text" => "reasoned"}]},
              "finishReason" => "STOP"
            }
          ],
          "usageMetadata" => %{
            "promptTokenCount" => 3,
            "candidatesTokenCount" => 2,
            "totalTokenCount" => 5
          }
        })
      )
    end)

    resp =
      conn
      |> post("/v1/responses", %{
        "model" => "vertex-alias",
        "input" => "think hard",
        "reasoning" => %{"effort" => "xhigh"}
      })
      |> json_response(200)

    assert resp["output_text"] == "reasoned"
  end

  test "POST /v1/chat/completions returns 404 for unknown model", %{conn: conn} do
    conn =
      post(conn, "/v1/chat/completions", %{
        "model" => "nonexistent",
        "messages" => [%{"role" => "user", "content" => "hi"}]
      })

    assert %{"error" => %{"type" => "invalid_request_error"}} = json_response(conn, 404)
  end

  test "POST /v1/chat/completions routes to Vertex and records Prometheus metrics", %{
    conn: conn,
    bypass: bypass
  } do
    path =
      "/v1/projects/proj-1/locations/us-central1/publishers/google/models/gemini-2.5-flash:generateContent"

    Bypass.expect_once(bypass, "POST", path, fn upstream ->
      upstream
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(
        200,
        Jason.encode!(%{
          "candidates" => [
            %{
              "content" => %{"role" => "model", "parts" => [%{"text" => "from vertex"}]},
              "finishReason" => "STOP"
            }
          ],
          "usageMetadata" => %{
            "promptTokenCount" => 3,
            "candidatesTokenCount" => 2,
            "totalTokenCount" => 5
          }
        })
      )
    end)

    resp_conn =
      post(conn, "/v1/chat/completions", %{
        "model" => "vertex-alias",
        "messages" => [%{"role" => "user", "content" => "hello"}]
      })

    body = json_response(resp_conn, 200)
    assert body["model"] == "vertex-alias"
    assert get_in(body, ["choices", Access.at(0), "message", "content"]) == "from vertex"

    metrics_conn = Plug.Test.conn(:get, "/metrics") |> WaarnWeb.OpsEndpoint.call([])
    assert metrics_conn.status == 200
    assert metrics_conn.resp_body =~ "waarn_request_count"
  end

  test "POST /v1/chat/completions streams SSE chunks from OpenAI", %{
    conn: conn,
    bypass: bypass
  } do
    Bypass.expect_once(bypass, "POST", "/v1/chat/completions", fn upstream ->
      chunk =
        Jason.encode!(%{
          "id" => "chatcmpl-stream",
          "object" => "chat.completion.chunk",
          "model" => "gpt-4o-mini",
          "choices" => [
            %{"index" => 0, "delta" => %{"content" => "streamed"}, "finish_reason" => "stop"}
          ]
        })

      upstream
      |> Plug.Conn.put_resp_content_type("text/event-stream")
      |> Plug.Conn.resp(200, "data: #{chunk}\n\ndata: [DONE]\n\n")
    end)

    resp_conn =
      conn
      |> put_req_header("user-agent", "opencode/latest/2.2.7/cli")
      |> post("/v1/chat/completions", %{
        "model" => "gpt-alias",
        "stream" => true,
        "messages" => [%{"role" => "user", "content" => "stream please"}]
      })

    assert resp_conn.status == 200
    assert get_resp_header(resp_conn, "content-type") |> List.first() =~ "text/event-stream"
    assert resp_conn.resp_body =~ "\"model\":\"gpt-alias\""
    assert resp_conn.resp_body =~ "\"content\":\"streamed\""
    assert resp_conn.resp_body =~ "data: [DONE]"

    assert [%{agent_harness: "OpenCode", agent_version: "2.2.7"}] =
             Waarn.SpendLogger.list_recent(1)
  end

  test "POST /v1/responses translates OpenAI Responses API through router", %{
    conn: conn,
    bypass: bypass
  } do
    Bypass.expect_once(bypass, "POST", "/v1/chat/completions", fn upstream ->
      {:ok, raw, upstream} = Plug.Conn.read_body(upstream)
      body = Jason.decode!(raw)

      assert body["messages"] == [
               %{"role" => "system", "content" => "Be brief"},
               %{"role" => "user", "content" => "Hello"}
             ]

      upstream
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(
        200,
        Jason.encode!(%{
          "id" => "chatcmpl-resp",
          "object" => "chat.completion",
          "created" => 1_700_000_000,
          "model" => "gpt-4o-mini",
          "choices" => [
            %{
              "index" => 0,
              "message" => %{"role" => "assistant", "content" => "Hi!"},
              "finish_reason" => "stop"
            }
          ],
          "usage" => %{"prompt_tokens" => 5, "completion_tokens" => 2, "total_tokens" => 7}
        })
      )
    end)

    resp_conn =
      post(conn, "/v1/responses", %{
        "model" => "gpt-alias",
        "instructions" => "Be brief",
        "input" => "Hello"
      })

    body = json_response(resp_conn, 200)
    assert body["object"] == "response"
    assert body["status"] == "completed"
    assert body["output_text"] == "Hi!"
    assert body["usage"] == %{"input_tokens" => 5, "output_tokens" => 2, "total_tokens" => 7}
  end

  test "POST /v1/messages provides Anthropic Messages API compatibility", %{
    conn: conn,
    bypass: bypass
  } do
    Bypass.expect_once(bypass, "POST", "/v1/chat/completions", fn upstream ->
      upstream
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(
        200,
        Jason.encode!(%{
          "id" => "chatcmpl-anth",
          "object" => "chat.completion",
          "created" => 1_700_000_000,
          "model" => "gpt-4o-mini",
          "choices" => [
            %{
              "index" => 0,
              "message" => %{"role" => "assistant", "content" => "Anthropic compat"},
              "finish_reason" => "stop"
            }
          ],
          "usage" => %{"prompt_tokens" => 4, "completion_tokens" => 3, "total_tokens" => 7}
        })
      )
    end)

    resp_conn =
      post(conn, "/v1/messages", %{
        "model" => "gpt-alias",
        "max_tokens" => 128,
        "system" => "Helpful",
        "messages" => [%{"role" => "user", "content" => "Hello"}]
      })

    body = json_response(resp_conn, 200)
    assert body["type"] == "message"
    assert body["role"] == "assistant"
    assert body["stop_reason"] == "end_turn"
    assert body["content"] == [%{"type" => "text", "text" => "Anthropic compat"}]
    assert body["usage"] == %{"input_tokens" => 4, "output_tokens" => 3}
  end
end
