defmodule WaarnWeb.SpendLiveScopeTest do
  use ExUnit.Case, async: false

  @endpoint WaarnWeb.OpsEndpoint

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Waarn.{Auth, RateLimit, SpendLogger}

  setup do
    RateLimit.reset()
    Auth.reset()
    SpendLogger.reset()
    Auth.put_master_key("spend-live-master")

    on_exit(fn ->
      RateLimit.reset()
      Auth.put_master_key(nil)
      Auth.reset()
      SpendLogger.reset()
    end)

    {:ok, org} = Auth.create_organization(%{"name" => "First"})
    {:ok, other} = Auth.create_organization(%{"name" => "Second"})
    {:ok, admin_team} = Auth.create_team(%{"organization_id" => org.id})
    {:ok, team} = Auth.create_team(%{"organization_id" => org.id})
    {:ok, other_team} = Auth.create_team(%{"organization_id" => other.id})
    admin = user("admin@local.test", admin_team.id, "org_admin")
    local = user("member@local.test", team.id)
    foreign = user("member@foreign.test", other_team.id)
    global = user("admin@global.test", nil, "global_admin")

    %{
      org: org,
      other: other,
      team: team,
      admin: admin,
      local: local,
      foreign: foreign,
      global: global
    }
  end

  test "organization dashboards and usage constrain totals, rows, filters and live updates",
       ctx do
    log("local-member-model", %{user_id: ctx.local.id})
    log("local-team-model", %{team_id: ctx.team.id})
    log("foreign-model", %{user_id: ctx.foreign.id})
    log("master-model")

    conn = log_in(ctx.admin)
    {:ok, dash, html} = live(conn, "/?organization_id=#{ctx.other.id}")
    assert html =~ "Showing 1–2 of 2"
    assert html =~ "$0.020000"
    assert html =~ "local-member-model"
    assert html =~ "local-team-model"
    assert has_element?(dash, "select[name='user'] option", ctx.local.email)
    refute html =~ ctx.foreign.email
    refute html =~ "foreign-model"
    refute html =~ "master-model"
    refute html =~ "BEAM Cluster"
    refute html =~ "Deployments"
    refute html =~ "waarn system"

    {:ok, usage, html} = live(conn, "/usage")
    assert has_element?(usage, "table:first-of-type tbody td", "local-member-model")
    assert html =~ "Showing 1–2 of 2"
    refute html =~ "foreign-model"
    refute html =~ "master-model"

    for {view, path} <- [{dash, "/"}, {usage, "/usage"}] do
      html = render_patch(view, "#{path}?range=all&user=#{ctx.foreign.id}")
      refute html =~ "foreign-model"
      refute html =~ "local-member-model"
      refute html =~ "Showing "

      html = render_patch(view, "#{path}?range=all&user=unassigned")
      assert html =~ "Showing 1–1 of 1"
      assert html =~ "local-team-model"
      refute html =~ "master-model"

      render_patch(view, path)
    end

    log("another-foreign-model", %{user_id: ctx.foreign.id})
    log("another-local-model", %{user_id: ctx.local.id})

    for view <- [dash, usage] do
      html = render(view)
      assert html =~ "Showing 1–3 of 3"
      assert html =~ "another-local-model"
      refute html =~ "another-foreign-model"
    end
  end

  test "error details expand and remain scoped during live updates", ctx do
    id = Ecto.UUID.generate()

    log("local-error", %{
      id: id,
      user_id: ctx.local.id,
      status: "error",
      error_detail: "Provider rejected <request>"
    })

    log("old-error", %{user_id: ctx.local.id, status: "error"})

    log("foreign-error", %{
      user_id: ctx.foreign.id,
      status: "error",
      error_detail: "foreign secret"
    })

    log("successful", %{user_id: ctx.local.id})

    {:ok, dash, html} = live(log_in(ctx.admin), "/")
    assert has_element?(dash, "#error-detail-#{id}[hidden]", "Provider rejected <request>")
    assert has_element?(dash, "button[phx-value-id='#{id}'][aria-expanded='false']")
    assert html =~ "Provider rejected &lt;request&gt;"
    refute html =~ "foreign secret"
    assert has_element?(dash, ".error-detail-row", "No error details available for this request.")
    assert length(Regex.scan(~r/class="error-toggle"/, html)) == 2

    dash |> element("button[phx-value-id='#{id}']") |> render_click()
    assert has_element?(dash, "#error-detail-#{id}:not([hidden])", "Provider rejected <request>")
    assert has_element?(dash, "button[phx-value-id='#{id}'][aria-expanded='true']")

    log("live-update", %{user_id: ctx.local.id})
    assert has_element?(dash, "#error-detail-#{id}:not([hidden])")

    dash |> element("button[phx-value-id='#{id}']") |> render_click()
    assert has_element?(dash, "#error-detail-#{id}[hidden]")

    {:ok, reopened, _html} = live(log_in(ctx.admin), "/")
    reopened |> element("button[phx-value-id='#{id}']") |> render_click()

    assert has_element?(
             reopened,
             "#error-detail-#{id}:not([hidden])",
             "Provider rejected <request>"
           )
  end

  test "usage audit logs expand error details", ctx do
    id = Ecto.UUID.generate()

    log("usage-error", %{
      id: id,
      user_id: ctx.local.id,
      status: "error",
      error_detail: "Quota exceeded"
    })

    log("foreign-error", %{
      user_id: ctx.foreign.id,
      status: "error",
      error_detail: "foreign secret"
    })

    {:ok, usage, html} = live(log_in(ctx.admin), "/usage")
    refute html =~ "foreign secret"
    assert has_element?(usage, "#error-detail-#{id}[hidden]", "Quota exceeded")

    usage |> element("button[phx-value-id='#{id}']") |> render_click()
    assert has_element?(usage, "#error-detail-#{id}:not([hidden])", "Quota exceeded")
    assert has_element?(usage, "button[phx-value-id='#{id}'][aria-expanded='true']")

    log("live-update", %{user_id: ctx.local.id})
    assert has_element?(usage, "#error-detail-#{id}:not([hidden])")
  end

  test "global admins see spend across organizations and master requests", ctx do
    log("local-model", %{user_id: ctx.local.id})
    log("foreign-model", %{user_id: ctx.foreign.id})
    log("master-model")

    conn = log_in(ctx.global)
    {:ok, _dash, html} = live(conn, "/")
    assert html =~ "BEAM Cluster"
    assert html =~ "$0.030000"

    {:ok, _usage, usage_html} = live(conn, "/usage")

    for page <- [html, usage_html] do
      assert page =~ "Showing 1–3 of 3"
      assert page =~ ctx.local.email
      assert page =~ ctx.foreign.email
      assert page =~ "local-model"
      assert page =~ "foreign-model"
      assert page =~ "master-model"
    end
  end

  defp user(email, team_id, role \\ "member") do
    {:ok, user} = Auth.create_user(%{"email" => email, "team_id" => team_id, "role" => role})
    user
  end

  defp log_in(user) do
    {:ok, %{key: key}} = Auth.generate_key(%{"user_id" => user.id})
    build_conn() |> post("/login", %{"master_key" => key}) |> recycle()
  end

  defp log(model, attrs \\ %{}) do
    %{
      id: Ecto.UUID.generate(),
      model_name: model,
      provider: "openai",
      prompt_tokens: 3,
      completion_tokens: 7,
      total_tokens: 10,
      spend_usd: 0.01,
      latency_ms: 25,
      status: "ok",
      inserted_at: DateTime.utc_now()
    }
    |> Map.merge(attrs)
    |> SpendLogger.log()
  end
end
