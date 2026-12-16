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

    view
    |> form("form[phx-submit='run_playground']", %{"model" => "pg-model", "prompt" => "ping"})
    |> render_submit()

    assert render_async(view) =~ "playground ok"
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

  test "team search and pagination remain available for empty and scoped lists", %{conn: conn} do
    {:ok, org} = Auth.create_organization(%{"name" => "Acme"})
    {:ok, other_org} = Auth.create_organization(%{"name" => "Other"})
    org_path = "/access/organizations/#{org.id}"

    {:ok, empty_view, html} = live(conn, org_path)
    assert html =~ "No teams in this organization yet."
    assert html =~ "Showing 0 results"
    assert html =~ "Page 1 / 1"
    assert has_element?(empty_view, "#access-search-form input[name='search']")
    assert has_element?(empty_view, "form.per-page-form")

    teams =
      for n <- 1..26 do
        {:ok, team} =
          Auth.create_team(%{
            "name" => "Team #{String.pad_leading(to_string(n), 2, "0")}",
            "organization_id" => org.id
          })

        team
      end

    {:ok, _outside} = Auth.create_team(%{"name" => "Outside", "organization_id" => other_org.id})
    {:ok, view, html} = live(conn, org_path)
    assert html =~ "Showing 1–25 of 26"
    assert html =~ "Team 01"
    refute html =~ "Team 26"
    refute html =~ "Outside"

    html = view |> element("button[phx-click='page'][phx-value-page='2']") |> render_click()
    assert html =~ "Showing 26–26 of 26"
    assert html =~ "Team 26"
    refute html =~ "Team 01"

    html = view |> form("#access-search-form", %{"search" => "  TEAM 01  "}) |> render_change()
    assert html =~ "Showing 1–1 of 1"
    assert html =~ "Team 01"
    assert html =~ "Page 1 / 1"

    html = view |> form("#access-search-form", %{"search" => "Outside"}) |> render_change()
    assert html =~ "No teams match your search."
    assert html =~ "Showing 0 results"
    assert has_element?(view, "form.per-page-form")

    view |> form("#access-search-form", %{"search" => ""}) |> render_change()
    html = view |> form("form.per-page-form", %{"per_page" => "50"}) |> render_change()
    assert html =~ "Showing 1–26 of 26"
    assert html =~ "Page 1 / 1"

    view |> form("form.per-page-form", %{"per_page" => "25"}) |> render_change()
    view |> element("button[phx-click='page'][phx-value-page='2']") |> render_click()
    last_team = List.last(teams)

    html =
      view
      |> element("button[phx-click='delete'][phx-value-id='#{last_team.id}']")
      |> render_click()

    assert html =~ "Showing 1–25 of 25"
    assert html =~ "Page 1 / 1"

    first_team = hd(teams)
    view |> form("#access-search-form", %{"search" => "Team 01"}) |> render_change()
    view |> element("a[href='#{org_path}/teams/#{first_team.id}']") |> render_click()
    assert_patch(view, "#{org_path}/teams/#{first_team.id}")
    assert has_element?(view, "#access-search[value='']")
    assert render(view) =~ "No users in this team yet."
    assert render(view) =~ "Showing 0 results"
  end

  test "user search and pagination respect team and top-level scopes and link to usage", %{
    conn: conn
  } do
    {:ok, org} = Auth.create_organization(%{"name" => "Acme"})
    {:ok, team} = Auth.create_team(%{"name" => "Core", "organization_id" => org.id})
    {:ok, other_team} = Auth.create_team(%{"name" => "Other", "organization_id" => org.id})

    {:ok, outside} =
      Auth.create_user(%{"email" => "outside@example.test", "team_id" => other_team.id})

    {:ok, top_level} = Auth.create_user(%{"email" => "global@example.test"})

    users =
      for n <- 1..26 do
        {:ok, user} =
          Auth.create_user(%{
            "email" => "user#{String.pad_leading(to_string(n), 2, "0")}@example.test",
            "team_id" => team.id
          })

        user
      end

    {:ok, view, html} = live(conn, "/access/organizations/#{org.id}/teams/#{team.id}")
    assert html =~ "Showing 1–25 of 26"
    refute html =~ outside.email
    refute html =~ top_level.email
    first_user = hd(users)
    assert has_element?(view, "a[href='/access/users/#{first_user.id}/usage']", first_user.email)
    refute has_element?(view, "a[href='/access/users/#{first_user.id}/usage'][data-phx-link]")

    view |> element("button[phx-click='page'][phx-value-page='2']") |> render_click()
    last_user = List.last(users)
    assert has_element?(view, "a[href='/access/users/#{last_user.id}/usage']", last_user.email)
    refute has_element?(view, "a[href='/access/users/#{first_user.id}/usage']")

    html = view |> form("#access-search-form", %{"search" => "USER01@EXAMPLE"}) |> render_change()
    assert html =~ "Showing 1–1 of 1"
    assert html =~ "Page 1 / 1"
    assert has_element?(view, "a[href='/access/users/#{first_user.id}/usage']")

    html = view |> form("#access-search-form", %{"search" => outside.email}) |> render_change()
    assert html =~ "No users match your search."
    assert html =~ "Showing 0 results"
    assert has_element?(view, "form.per-page-form")

    view |> form("#access-search-form", %{"search" => ""}) |> render_change()
    view |> element("button[phx-click='page'][phx-value-page='2']") |> render_click()

    html =
      view
      |> element("button[phx-click='delete'][phx-value-id='#{last_user.id}']")
      |> render_click()

    assert html =~ "Showing 1–25 of 25"
    assert html =~ "Page 1 / 1"

    {:ok, top_view, html} = live(conn, "/access/users")
    assert html =~ "Showing 1–1 of 1"
    refute html =~ first_user.email

    assert has_element?(
             top_view,
             "a[href='/access/users/#{top_level.id}/usage']",
             top_level.email
           )

    html =
      top_view |> form("#access-search-form", %{"search" => first_user.email}) |> render_change()

    assert html =~ "No users match your search."
    assert html =~ "Showing 0 results"
  end

  test "organization admins sign in and manage only users within their organization", %{
    conn: conn
  } do
    Auth.put_master_key("sk-admin-secret")
    {:ok, org} = Auth.create_organization(%{"name" => "Acme"})
    {:ok, other_org} = Auth.create_organization(%{"name" => "Other"})
    {:ok, admin_team} = Auth.create_team(%{"organization_id" => org.id, "name" => "Admin Team"})
    {:ok, team} = Auth.create_team(%{"organization_id" => org.id, "name" => "Engineering"})

    {:ok, other_team} =
      Auth.create_team(%{"organization_id" => other_org.id, "name" => "Other Team"})

    {:ok, admin} =
      Auth.create_user(%{
        "email" => "admin@acme.test",
        "team_id" => admin_team.id,
        "role" => "org_admin"
      })

    {:ok, other_user} =
      Auth.create_user(%{"email" => "outside@example.test", "team_id" => other_team.id})

    {:ok, %{key: key}} = Auth.generate_key(%{"user_id" => admin.id})
    login = post(conn, "/login", %{"master_key" => key})
    assert redirected_to(login) == "/access"
    conn = recycle(login)
    org_path = "/access/organizations/#{org.id}"
    team_path = "#{org_path}/teams/#{team.id}"

    assert {:error, {:live_redirect, %{to: ^org_path}}} = live(conn, "/access")

    assert {:error, {:live_redirect, %{to: ^org_path}}} =
             live(conn, "/access/users?organization_id=#{org.id}")

    assert {:error, {:live_redirect, %{to: ^org_path}}} =
             live(conn, "/access/organizations/#{other_org.id}/teams/#{other_team.id}")

    assert {:error, {:redirect, %{to: "/access"}}} = live(conn, "/keys")

    {:ok, view, _html} = live(conn, org_path)
    assert has_element?(view, "#access-search-form")
    assert has_element?(view, "form.per-page-form")
    html = view |> form("#access-search-form", %{"search" => other_team.name}) |> render_change()
    assert html =~ "No teams match your search."
    assert html =~ "Showing 0 results"
    view |> form("#access-search-form", %{"search" => ""}) |> render_change()
    refute has_element?(view, "#team-form-new, button[phx-click='edit']")
    assert render_click(view, "delete", %{"id" => team.id}) =~ "can only manage users"
    assert Auth.get_team(team.id) == team

    view |> element("a[href='#{team_path}']") |> render_click()
    assert_patch(view, team_path)
    refute has_element?(view, "#user-role option[value='global_admin']")
    assert render_click(view, "delete", %{"id" => other_user.id}) =~ "Record not found"
    assert Auth.get_user(other_user.id) == other_user

    view |> form("#user-form-new", %{"email" => "engineer@acme.test"}) |> render_submit()
    user = Enum.find(Auth.list_users(), &(&1.email == "engineer@acme.test"))
    assert user.team_id == team.id
    assert has_element?(view, "a[href='/access/users/#{user.id}/usage']", user.email)
    refute has_element?(view, "a[href='/access/users/#{user.id}/usage'][data-phx-link]")
    html = view |> form("#access-search-form", %{"search" => other_user.email}) |> render_change()
    assert html =~ "No users match your search."
    assert html =~ "Showing 0 results"
    view |> form("#access-search-form", %{"search" => ""}) |> render_change()

    view |> element("button[phx-click='edit'][phx-value-id='#{user.id}']") |> render_click()
    view |> form("#user-form-#{user.id}", %{"email" => "lead@acme.test"}) |> render_submit()
    assert Auth.get_user(user.id).email == "lead@acme.test"

    view |> element("button[phx-click='delete'][phx-value-id='#{user.id}']") |> render_click()
    assert is_nil(Auth.get_user(user.id))

    assert :ok = Auth.delete_key(key)

    assert {:error, {:redirect, %{to: "/login"}}} =
             render_submit(view, "create", %{"email" => "blocked@acme.test"})

    refute Enum.any?(Auth.list_users(), &(&1.email == "blocked@acme.test"))
  end

  test "manages organizations, teams, and users on separate Access pages", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/access")
    refute has_element?(view, "#team-form-new, #user-form-new")

    view
    |> form("#org-form-new", %{
      "name" => "Acme",
      "max_budget_usd" => "100",
      "max_sub_key_ttl_seconds" => "86400"
    })
    |> render_submit()

    [org] = Auth.list_organizations()
    assert org.max_sub_key_ttl_seconds == 86_400

    view |> element("button[phx-click='edit'][phx-value-id='#{org.id}']") |> render_click()

    view
    |> form("#org-form-#{org.id}", %{"name" => "Acme Global", "max_budget_usd" => "250.5"})
    |> render_submit()

    assert Auth.get_organization(org.id).max_budget_usd == 250.5

    org_path = "/access/organizations/#{org.id}"
    view |> element("a[href='#{org_path}']", "Manage teams") |> render_click()
    assert_patch(view, org_path)
    assert has_element?(view, "h1", "Acme Global")
    refute has_element?(view, "#org-form-new, #user-form-new, [name='organization_id']")

    view
    |> form("#team-form-new", %{"name" => "Core", "rpm_limit" => "60", "tpm_limit" => "50000"})
    |> render_submit()

    [team] = Auth.list_teams()
    assert team.organization_id == org.id

    view |> element("button[phx-click='edit'][phx-value-id='#{team.id}']") |> render_click()

    view
    |> form("#team-form-#{team.id}", %{
      "name" => "Platform Eng",
      "rpm_limit" => "120",
      "max_sub_key_ttl_seconds" => "3600"
    })
    |> render_submit()

    assert %{rpm_limit: 120, max_sub_key_ttl_seconds: 3600} = Auth.get_team(team.id)

    team_path = "#{org_path}/teams/#{team.id}"
    view |> element("a[href='#{team_path}']", "Manage users") |> render_click()
    assert_patch(view, team_path)
    assert has_element?(view, "h1", "Platform Eng")
    refute has_element?(view, "#org-form-new, #team-form-new, [name='team_id']")
    refute has_element?(view, "#user-role option[value='admin']")
    refute has_element?(view, "#user-role option[value='global_admin']")

    assert render_submit(view, "create", %{
             "email" => "blocked@acme.test",
             "role" => "global_admin"
           }) =~
             "Global admins cannot belong to an organization"

    view
    |> form("#user-form-new", %{"email" => "eng@acme.test", "role" => "org_admin"})
    |> render_submit()

    [user] = Auth.list_users()
    assert user.role == "org_admin"
    assert user.team_id == team.id
    assert has_element?(view, "tbody td:nth-child(2)", ~r/^Organization Admin$/)

    view |> element("button[phx-click='edit'][phx-value-id='#{user.id}']") |> render_click()
    assert has_element?(view, "#user-role option[value='org_admin'][selected]")

    view
    |> form("#user-form-#{user.id}", %{
      "email" => "lead@acme.test",
      "role" => "member",
      "max_budget_usd" => "75"
    })
    |> render_submit()

    assert %{email: "lead@acme.test", role: "member", max_budget_usd: 75.0} =
             Auth.get_user(user.id)

    assert has_element?(view, "tbody td:nth-child(2)", ~r/^Member$/)

    view |> element("button[phx-click='delete'][phx-value-id='#{user.id}']") |> render_click()
    assert render(view) =~ "No users in this team yet."
    assert Auth.list_users() == []

    view |> element("nav a[href='#{org_path}']") |> render_click()
    assert_patch(view, org_path)
    view |> element("button[phx-click='delete'][phx-value-id='#{team.id}']") |> render_click()
    assert Auth.list_teams() == []

    view |> element("nav[aria-label='Access breadcrumb'] a[href='/access']") |> render_click()
    assert_patch(view, "/access")
    view |> element("button[phx-click='delete'][phx-value-id='#{org.id}']") |> render_click()
    assert Auth.list_organizations() == []
  end

  test "manages global admins separately and rejects moving them into an organization", %{
    conn: conn
  } do
    {:ok, org} = Auth.create_organization(%{"name" => "Acme"})
    {:ok, team} = Auth.create_team(%{"name" => "Core", "organization_id" => org.id})
    {:ok, member} = Auth.create_user(%{"email" => "member@acme.test", "team_id" => team.id})

    {:ok, view, _html} = live(conn, "/access")
    view |> element("a", "Manage top-level users") |> render_click()
    assert_patch(view, "/access/users")
    refute render(view) =~ member.email

    html =
      view
      |> form("#user-form-new", %{"email" => "admin@example.test", "role" => "global_admin"})
      |> render_submit()

    assert html =~ "admin@example.test"
    assert has_element?(view, "tbody td:nth-child(2)", ~r/^Global Admin$/)
    admin = Enum.find(Auth.list_users(), &(&1.role == "global_admin"))
    assert is_nil(admin.team_id)

    assert {:error, :global_admin_requires_no_org} =
             Auth.update_user(admin.id, %{"team_id" => team.id})

    assert {:error, :global_admin_requires_no_org} =
             Auth.update_user(member.id, %{"role" => "global_admin"})

    {:ok, independent_team} = Auth.create_team(%{"name" => "Independent"})
    assert {:ok, _} = Auth.update_user(admin.id, %{"team_id" => independent_team.id})

    assert {:error, :global_admin_requires_no_org} =
             Auth.update_team(independent_team.id, %{"organization_id" => org.id})
  end

  test "scopes Access lists and changes to the parent in the route", %{conn: conn} do
    {:ok, org} = Auth.create_organization(%{"name" => "Acme"})
    {:ok, other_org} = Auth.create_organization(%{"name" => "Other Org"})

    {:ok, other_team} =
      Auth.create_team(%{"name" => "Other Team", "organization_id" => other_org.id})

    {:ok, other_user} =
      Auth.create_user(%{"email" => "other@example.test", "team_id" => other_team.id})

    org_path = "/access/organizations/#{org.id}"

    {:ok, view, html} = live(conn, org_path)
    refute html =~ other_team.name
    assert render_click(view, "edit", %{"id" => other_team.id}) =~ "Record not found on this page"

    assert render_click(view, "delete", %{"id" => other_team.id}) =~
             "Record not found on this page"

    assert Auth.get_team(other_team.id) == other_team

    assert render_submit(view, "create", %{"name" => "Core", "organization_id" => other_org.id}) =~
             "Team Core created"

    team = Enum.find(Auth.list_teams(), &(&1.name == "Core"))
    assert team.organization_id == org.id

    {:ok, view, html} = live(conn, "#{org_path}/teams/#{team.id}")
    refute html =~ other_user.email
    assert render_click(view, "edit", %{"id" => other_user.id}) =~ "Record not found on this page"

    assert render_click(view, "delete", %{"id" => other_user.id}) =~
             "Record not found on this page"

    assert Auth.get_user(other_user.id) == other_user

    assert render_submit(view, "create", %{
             "email" => "core@example.test",
             "team_id" => other_team.id
           }) =~
             "User core@example.test created"

    user = Enum.find(Auth.list_users(), &(&1.email == "core@example.test"))
    assert user.team_id == team.id

    view |> element("button[phx-click='edit'][phx-value-id='#{user.id}']") |> render_click()

    assert render_submit(view, "update", %{"record_id" => other_user.id, "role" => "org_admin"}) =~
             "Record not found on this page"

    assert Auth.get_user(user.id) == user

    render_submit(view, "update", %{
      "record_id" => user.id,
      "team_id" => other_team.id,
      "role" => "org_admin"
    })

    assert %{team_id: team_id, role: "org_admin"} = Auth.get_user(user.id)
    assert team_id == team.id
    assert Auth.get_user(other_user.id) == other_user
  end

  test "invalid Access routes return to their nearest valid parent", %{conn: conn} do
    {:ok, org} = Auth.create_organization(%{"name" => "Acme"})
    {:ok, other_org} = Auth.create_organization(%{"name" => "Other Org"})
    {:ok, team} = Auth.create_team(%{"name" => "Core", "organization_id" => other_org.id})
    org_path = "/access/organizations/#{org.id}"

    assert {:error,
            {:live_redirect, %{to: "/access", flash: %{"error" => "Organization not found"}}}} =
             live(conn, "/access/organizations/#{Ecto.UUID.generate()}")

    for team_id <- [team.id, Ecto.UUID.generate()] do
      assert {:error,
              {:live_redirect,
               %{to: ^org_path, flash: %{"error" => "Team not found in this organization"}}}} =
               live(conn, "#{org_path}/teams/#{team_id}")
    end

    Auth.put_master_key("sk-admin-secret")

    assert {:error, {:redirect, %{to: "/login"}}} = live(conn, org_path)
    assert {:error, {:redirect, %{to: "/login"}}} = live(conn, "#{org_path}/teams/#{team.id}")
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
    assert has_element?(view, "tbody td", ~r/OrgA \/ TeamA \/ u@orga\.test/)
    assert has_element?(view, "tbody a[href='/access/users/#{user.id}/usage']", user.email)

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
    assert {:ok, _} =
             Credentials.put_credential("openai-default", "openai", %{api_key: "sk-test"})

    assert {:ok, _} =
             Credentials.put_credential("anthropic-default", "anthropic", %{api_key: "sk-test"})

    {:ok, view, _html} = live(conn, "/models")
    assert has_element?(view, "#dep-form-new #deployment-credential option[value=''][selected]")

    assert has_element?(
             view,
             "#deployment-credential option[value='anthropic-default']",
             "anthropic-default (anthropic)"
           )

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

  test "keeps a missing credential selected when editing a deployment", %{conn: conn} do
    Config.put_models([
      %{
        id: "legacy-dep",
        model_name: "legacy-chat",
        provider: :openai,
        model: "gpt-4o-mini",
        credential_name: "removed-key"
      }
    ])

    {:ok, view, _html} = live(conn, "/models")

    view
    |> element("button[phx-click='edit_deployment'][phx-value-id='legacy-dep']")
    |> render_click()

    assert has_element?(
             view,
             "#dep-form-legacy-dep #deployment-credential option[value='removed-key'][selected]",
             "removed-key (not found)"
           )
  end

  test "creates and selects a credential without discarding the deployment draft", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/models")

    view
    |> form("#dep-form-new", %{
      "model_name" => "draft-chat",
      "provider" => "anthropic",
      "model" => "claude-sonnet-4-20250514",
      "weight" => "7"
    })
    |> render_change()

    view |> element("button[phx-click='add_credential']") |> render_click()

    view
    |> form("#model-credential-form[phx-submit='save_credential']", %{
      "name" => "draft-key",
      "provider" => "anthropic",
      "api_key" => "sk-draft"
    })
    |> render_submit()

    refute has_element?(view, "#model-credential-form")
    assert {:ok, %{api_key: "sk-draft"}} = Credentials.fetch_secrets("draft-key")
    assert Config.list_all_deployments() == []

    assert has_element?(
             view,
             "#deployment-credential option[value='draft-key'][selected]",
             "draft-key (anthropic)"
           )

    view |> form("#dep-form-new") |> render_submit()

    assert [
             %{
               model_name: "draft-chat",
               provider: :anthropic,
               model: "claude-sonnet-4-20250514",
               weight: 7,
               credential_name: "draft-key"
             }
           ] = Config.list_all_deployments()
  end

  test "rejects duplicate and invalid inline credentials and lets the user cancel", %{conn: conn} do
    assert {:ok, _} =
             Credentials.put_credential("existing-key", "openai", %{api_key: "sk-original"})

    {:ok, view, _html} = live(conn, "/models")

    view |> element("button[phx-click='add_credential']") |> render_click()

    duplicate_html =
      view
      |> form("#model-credential-form", %{
        "name" => "existing-key",
        "provider" => "anthropic",
        "api_key" => "sk-replacement"
      })
      |> render_submit()

    assert duplicate_html =~ "already exists"
    assert {:ok, %{api_key: "sk-original"}} = Credentials.fetch_secrets("existing-key")

    invalid_html =
      view
      |> form("#model-credential-form", %{
        "name" => "invalid-key",
        "provider" => "vertex",
        "credentials_file" => "/outside-secrets/#{Ecto.UUID.generate()}.json"
      })
      |> render_submit()

    assert invalid_html =~ "configured secrets directory"
    assert [%{name: "existing-key", provider: "openai"}] = Credentials.list_credentials()
    refute has_element?(view, "#deployment-credential option[value='invalid-key']")

    view |> element("button[phx-click='cancel_add_credential']") |> render_click()

    refute has_element?(view, "#model-credential-form")
    assert has_element?(view, "#deployment-credential option[value=''][selected]")
    assert Config.list_all_deployments() == []
  end

  test "configures Vertex project_id/location and Bedrock region in ModelsLive", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/models")

    refute has_element?(view, "#deployment-region")
    refute has_element?(view, "#deployment-project-id")
    refute has_element?(view, "#deployment-location")

    view
    |> form("#dep-form-new")
    |> render_change(%{"provider" => "vertex"})

    assert has_element?(view, "#deployment-project-id")
    assert has_element?(view, "#deployment-location")
    refute has_element?(view, "#deployment-region")

    view
    |> form("#dep-form-new", %{
      "model_name" => "gemini-wif",
      "provider" => "vertex",
      "model" => "gemini-2.5-flash",
      "project_id" => "prod-gcp-proj",
      "location" => "europe-west4"
    })
    |> render_submit()

    [vertex_dep] = Config.list_all_deployments()
    assert vertex_dep.provider == :vertex
    assert vertex_dep.project_id == "prod-gcp-proj"
    assert vertex_dep.location == "europe-west4"

    view
    |> form("#dep-form-new")
    |> render_change(%{"provider" => "bedrock"})

    assert has_element?(view, "#deployment-region")
    refute has_element?(view, "#deployment-project-id")

    view
    |> form("#dep-form-new", %{
      "model_name" => "bedrock-iam",
      "provider" => "bedrock",
      "model" => "anthropic.claude-3-5-sonnet-20241022-v2:0",
      "region" => "us-west-2"
    })
    |> render_submit()

    bedrock_dep = Enum.find(Config.list_all_deployments(), &(&1.model_name == "bedrock-iam"))
    assert bedrock_dep.provider == :bedrock
    assert bedrock_dep.region == "us-west-2"

    view
    |> element("button[phx-click='edit_deployment'][phx-value-id='#{vertex_dep.id}']")
    |> render_click()

    assert has_element?(view, "#deployment-project-id[value='prod-gcp-proj']")
    assert has_element?(view, "#deployment-location[value='europe-west4']")
    refute has_element?(view, "#deployment-ambient-identity")
    assert has_element?(view, "#deployment-credential")
    assert has_element?(view, "#deployment-api-base")
  end

  test "toggles ambient cloud identity fields only when WAARN_AWS_IAM_AUTH / WAARN_GCP_WIF_AUTH are enabled",
       %{conn: conn} do
    orig_aws = Application.get_env(:waarn, :aws_iam_auth, false)
    orig_gcp = Application.get_env(:waarn, :gcp_wif_auth, false)

    on_exit(fn ->
      Application.put_env(:waarn, :aws_iam_auth, orig_aws)
      Application.put_env(:waarn, :gcp_wif_auth, orig_gcp)
    end)

    Application.put_env(:waarn, :aws_iam_auth, true)
    Application.put_env(:waarn, :gcp_wif_auth, true)

    assert {:ok, _} =
             Credentials.put_credential("bedrock-static", "bedrock", %{
               aws_access_key_id: "AKIASTATIC",
               aws_secret_access_key: "secret"
             })

    {:ok, view, _html} = live(conn, "/models")

    refute has_element?(view, "#deployment-ambient-identity")
    assert has_element?(view, "#deployment-credential")
    assert has_element?(view, "#deployment-api-base")

    view
    |> form("#dep-form-new")
    |> render_change(%{"provider" => "bedrock"})

    assert has_element?(view, "#deployment-ambient-identity")
    assert has_element?(view, "#deployment-credential")
    assert has_element?(view, "#deployment-api-base")

    view
    |> form("#dep-form-new")
    |> render_change(%{"provider" => "bedrock", "use_ambient_identity" => "true"})

    refute has_element?(view, "#deployment-credential")
    refute has_element?(view, "#deployment-api-base")
    assert has_element?(view, "#deployment-region")

    view
    |> form("#dep-form-new", %{
      "model_name" => "bedrock-imds",
      "provider" => "bedrock",
      "model" => "anthropic.claude-3-5-sonnet-20241022-v2:0",
      "region" => "us-east-1",
      "use_ambient_identity" => true
    })
    |> render_submit()

    [dep] = Config.list_all_deployments()
    assert dep.credential_name == nil
    assert dep.api_base == nil

    view
    |> element("button[phx-click='edit_deployment'][phx-value-id='#{dep.id}']")
    |> render_click()

    assert has_element?(view, "#deployment-ambient-identity[checked]")
    refute has_element?(view, "#deployment-credential")
    refute has_element?(view, "#deployment-api-base")

    view
    |> element("button[phx-click='cancel_edit_deployment']")
    |> render_click()

    view
    |> form("#dep-form-new")
    |> render_change(%{"provider" => "vertex", "use_ambient_identity" => "true"})

    assert has_element?(view, "#deployment-project-id")
    assert has_element?(view, "#deployment-location")
    refute has_element?(view, "#deployment-credential")
    refute has_element?(view, "#deployment-api-base")

    view
    |> form("#dep-form-new")
    |> render_change(%{"provider" => "openai"})

    refute has_element?(view, "#deployment-ambient-identity")
    assert has_element?(view, "#deployment-credential")
    assert has_element?(view, "#deployment-api-base")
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

  test "supports AWS STS and GCP WIF federated credentials in SettingsLive", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/settings")

    refute has_element?(view, "#cred-use-federated")

    view
    |> form("#cred-form-new", %{"provider" => "bedrock"})
    |> render_change()

    assert has_element?(view, "#cred-use-federated")
    assert has_element?(view, "#cred-form-new input[name='aws_access_key_id']")

    view
    |> form("#cred-form-new", %{"provider" => "bedrock", "use_federated_auth" => "true"})
    |> render_change()

    refute has_element?(view, "#cred-form-new input[name='aws_access_key_id']")
    refute has_element?(view, "#cred-form-new input[name='aws_secret_access_key']")

    html =
      view
      |> form("#cred-form-new", %{
        "name" => "bedrock-sts",
        "provider" => "bedrock",
        "use_federated_auth" => "true"
      })
      |> render_submit()

    assert html =~ "AWS STS / IAM Role"
    assert {:ok, %{auth_mode: "sts"}} = Credentials.fetch_secrets("bedrock-sts")

    view
    |> form("#cred-form-new", %{"provider" => "vertex"})
    |> render_change()

    assert has_element?(view, "#cred-use-federated")
    assert has_element?(view, "#cred-form-new input[name='credentials_file']")

    view
    |> form("#cred-form-new", %{"provider" => "vertex", "use_federated_auth" => "true"})
    |> render_change()

    refute has_element?(view, "#cred-form-new input[name='credentials_file']")
    refute has_element?(view, "#cred-form-new input[name='access_token']")

    html =
      view
      |> form("#cred-form-new", %{
        "name" => "vertex-wif",
        "provider" => "vertex",
        "use_federated_auth" => "true"
      })
      |> render_submit()

    assert html =~ "GCP WIF / ADC"
    assert {:ok, %{auth_mode: "wif"}} = Credentials.fetch_secrets("vertex-wif")

    view
    |> element("button[phx-click='edit_credential'][phx-value-name='bedrock-sts']")
    |> render_click()

    assert has_element?(view, "#cred-use-federated[checked]")
    refute has_element?(view, "#cred-form-bedrock-sts input[name='aws_access_key_id']")

    view
    |> form("#cred-form-bedrock-sts", %{"provider" => "bedrock", "use_federated_auth" => "false"})
    |> render_change()

    assert has_element?(view, "#cred-form-bedrock-sts input[name='aws_access_key_id']")

    view
    |> form("#cred-form-bedrock-sts", %{
      "name" => "bedrock-sts",
      "provider" => "bedrock",
      "use_federated_auth" => "false",
      "aws_access_key_id" => "AKIAIOSFODNN7EXAMPLE",
      "aws_secret_access_key" => "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY"
    })
    |> render_submit()

    assert {:ok,
            %{
              aws_access_key_id: "AKIAIOSFODNN7EXAMPLE",
              aws_secret_access_key: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY"
            }} = Credentials.fetch_secrets("bedrock-sts")

    view
    |> element("button[phx-click='edit_credential'][phx-value-name='bedrock-sts']")
    |> render_click()

    refute has_element?(view, "#cred-use-federated[checked]")

    view
    |> form("#cred-form-bedrock-sts", %{"provider" => "bedrock", "use_federated_auth" => "true"})
    |> render_change()

    view
    |> form("#cred-form-bedrock-sts", %{
      "name" => "bedrock-sts",
      "provider" => "bedrock",
      "use_federated_auth" => "true"
    })
    |> render_submit()

    assert {:ok, %{auth_mode: "sts"}} = Credentials.fetch_secrets("bedrock-sts")
  end

  test "selects and saves the classifier router provider in SettingsLive", %{conn: conn} do
    :ok =
      Config.put_classifier_settings(%{
        provider: :jev,
        model: "custom-jev",
        credential_name: "jev-secret",
        api_base: "https://api.typesafe.ai",
        api_key: "old-jev-key"
      })

    {:ok, view, html} = live(conn, "/settings")

    assert html =~ "Classifier Router"

    assert has_element?(
             view,
             "form[phx-submit='save_classifier'] option[value='jev'][selected]",
             "Jev"
           )

    assert has_element?(
             view,
             "form[phx-submit='save_classifier'] option[value='gemini']",
             "Gemini Decision 2"
           )

    assert has_element?(
             view,
             "form[phx-submit='save_classifier'] option[value='openrouter']",
             "OpenRouter Decisions"
           )

    view
    |> form("form[phx-submit='save_classifier']", %{
      "enabled" => "true",
      "provider" => "jev",
      "model" => "custom-jev",
      "credential_name" => "jev-secret",
      "timeout_ms" => "1200"
    })
    |> render_change()

    view
    |> form("form[phx-submit='save_classifier']", %{
      "enabled" => "true",
      "provider" => "gemini",
      "model" => "custom-jev",
      "credential_name" => "jev-secret",
      "timeout_ms" => "1200"
    })
    |> render_change()

    assert has_element?(
             view,
             "form[phx-submit='save_classifier'] input[name='model'][value='gemini-decision-2'][placeholder='gemini-decision-2']"
           )

    assert has_element?(
             view,
             "form[phx-submit='save_classifier'] input[name='credential_name'][value=''][placeholder='gemini-default']"
           )

    assert has_element?(
             view,
             "form[phx-submit='save_classifier'] input[name='timeout_ms'][value='1200']"
           )

    assert has_element?(view, "form[phx-submit='save_classifier'] option[value='true'][selected]")

    updated_html =
      view
      |> form("form[phx-submit='save_classifier']", %{
        "enabled" => "true",
        "provider" => "gemini",
        "model" => "   ",
        "credential_name" => "gemini-default",
        "timeout_ms" => "1200"
      })
      |> render_submit()

    assert updated_html =~ "Classifier settings updated"

    assert %{
             enabled: true,
             provider: :gemini,
             model: "gemini-decision-2",
             credential_name: "gemini-default",
             api_base: "https://generativelanguage.googleapis.com",
             api_key: nil,
             timeout_ms: 1200
           } = Config.classifier_settings()

    assert has_element?(
             view,
             "form[phx-submit='save_classifier'] option[value='gemini'][selected]"
           )

    assert has_element?(
             view,
             "form[phx-submit='save_classifier'] input[name='model'][value='gemini-decision-2']"
           )

    view
    |> form("form[phx-submit='save_classifier']", %{
      "enabled" => "false",
      "provider" => "jev",
      "model" => "gemini-decision-2",
      "credential_name" => "gemini-default",
      "timeout_ms" => "750"
    })
    |> render_change()

    assert has_element?(
             view,
             "form[phx-submit='save_classifier'] input[name='model'][value='jev-latest']"
           )

    assert has_element?(
             view,
             "form[phx-submit='save_classifier'] input[name='credential_name'][value=''][placeholder='jev-default']"
           )

    view
    |> form("form[phx-submit='save_classifier']", %{
      "enabled" => "false",
      "provider" => "jev",
      "model" => "jev-latest",
      "credential_name" => "jev-default",
      "timeout_ms" => "750"
    })
    |> render_submit()

    assert %{
             enabled: false,
             provider: :jev,
             model: "jev-latest",
             credential_name: "jev-default",
             timeout_ms: 750
           } = Config.classifier_settings()

    assert has_element?(view, "form[phx-submit='save_classifier'] option[value='jev'][selected]")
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
