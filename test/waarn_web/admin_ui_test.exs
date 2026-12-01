defmodule WaarnWeb.AdminUITest do
  use ExUnit.Case, async: false

  @endpoint WaarnWeb.OpsEndpoint

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Waarn.{Auth, Cache, Config, Credentials, SpendLogger}
  alias Waarn.Router.DeploymentTracker

  setup do
    Auth.reset()
    Cache.reset()
    Credentials.reset()
    SpendLogger.reset()
    DeploymentTracker.reset()
    Auth.put_master_key(nil)
    Config.put_models([])

    Config.put_router_settings(%{
      routing_strategy: :round_robin,
      num_retries: 1,
      cooldown_time_ms: 30_000,
      failure_threshold: 2,
      fallbacks: %{}
    })

    Config.put_cache_settings(%{enabled: false, ttl_seconds: 300})
    Config.put_guardrails([])
    Config.put_classifier_settings(%{enabled: false, routes: %{}})

    on_exit(fn ->
      Auth.put_master_key(nil)
      Auth.reset()
      Cache.reset()
      Credentials.reset()
      SpendLogger.reset()
      DeploymentTracker.reset()
      Config.put_models([])

      Config.put_router_settings(%{
        routing_strategy: :round_robin,
        num_retries: 1,
        cooldown_time_ms: 30_000,
        failure_threshold: 2,
        fallbacks: %{}
      })

      Config.put_cache_settings(%{enabled: false, ttl_seconds: 300})
      Config.put_guardrails([])
      Config.put_classifier_settings(%{enabled: false, routes: %{}})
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
      agent_harness: "OpenCode",
      agent_version: "1.2.3",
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
    assert has_element?(view, "th", "Agent Harness")
    assert has_element?(view, "td", "OpenCode 1.2.3")

    {:ok, usage, _html} = live(conn, "/usage")
    assert has_element?(usage, "th", "Agent Harness")
    assert has_element?(usage, "td", "OpenCode 1.2.3")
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

    css_conn = get(build_conn(), "/assets/admin.css")
    assert Plug.Conn.get_resp_header(css_conn, "cache-control") == ["no-cache"]

    page_conn = get(build_conn(), "/")
    assert page_conn.resp_body =~ ~r"/assets/admin\.css\?v=[0-9a-f]{12}"
    assert page_conn.resp_body =~ ~r"/assets/admin\.js\?v=[0-9a-f]{12}"
    assert page_conn.resp_body =~ "phx-track-static"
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

    assert html =~ "sk-waarn-"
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

  test "supports full CRUD for orgs, teams, and users in AccessLive", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/access")

    refute has_element?(view, "#user-role option[value='admin']")

    view
    |> form("form[phx-submit='create_org']", %{"name" => "Acme", "max_budget_usd" => "100"})
    |> render_submit()

    [org] = Auth.list_organizations()

    view
    |> element("button[phx-click='edit_org'][phx-value-id='#{org.id}']")
    |> render_click()

    updated_org_html =
      view
      |> form("form[phx-submit='update_org']", %{
        "name" => "Acme Global",
        "max_budget_usd" => "250.5"
      })
      |> render_submit()

    assert updated_org_html =~ "Acme Global"
    assert Auth.get_organization(org.id).max_budget_usd == 250.5

    view
    |> form("form[phx-submit='create_team']", %{
      "name" => "Core",
      "organization_id" => org.id,
      "max_budget_usd" => "50",
      "rpm_limit" => "60",
      "tpm_limit" => "50000"
    })
    |> render_submit()

    [team] = Auth.list_teams()

    view
    |> element("button[phx-click='edit_team'][phx-value-id='#{team.id}']")
    |> render_click()

    updated_team_html =
      view
      |> form("form[phx-submit='update_team']", %{
        "name" => "Platform Eng",
        "organization_id" => org.id,
        "rpm_limit" => "120"
      })
      |> render_submit()

    assert updated_team_html =~ "Platform Eng"
    assert Auth.get_team(team.id).rpm_limit == 120

    view
    |> form("form[phx-submit='create_user']", %{
      "email" => "eng@acme.test",
      "team_id" => team.id,
      "role" => "org_admin",
      "max_budget_usd" => "20"
    })
    |> render_submit()

    [user] = Auth.list_users()
    assert user.role == "org_admin"
    assert user.team_id == team.id

    view
    |> element("button[phx-click='edit_user'][phx-value-id='#{user.id}']")
    |> render_click()

    assert has_element?(view, "#user-role option[value='org_admin'][selected]")

    updated_user_html =
      view
      |> form("form[phx-submit='update_user']", %{
        "email" => "lead@acme.test",
        "team_id" => team.id,
        "role" => "global_admin",
        "max_budget_usd" => "75"
      })
      |> render_submit()

    assert updated_user_html =~ "lead@acme.test"
    assert Auth.get_user(user.id).role == "global_admin"
    assert Auth.get_user(user.id).max_budget_usd == 75.0

    view
    |> element("button[phx-click='edit_user'][phx-value-id='#{user.id}']")
    |> render_click()

    assert has_element?(view, "#user-role option[value='global_admin'][selected]")

    view
    |> element("button[phx-click='delete_user'][phx-value-id='#{user.id}']")
    |> render_click()

    assert Auth.list_users() == []

    view
    |> element("button[phx-click='delete_org'][phx-value-id='#{org.id}']")
    |> render_click()

    assert Auth.list_organizations() == []
    assert Auth.list_teams() == []
  end

  test "edits virtual key limits and scope in KeysLive", %{conn: conn} do
    {:ok, org} = Auth.create_organization(%{"name" => "OrgA"})
    {:ok, team} = Auth.create_team(%{"name" => "TeamA", "organization_id" => org.id})
    {:ok, user} = Auth.create_user(%{"email" => "u@orga.test", "team_id" => team.id})

    {:ok, view, _html} = live(conn, "/keys")

    view
    |> form("form[phx-submit='generate']", %{
      "allowed_models" => "gpt-4o-mini",
      "rpm_limit" => "10"
    })
    |> render_submit()

    [key] = Auth.list_keys()

    view
    |> element("button[phx-click='edit_key'][phx-value-id='#{key.id}']")
    |> render_click()

    updated_html =
      view
      |> form("form[phx-submit='update_key']", %{
        "allowed_models" => "gpt-4o, claude-sonnet",
        "max_budget_usd" => "42.5",
        "rpm_limit" => "90",
        "tpm_limit" => "150000",
        "organization_id" => org.id,
        "team_id" => team.id,
        "user_id" => user.id
      })
      |> render_submit()

    assert updated_html =~ "gpt-4o, claude-sonnet"
    assert updated_html =~ "OrgA / TeamA / u@orga.test"

    {:ok, refreshed} = Auth.get_key_info(key.id)
    assert refreshed.allowed_models == ["gpt-4o", "claude-sonnet"]
    assert refreshed.max_budget_usd == 42.5
    assert refreshed.rpm_limit == 90
    assert refreshed.tpm_limit == 150_000
    assert refreshed.organization_id == org.id
    assert refreshed.team_id == team.id
    assert refreshed.user_id == user.id
  end

  test "creates, updates, and deletes model deployments in ModelsLive", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/models")

    created_html =
      view
      |> form("form[phx-submit='save_deployment']", %{
        "model_name" => "fast-chat",
        "provider" => "openai",
        "model" => "gpt-4o-mini",
        "credential_name" => "openai-default",
        "priority" => "1",
        "weight" => "5"
      })
      |> render_submit()

    assert created_html =~ "fast-chat"
    assert created_html =~ "openai-default"

    [dep] = Config.list_all_deployments()

    view
    |> element("button[phx-click='edit_deployment'][phx-value-id='#{dep.id}']")
    |> render_click()

    updated_html =
      view
      |> form("form[phx-submit='save_deployment']", %{
        "model_name" => "fast-chat",
        "provider" => "anthropic",
        "model" => "claude-sonnet-4-20250514",
        "credential_name" => "anthropic-default",
        "priority" => "0",
        "weight" => "10"
      })
      |> render_submit()

    assert updated_html =~ "claude-sonnet-4-20250514"
    assert updated_html =~ "anthropic-default"

    {:ok, refreshed} = Config.get_deployment(dep.id)
    assert refreshed.provider == :anthropic
    assert refreshed.weight == 10

    deleted_html =
      view
      |> element("button[phx-click='delete_deployment'][phx-value-id='#{dep.id}']")
      |> render_click()

    assert deleted_html =~ "No model deployments configured yet."
    assert Config.list_all_deployments() == []
  end

  test "creates, updates without wiping untouched secrets, and deletes credentials in SettingsLive",
       %{conn: conn} do
    {:ok, view, _html} = live(conn, "/settings")

    view
    |> form("form[phx-submit='save_credential']", %{
      "name" => "primary-key",
      "provider" => "openai",
      "api_key" => "sk-initial-secret-1234"
    })
    |> render_submit()

    assert {:ok, %{api_key: "sk-initial-secret-1234"}} = Credentials.fetch_secrets("primary-key")

    view
    |> element("button[phx-click='edit_credential'][phx-value-name='primary-key']")
    |> render_click()

    updated_html =
      view
      |> form("form[phx-submit='update_credential']", %{
        "name" => "primary-key",
        "provider" => "anthropic",
        "api_key" => ""
      })
      |> render_submit()

    assert updated_html =~ "anthropic"
    assert {:ok, %{api_key: "sk-initial-secret-1234"}} = Credentials.fetch_secrets("primary-key")

    view
    |> element("button[phx-click='edit_credential'][phx-value-name='primary-key']")
    |> render_click()

    view
    |> form("form[phx-submit='update_credential']", %{
      "name" => "primary-key",
      "provider" => "anthropic",
      "api_key" => "sk-rotated-secret-9876"
    })
    |> render_submit()

    assert {:ok, %{api_key: "sk-rotated-secret-9876"}} = Credentials.fetch_secrets("primary-key")

    view
    |> element("button[phx-click='delete_credential'][phx-value-name='primary-key']")
    |> render_click()

    assert Credentials.list_credentials() == []
  end

  test "updates router settings in ModelsLive and manages classifier routes in SettingsLive", %{
    conn: conn
  } do
    {:ok, models_view, _html} = live(conn, "/models")

    models_html =
      models_view
      |> form("form[phx-submit='save_router_settings']", %{
        "routing_strategy" => "least_latency",
        "num_retries" => "3",
        "failure_threshold" => "4",
        "cooldown_time_ms" => "45000",
        "fallbacks" => "gpt-4o-mini: gemini-2.5-flash, claude-sonnet"
      })
      |> render_submit()

    assert models_html =~ "Router settings updated"

    assert %{
             routing_strategy: :least_latency,
             num_retries: 3,
             failure_threshold: 4,
             cooldown_time_ms: 45_000,
             fallbacks: %{"gpt-4o-mini" => ["gemini-2.5-flash", "claude-sonnet"]}
           } = Config.router_settings()

    {:ok, settings_view, _html} = live(conn, "/settings")

    created_html =
      settings_view
      |> form("form[phx-submit='save_route']", %{
        "alias_name" => "coding",
        "default_model" => "gpt-4o-mini",
        "min_confidence" => "0.7",
        "instructions" => "Route coding prompts",
        "label_map" => "simple: gpt-4o-mini\ncomplex: claude-sonnet",
        "criteria" => "simple: Quick Q&A\ncomplex: Refactoring",
        "guardrail_nouls" => "prompt_injection | 0.9 | Detect jailbreak"
      })
      |> render_submit()

    assert created_html =~ "coding"
    assert created_html =~ "complex→claude-sonnet"

    settings_view
    |> element("button[phx-click='edit_route'][phx-value-name='coding']")
    |> render_click()

    updated_html =
      settings_view
      |> form("form[phx-submit='save_route']", %{
        "alias_name" => "coding",
        "default_model" => "claude-sonnet",
        "min_confidence" => "0.8",
        "instructions" => "Updated instructions",
        "label_map" => "complex: claude-sonnet",
        "criteria" => "complex: Hard tasks",
        "guardrail_nouls" => ""
      })
      |> render_submit()

    assert updated_html =~ "Classifier route coding updated"
    assert Config.classifier_settings().routes["coding"].default_model == "claude-sonnet"
    assert Config.classifier_settings().routes["coding"].min_confidence == 0.8

    settings_view
    |> element("button[phx-click='delete_route'][phx-value-name='coding']")
    |> render_click()

    assert Config.classifier_settings().routes == %{}
  end

  test "filters by user, model, and date range and paginates on DashboardLive and UsageLive", %{
    conn: conn
  } do
    {:ok, alice} = Auth.create_user(%{"email" => "alice@example.com"})
    {:ok, bob} = Auth.create_user(%{"email" => "bob@example.com"})
    now = DateTime.utc_now()
    ten_days_ago = DateTime.add(now, -10 * 86_400, :second)

    for idx <- 1..27 do
      SpendLogger.log(%{
        id: Ecto.UUID.generate(),
        request_id: "req-alice-#{idx}",
        api_key_id: nil,
        team_id: nil,
        user_id: alice.id,
        model_name: "openrouter-auto",
        provider: "openrouter",
        prompt_tokens: 10,
        completion_tokens: 10,
        total_tokens: 20,
        spend_usd: 0.001,
        latency_ms: 30,
        status: "ok",
        inserted_at: DateTime.add(now, -idx * 60, :second)
      })
    end

    SpendLogger.log(%{
      id: Ecto.UUID.generate(),
      request_id: "req-bob-recent",
      api_key_id: nil,
      team_id: nil,
      user_id: bob.id,
      model_name: "claude-sonnet",
      provider: "anthropic",
      prompt_tokens: 50,
      completion_tokens: 50,
      total_tokens: 100,
      spend_usd: 0.05,
      latency_ms: 45,
      status: "ok",
      inserted_at: now
    })

    SpendLogger.log(%{
      id: Ecto.UUID.generate(),
      request_id: "req-old",
      api_key_id: nil,
      team_id: nil,
      user_id: bob.id,
      model_name: "legacy-model",
      provider: "openai",
      prompt_tokens: 5,
      completion_tokens: 5,
      total_tokens: 10,
      spend_usd: 0.0005,
      latency_ms: 15,
      status: "ok",
      inserted_at: ten_days_ago
    })

    {:ok, dash_view, dash_html} = live(conn, "/")
    assert dash_html =~ "Showing 1–25 of 28"
    assert dash_html =~ "Page 1 / 2"
    refute dash_html =~ "legacy-model"

    dash_page2 =
      dash_view
      |> element("button[phx-click='page'][phx-value-page='2']")
      |> render_click()

    assert dash_page2 =~ "Showing 26–28 of 28"
    assert dash_page2 =~ "Page 2 / 2"

    dash_all =
      dash_view
      |> form("form.filter-bar", %{"range" => "all", "user" => bob.id, "model" => ""})
      |> render_change(%{"_target" => ["range"]})

    assert dash_all =~ "bob@example.com"
    assert dash_all =~ "legacy-model"
    assert dash_all =~ "Showing 1–2 of 2"
    assert dash_all =~ "$0.050500"
    refute dash_all =~ "openrouter-auto"
    refute has_element?(dash_view, "tbody td", "alice@example.com")

    dash_reset =
      dash_view
      |> element("button[phx-click='reset_filters']")
      |> render_click()

    assert dash_reset =~ "Showing 1–25 of 28"

    {:ok, usage_view, usage_html} = live(conn, "/usage")
    assert usage_html =~ "Showing 1–25 of 28"
    assert usage_html =~ "openrouter-auto"
    assert usage_html =~ "claude-sonnet"
    refute usage_html =~ "legacy-model"

    old_day = Date.to_iso8601(DateTime.to_date(ten_days_ago))

    usage_custom =
      usage_view
      |> form("form.filter-bar", %{"from" => old_day, "to" => old_day})
      |> render_change(%{"_target" => ["from"]})

    assert usage_custom =~ "legacy-model"
    assert usage_custom =~ "Showing 1–1 of 1"
    refute usage_custom =~ "openrouter-auto"

    usage_per_page =
      usage_view
      |> element("button[phx-click='reset_filters']")
      |> render_click()

    assert usage_per_page =~ "Page 1 / 2"

    usage_50 =
      usage_view
      |> form("form.per-page-form", %{"per_page" => "50"})
      |> render_change()

    assert usage_50 =~ "Showing 1–28 of 28"
    assert usage_50 =~ "Page 1 / 1"
  end
end
