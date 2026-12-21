defmodule WaarnWeb.CacheGuardrailTraceTest do
  use WaarnWeb.ConnCase, async: false

  alias Waarn.{Auth, Cache, Config}

  setup do
    Auth.reset()
    Cache.reset()
    Config.put_cache_settings(%{enabled: false, ttl_seconds: 300})
    Config.put_guardrails([])
    {:ok, %{key: api_key}} = Auth.generate_key()

    on_exit(fn ->
      Auth.reset()
      Cache.reset()
      Config.put_cache_settings(%{enabled: false, ttl_seconds: 300})
      Config.put_guardrails([])
    end)

    bypass = Bypass.open()

    Config.put_models([
      %{
        id: "cache-gpt",
        model_name: "gpt-4o-mini",
        provider: :openai,
        model: "gpt-4o-mini",
        api_base: "http://localhost:#{bypass.port}/v1",
        api_key: "sk-test"
      }
    ])

    {:ok, bypass: bypass, api_key: api_key}
  end

  test "caches identical chat completions and honors Cache-Control: no-cache", %{
    bypass: bypass,
    api_key: api_key
  } do
    Config.put_cache_settings(%{enabled: true, ttl_seconds: 60})

    Bypass.expect_once(bypass, "POST", "/v1/chat/completions", fn upstream ->
      upstream
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(
        200,
        Jason.encode!(%{
          "id" => "chatcmpl-cached",
          "object" => "chat.completion",
          "model" => "gpt-4o-mini",
          "choices" => [
            %{"index" => 0, "message" => %{"role" => "assistant", "content" => "cached"}}
          ],
          "usage" => %{"prompt_tokens" => 5, "completion_tokens" => 3, "total_tokens" => 8}
        })
      )
    end)

    payload = %{
      "model" => "gpt-4o-mini",
      "messages" => [%{"role" => "user", "content" => "hello"}]
    }

    first = post(authed_conn(api_key), "/v1/chat/completions", payload)
    assert first.status == 200
    assert get_resp_header(first, "x-waarn-cache") == ["MISS"]

    second = post(authed_conn(api_key), "/v1/chat/completions", payload)
    assert second.status == 200
    assert get_resp_header(second, "x-waarn-cache") == ["HIT"]
    assert json_response(second, 200)["id"] == "chatcmpl-cached"

    low_key = Cache.cache_key(:chat, Map.put(payload, "reasoning_effort", "low"))
    xhigh_key = Cache.cache_key(:chat, Map.put(payload, "reasoning_effort", "xhigh"))
    nested_key = Cache.cache_key(:chat, Map.put(payload, "reasoning", %{"effort" => "xhigh"}))
    refute low_key == xhigh_key
    refute xhigh_key == nested_key

    Bypass.expect_once(bypass, "POST", "/v1/chat/completions", fn upstream ->
      upstream
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(
        200,
        Jason.encode!(%{
          "id" => "chatcmpl-fresh",
          "object" => "chat.completion",
          "model" => "gpt-4o-mini",
          "choices" => [
            %{"index" => 0, "message" => %{"role" => "assistant", "content" => "fresh"}}
          ]
        })
      )
    end)

    bypassed =
      authed_conn(api_key)
      |> put_req_header("cache-control", "no-cache")
      |> post("/v1/chat/completions", payload)

    assert json_response(bypassed, 200)["id"] == "chatcmpl-fresh"

    metrics = Plug.Test.conn(:get, "/metrics") |> WaarnWeb.OpsEndpoint.call([])
    assert metrics.resp_body =~ "waarn_cache_access_count"
    assert metrics.resp_body =~ "waarn_tokens_total"
  end

  test "MaxTokens guardrail blocks oversized requests before upstream call", %{api_key: api_key} do
    Config.put_guardrails([%{type: :max_tokens, max_tokens_limit: 100}])

    resp =
      post(authed_conn(api_key), "/v1/chat/completions", %{
        "model" => "gpt-4o-mini",
        "max_tokens" => 500,
        "messages" => [%{"role" => "user", "content" => "hi"}]
      })

    assert %{"error" => %{"type" => "guardrail_blocked"}} = json_response(resp, 400)

    metrics = Plug.Test.conn(:get, "/metrics") |> WaarnWeb.OpsEndpoint.call([])
    assert metrics.resp_body =~ "waarn_guardrail_blocked_count"
  end

  test "PIIRedaction guardrail redacts input and output PII", %{
    bypass: bypass,
    api_key: api_key
  } do
    Config.put_guardrails([%{type: :pii_redaction, redact_input: true, redact_output: true}])

    Bypass.expect_once(bypass, "POST", "/v1/chat/completions", fn upstream ->
      {:ok, raw, upstream} = Plug.Conn.read_body(upstream)
      body = Jason.decode!(raw)
      [%{"content" => user_text}] = body["messages"]

      assert user_text == "Contact [REDACTED_EMAIL] or SSN [REDACTED_SSN]"

      upstream
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(
        200,
        Jason.encode!(%{
          "id" => "chatcmpl-pii",
          "object" => "chat.completion",
          "model" => "gpt-4o-mini",
          "choices" => [
            %{
              "index" => 0,
              "message" => %{
                "role" => "assistant",
                "content" => "Reply to admin@example.com"
              }
            }
          ]
        })
      )
    end)

    resp =
      post(authed_conn(api_key), "/v1/chat/completions", %{
        "model" => "gpt-4o-mini",
        "messages" => [
          %{"role" => "user", "content" => "Contact jane@doe.com or SSN 123-45-6789"}
        ]
      })

    body = json_response(resp, 200)

    assert get_in(body, ["choices", Access.at(0), "message", "content"]) ==
             "Reply to [REDACTED_EMAIL]"
  end

  test "propagates W3C traceparent header" do
    incoming = "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01"

    conn =
      build_conn()
      |> put_req_header("traceparent", incoming)
      |> get("/health")

    assert conn.status == 200
    assert get_resp_header(conn, "traceparent") == [incoming]

    auto_conn = get(build_conn(), "/health")
    [generated] = get_resp_header(auto_conn, "traceparent")
    assert String.starts_with?(generated, "00-")
  end
end
