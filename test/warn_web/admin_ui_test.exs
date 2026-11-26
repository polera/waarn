defmodule WarnWeb.AdminUITest do
  use ExUnit.Case, async: false

  @endpoint WarnWeb.OpsEndpoint

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Warn.{Auth, Cache, Config, SpendLogger}
  alias Warn.Router.DeploymentTracker

  setup do
    Auth.reset()
    Cache.reset()
    SpendLogger.reset()
    DeploymentTracker.reset()
    Auth.put_master_key(nil)
    Config.put_cache_settings(%{enabled: false, ttl_seconds: 300})
    Config.put_guardrails([])

    on_exit(fn ->
      Auth.put_master_key(nil)
      Auth.reset()
      Cache.reset()
      SpendLogger.reset()
      DeploymentTracker.reset()
      Config.put_cache_settings(%{enabled: false, ttl_seconds: 300})
      Config.put_guardrails([])
    end)

    {:ok, conn: build_conn()}
  end

  test "renders live dashboard in open dev mode and updates on PubSub spend events", %{conn: conn} do
    {:ok, view, html} = live(conn, "/")
    assert html =~ "Dashboard"
    assert html =~ "Open dev mode"
    assert html =~ "No requests recorded yet."

    SpendLogger.log(%{
      id: Ecto.UUID.generate(),
      request_id: "req-live-1",
      api_key_id: nil,
      team_id: nil,
      user_id: nil,
      model_name: "gemini-2.5-flash",
      provider: "vertex",
      prompt_tokens: 100,
      completion_tokens: 50,
      total_tokens: 150,
      spend_usd: 0.000045,
      latency_ms: 42,
      status: "ok",
      inserted_at: DateTime.utc_now()
    })

    updated = render(view)
    assert updated =~ "gemini-2.5-flash"
    assert updated =~ "vertex"
    assert updated =~ "42ms"
  end

  test "redirects to /login when master key is configured and authenticates via session", %{
    conn: conn
  } do
    Auth.put_master_key("sk-admin-secret")

    assert {:error, {:redirect, %{to: "/login"}}} = live(conn, "/")

    login_conn = get(build_conn(), "/login")
    assert html_response(login_conn, 200) =~ "Master Key"

    bad_conn = post(build_conn(), "/login", %{"master_key" => "wrong"})
    assert html_response(bad_conn, 401) =~ "Invalid master key"

    ok_conn = post(build_conn(), "/login", %{"master_key" => "sk-admin-secret"})
    assert redirected_to(ok_conn) == "/"

    {:ok, _view, html} = live(recycle(ok_conn), "/")
    assert html =~ "Dashboard"
    refute html =~ "Open dev mode"
  end

  test "serves admin static assets and bundled LiveView JS on OpsEndpoint" do
    for path <- [
          "/assets/admin.css",
          "/assets/admin.js",
          "/assets/phoenix/phoenix.min.js",
          "/assets/phoenix_live_view/phoenix_live_view.min.js"
        ] do
      conn = get(build_conn(), path)
      assert conn.status == 200
      assert byte_size(conn.resp_body) > 0
    end
  end

  test "generates and revokes virtual keys in KeysLive", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/keys")

    html =
      view
      |> form("form[phx-submit='generate']", %{
        "allowed_models" => "gpt-4o-mini",
        "max_budget_usd" => "25",
        "rpm_limit" => "30"
      })
      |> render_submit()

    assert html =~ "sk-warn-"
    assert html =~ "gpt-4o-mini"

    [key] = Auth.list_keys()

    revoked_html =
      view
      |> element("button[phx-click='revoke'][phx-value-id='#{key.id}']")
      |> render_click()

    assert revoked_html =~ "No virtual keys generated yet."
    assert Auth.list_keys() == []
  end

  test "creates org, team, and user in AccessLive", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/access")

    view
    |> form("form[phx-submit='create_org']", %{"name" => "Acme", "max_budget_usd" => "100"})
    |> render_submit()

    view
    |> form("form[phx-submit='create_team']", %{"name" => "Core"})
    |> render_submit()

    html =
      view
      |> form("form[phx-submit='create_user']", %{"email" => "eng@acme.test"})
      |> render_submit()

    assert html =~ "Acme"
    assert html =~ "Core"
    assert html =~ "eng@acme.test"
  end

  test "resets cooldown and runs playground in ModelsLive", %{conn: conn} do
    bypass = Bypass.open()

    Bypass.expect_once(bypass, "POST", "/v1/chat/completions", fn upstream ->
      upstream
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(
        200,
        Jason.encode!(%{
          "id" => "chatcmpl-pg",
          "object" => "chat.completion",
          "model" => "gpt-4o-mini",
          "choices" => [
            %{"index" => 0, "message" => %{"role" => "assistant", "content" => "playground ok"}}
          ],
          "usage" => %{"prompt_tokens" => 3, "completion_tokens" => 2, "total_tokens" => 5}
        })
      )
    end)

    Config.put_models([
      %{
        id: "pg-dep",
        model_name: "pg-model",
        provider: :openai,
        model: "gpt-4o-mini",
        api_base: "http://localhost:#{bypass.port}/v1",
        api_key: "sk-test"
      }
    ])

    DeploymentTracker.record_failure("pg-dep", 1, 60_000)

    {:ok, view, html} = live(conn, "/models")
    assert html =~ "cooldown"

    reset_html =
      view
      |> element("button[phx-click='clear_cooldown'][phx-value-id='pg-dep']")
      |> render_click()

    assert reset_html =~ "healthy"

    pg_html =
      view
      |> form("form[phx-submit='run_playground']", %{"model" => "pg-model", "prompt" => "ping"})
      |> render_submit()

    assert pg_html =~ "playground ok"
  end

  test "updates cache and guardrails at runtime in SettingsLive", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/settings")

    view
    |> form("form[phx-submit='save_cache']", %{"enabled" => "true", "ttl_seconds" => "120"})
    |> render_submit()

    assert Config.cache_settings() == %{enabled: true, ttl_seconds: 120}

    view
    |> form("form[phx-submit='save_guardrails']", %{
      "max_tokens_limit" => "512",
      "pii_enabled" => "true"
    })
    |> render_submit()

    assert [
             %{type: :max_tokens, max_tokens_limit: 512},
             %{type: :pii_redaction, redact_input: true, redact_output: true}
           ] = Config.guardrails()
  end
end
