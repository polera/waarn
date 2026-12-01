defmodule Waarn.SecurityTest do
  use ExUnit.Case, async: false

  @endpoint WaarnWeb.OpsEndpoint

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Waarn.{Auth, Budget, Cache, Config, Credentials, RateLimit, Security}
  alias Waarn.Guardrail.PIIRedaction

  setup do
    Auth.reset()
    Budget.reset()
    Cache.reset()
    Credentials.reset()
    RateLimit.reset()
    Auth.put_master_key(nil)
    Application.put_env(:waarn, :allow_open_dev_mode, true)
    Security.put_allow_private_upstreams(true)
    Config.put_models([])
    Config.put_router_settings(%{fallbacks: %{}, num_retries: 0})
    Config.put_cache_settings(%{enabled: false, ttl_seconds: 300})
    Config.put_guardrails([])
    Config.put_classifier_settings(%{enabled: false, routes: %{}})

    on_exit(fn ->
      Auth.put_master_key(nil)
      Application.put_env(:waarn, :allow_open_dev_mode, true)
      Security.put_allow_private_upstreams(true)
      Auth.reset()
      Budget.reset()
      Cache.reset()
      Credentials.reset()
      RateLimit.reset()
      Config.put_models([])
      Config.put_router_settings(%{fallbacks: %{}, num_retries: 0})
      Config.put_cache_settings(%{enabled: false, ttl_seconds: 300})
      Config.put_guardrails([])
      Config.put_classifier_settings(%{enabled: false, routes: %{}})
    end)

    :ok
  end

  test "blocks SSRF URLs, private IPs, and path traversal when private upstreams are disabled" do
    Security.put_allow_private_upstreams(false)

    assert {:error, :insecure_upstream_scheme} =
             Security.validate_upstream_url("http://api.openai.com/v1")

    for blocked <- [
          "https://127.0.0.1/v1",
          "https://localhost/v1",
          "https://169.254.169.254/latest/meta-data",
          "https://metadata.google.internal/computeMetadata/v1",
          "https://10.0.0.5/v1",
          "https://172.16.0.1/v1",
          "https://192.168.1.10/v1",
          "https://[::1]/v1"
        ] do
      assert {:error, :blocked_upstream_host} = Security.validate_upstream_url(blocked)
    end

    assert {:error, :invalid_upstream_url} =
             Security.validate_upstream_url("https://user:pass@api.openai.com/v1")

    assert {:error, :blocked_upstream_host} =
             Config.upsert_deployment(%{
               "model_name" => "ssrf-test",
               "provider" => "openai",
               "model" => "gpt-4o",
               "api_base" => "https://169.254.169.254"
             })

    assert {:error, :unsupported_provider} =
             Config.upsert_deployment(%{
               "model_name" => "bad-prov",
               "provider" => "not_a_real_provider_#{System.unique_integer()}",
               "model" => "x"
             })

    assert {:error, :invalid_credentials_path} =
             Security.validate_credentials_path("/etc/passwd")

    assert {:error, :invalid_credentials_path} =
             Security.validate_credentials_path("/secrets/../etc/passwd")

    assert {:error, :invalid_credentials_path} =
             Credentials.put_credential("bad-gcp", :vertex, %{"credentials_file" => "/etc/passwd"})

    assert {:ok, "/secrets/gcp.json"} =
             Security.validate_credentials_path("/secrets/gcp.json")

    assert Security.sanitize_audio_content_type("audio/mpeg; charset=utf-8") == "audio/mpeg"
    assert Security.sanitize_audio_content_type("text/html") == "audio/mpeg"
  end

  test "isolates response cache across different tenants/keys" do
    Config.put_cache_settings(%{enabled: true, ttl_seconds: 300})

    {:ok, key_a} = Auth.generate_key(%{})
    {:ok, key_b} = Auth.generate_key(%{})

    params = %{"model" => "gpt-4o", "messages" => [%{"role" => "user", "content" => "secret"}]}

    Cache.put(:chat_completions, params, %{"choices" => [%{"content" => "tenant-a"}]},
      principal: key_a
    )

    assert {:hit, %{"choices" => [%{"content" => "tenant-a"}]}} =
             Cache.get(:chat_completions, params, principal: key_a)

    assert :miss = Cache.get(:chat_completions, params, principal: key_b)
  end

  test "enforces allowed_models across fallbacks and user-level budgets" do
    bypass = Bypass.open()

    Bypass.expect(bypass, "POST", "/v1/chat/completions", fn upstream ->
      {:ok, body, upstream} = Plug.Conn.read_body(upstream)
      decoded = Jason.decode!(body)

      case decoded["model"] do
        "primary-down" ->
          upstream
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.resp(503, Jason.encode!(%{"error" => %{"message" => "down"}}))

        _ ->
          upstream
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.resp(
            200,
            Jason.encode!(%{
              "id" => "chatcmpl-1",
              "object" => "chat.completion",
              "model" => decoded["model"],
              "choices" => [
                %{"index" => 0, "message" => %{"role" => "assistant", "content" => "ok"}}
              ],
              "usage" => %{
                "prompt_tokens" => 1000,
                "completion_tokens" => 500,
                "total_tokens" => 1500
              }
            })
          )
      end
    end)

    Config.put_models([
      %{
        id: "dep-cheap",
        model_name: "cheap",
        provider: :openai,
        model: "primary-down",
        api_base: "http://localhost:#{bypass.port}/v1",
        api_key: "sk-test"
      },
      %{
        id: "dep-expensive",
        model_name: "expensive",
        provider: :openai,
        model: "gpt-4o",
        api_base: "http://localhost:#{bypass.port}/v1",
        api_key: "sk-test"
      }
    ])

    Config.put_router_settings(%{fallbacks: %{"cheap" => ["expensive"]}, num_retries: 0})

    {:ok, restricted_key} = Auth.generate_key(%{"allowed_models" => ["cheap"]})

    assert {:error, {:upstream_error, 503, _}} =
             Waarn.Router.chat_completion(
               %{"model" => "cheap", "messages" => [%{"role" => "user", "content" => "hi"}]},
               principal: restricted_key
             )

    {:ok, user} = Auth.create_user(%{"email" => "capped@acme.test", "max_budget_usd" => 0.005})
    {:ok, user_key} = Auth.generate_key(%{"user_id" => user.id})

    assert {:ok, _} =
             Waarn.Router.chat_completion(
               %{"model" => "expensive", "messages" => [%{"role" => "user", "content" => "hi"}]},
               principal: user_key
             )

    assert {:error, :budget_exceeded} = Budget.check_budget(user_key)
  end

  test "fails closed when open dev mode is disabled, invalidates sessions on master key rotation, protects ops routes, and rate-limits login" do
    Application.put_env(:waarn, :allow_open_dev_mode, false)
    Auth.put_master_key(nil)
    assert Auth.auth_required?()

    unauth_metrics = get(build_conn(), "/metrics")
    assert unauth_metrics.status == 401

    Auth.put_master_key("sk-master-v1")

    metrics_unauth = get(build_conn(), "/metrics")
    assert metrics_unauth.status == 401

    metrics_auth =
      build_conn()
      |> Plug.Conn.put_req_header("authorization", "Bearer sk-master-v1")
      |> get("/metrics")

    assert metrics_auth.status == 200

    login_conn = post(build_conn(), "/login", %{"master_key" => "sk-master-v1"})
    assert login_conn.status == 302

    Auth.put_master_key("sk-master-v2")

    assert {:error, {:redirect, %{to: "/login"}}} = live(recycle(login_conn), "/")

    RateLimit.reset()

    for _ <- 1..10 do
      resp =
        Phoenix.ConnTest.dispatch(build_conn(), WaarnWeb.OpsEndpoint, :post, "/login", %{
          "master_key" => "wrong"
        })

      assert resp.status == 401
    end

    throttled =
      Phoenix.ConnTest.dispatch(build_conn(), WaarnWeb.OpsEndpoint, :post, "/login", %{
        "master_key" => "wrong"
      })

    assert throttled.status == 429
    assert Plug.Conn.get_resp_header(throttled, "retry-after") != []
  end

  test "validates admin API params, traceparent headers, and Luhn/streaming PII redaction" do
    Auth.put_master_key("sk-admin")

    missing =
      build_conn()
      |> Plug.Conn.put_req_header("authorization", "Bearer sk-admin")
      |> Phoenix.ConnTest.dispatch(WaarnWeb.Endpoint, :post, "/organization/delete", %{})

    assert missing.status == 400
    assert Plug.Conn.get_resp_header(missing, "x-content-type-options") == ["nosniff"]

    {:ok, _} = Auth.create_user(%{"email" => "dup@acme.test"})

    dup =
      build_conn()
      |> Plug.Conn.put_req_header("authorization", "Bearer sk-admin")
      |> Phoenix.ConnTest.dispatch(WaarnWeb.Endpoint, :post, "/user/new", %{
        "email" => "DUP@acme.test"
      })

    assert dup.status == 409

    neg =
      build_conn()
      |> Plug.Conn.put_req_header("authorization", "Bearer sk-admin")
      |> Phoenix.ConnTest.dispatch(WaarnWeb.Endpoint, :post, "/organization/new", %{
        "name" => "Bad",
        "max_budget_usd" => -5
      })

    assert neg.status == 400

    bad_trace =
      build_conn()
      |> Plug.Conn.put_req_header("traceparent", "invalid\r\nheader")
      |> Phoenix.ConnTest.dispatch(WaarnWeb.Endpoint, :get, "/health")

    [tp] = Plug.Conn.get_resp_header(bad_trace, "traceparent")
    assert Regex.match?(~r/\A00-[0-9a-f]{32}-[0-9a-f]{16}-[0-9a-f]{2}\z/, tp)

    assert PIIRedaction.redact_text("card 4532-0151-1283-0366") == "card [REDACTED_CC]"
    assert PIIRedaction.redact_text("id 1234-5678-9012-3456") == "id 1234-5678-9012-3456"

    sse =
      "data: " <>
        Jason.encode!(%{"choices" => [%{"delta" => %{"content" => "mail alice@example.com"}}]}) <>
        "\n\n"

    assert PIIRedaction.redact_sse_chunk(sse) =~ "[REDACTED_EMAIL]"
  end
end
