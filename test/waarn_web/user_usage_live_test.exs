defmodule WaarnWeb.UserUsageLiveTest do
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Waarn.{Auth, RateLimit, SpendLogger}

  @endpoint WaarnWeb.OpsEndpoint

  setup do
    RateLimit.reset()
    Auth.reset()
    Auth.put_master_key("usage-master-key")
    SpendLogger.reset()

    on_exit(fn ->
      RateLimit.reset()
      Auth.put_master_key(nil)
      Auth.reset()
      SpendLogger.reset()
    end)

    :ok
  end

  test "aggregates the selected user's requests, tokens and spend by model" do
    user = create_user("selected@example.com")
    other = create_user("other@example.com")
    now = DateTime.utc_now()
    old = DateTime.add(now, -10, :day)
    log(user, "model-a", now, 20, 0.125, "OpenCode")
    log(user, "model-a", now, 10, 0.375, " OpenCode ")
    log(user, "model-b", now, 5, 0.0625)
    log(user, "model-c", old, 12, 0.25, "Older Agent")
    log(other, "model-a", now, 99, 0.5, "Outside Agent")
    log(other, "outside-model", now, 100, 0.5)

    path = usage_path(user.id)
    {:ok, view, html} = live(login("usage-master-key"), path)
    assert html =~ user.email
    refute html =~ other.email
    assert has_element?(view, "a[href='/access/users']", "Back to users")
    refute has_element?(view, "#user-usage-filter-form [name=user]")
    assert has_element?(view, "#user-usage-range option[value='7d'][selected]")
    assert has_element?(view, "#user-usage-by-model tbody tr", ~r/model-a\s+2\s+30\s+\$0\.500000/)
    assert has_element?(view, "#user-usage-by-model tbody tr", ~r/model-b\s+1\s+5\s+\$0\.062500/)
    assert has_element?(view, "#user-usage-by-model tfoot tr", ~r/Total\s+3\s+35\s+\$0\.562500/)
    refute has_element?(view, "#user-usage-by-model tbody tr", ~r/model-c|outside-model/)

    assert has_element?(
             view,
             "#user-usage-by-agent tbody tr",
             ~r/OpenCode\s+2\s+30\s+\$0\.500000/
           )

    assert has_element?(
             view,
             "#user-usage-by-agent tbody tr",
             ~r/Not reported\s+1\s+5\s+\$0\.062500/
           )

    assert has_element?(view, ".report-chart figcaption", "Requests by agent")
    assert has_element?(view, ".report-chart li", ~r/OpenCode\s*2/)
    refute has_element?(view, "#user-usage-by-agent tbody tr", ~r/Older Agent|Outside Agent/)

    view
    |> form("#user-usage-filter-form", %{"range" => "all", "model" => "MODEL-C"})
    |> render_change(%{"_target" => ["range"]})

    assert URI.decode_query(URI.parse(assert_patch(view)).query) == %{
             "range" => "all",
             "model" => "MODEL-C"
           }

    assert has_element?(view, "#user-usage-by-model tbody tr", ~r/model-c\s+1\s+12\s+\$0\.250000/)
    refute has_element?(view, "#user-usage-by-model tbody tr", ~r/model-a|model-b/)

    assert has_element?(
             view,
             "#user-usage-by-agent tbody tr",
             ~r/Older Agent\s+1\s+12\s+\$0\.250000/
           )

    refute has_element?(view, ".report-chart li", "OpenCode")

    view |> element("button", "Reset") |> render_click()
    assert_patch(view, path)
    assert has_element?(view, "#user-usage-by-model tbody th", "model-a")
    refute has_element?(view, "#user-usage-by-model tbody th", "model-c")
  end

  test "dashboard and usage logs link visible users to their usage pages" do
    {_org, team} = create_scope("Local")
    {_other_org, other_team} = create_scope("Outside")
    admin = create_user("admin@example.com", team.id, "org_admin")
    local = create_user("local@example.com", team.id)
    other = create_user("other@example.com", other_team.id)
    {:ok, %{key: key}} = Auth.generate_key(%{"user_id" => admin.id})
    now = DateTime.utc_now()
    log(local, "local-model", now, 10, 0.125)
    log(other, "other-model", now, 20, 0.25)
    conn = login(key)

    for page <- ["/", "/usage"] do
      {:ok, view, _html} = live(conn, page)
      assert has_element?(view, "tbody a[href='#{usage_path(local.id)}']", local.email)
      refute has_element?(view, "a[href='#{usage_path(other.id)}']")
      assert has_element?(view, ".report-chart li", "local-model")
      refute has_element?(view, ".report-chart li", "other-model")
    end

    assert {:ok, _view, html} = live(conn, usage_path(local.id))
    assert html =~ "local-model"
  end

  test "uses inclusive UTC custom dates and displays an empty result when nothing matches" do
    user = create_user("dates@example.com")
    log(user, "previous-day", ~U[2026-04-07 23:59:59.999999Z], 1, 0.1)
    log(user, "first-request", ~U[2026-04-08 00:00:00Z], 2, 0.2)
    log(user, "last-request", ~U[2026-04-08 23:59:59.999999Z], 3, 0.3)
    log(user, "next-day", ~U[2026-04-09 00:00:00Z], 4, 0.4)

    path = usage_path(user.id)
    {:ok, view, _html} = live(login("usage-master-key"), path)

    view
    |> form("#user-usage-filter-form", %{"from" => "2026-04-08", "to" => "2026-04-08"})
    |> render_change(%{"_target" => ["from"]})

    assert URI.decode_query(URI.parse(assert_patch(view)).query) == %{
             "range" => "custom",
             "from" => "2026-04-08",
             "to" => "2026-04-08"
           }

    assert has_element?(view, "#user-usage-range option[value='custom'][selected]")
    assert has_element?(view, "#user-usage-by-model tbody th", "first-request")
    assert has_element?(view, "#user-usage-by-model tbody th", "last-request")
    refute has_element?(view, "#user-usage-by-model tbody th", ~r/previous-day|next-day/)

    assert render_patch(view, path <> "?from=2026-04-10&to=2026-04-10") =~
             "No usage recorded for the selected filters."

    refute has_element?(view, "#user-usage-by-model")
  end

  test "organization admins cannot switch the user in the URL or filter payload" do
    {org, admin_team} = create_scope("Local")
    {:ok, team} = Auth.create_team(%{"name" => "Local members", "organization_id" => org.id})
    {_outside, outside_team} = create_scope("Outside")
    admin = create_user("admin@example.com", admin_team.id, "org_admin")
    target = create_user("member@example.com", team.id)
    other = create_user("outside@example.com", outside_team.id)
    top_level = create_user("top-level@example.com")
    {:ok, %{key: key}} = Auth.generate_key(%{"user_id" => admin.id})
    now = DateTime.utc_now()
    log(target, "local-model", now, 5, 0.125)
    log(other, "outside-model", now, 10, 0.25)

    conn = login(key)
    path = usage_path(target.id)
    org_path = "/access/organizations/#{org.id}"
    {:ok, view, html} = live(conn, path <> "?user=#{other.id}&user_id=#{other.id}")
    assert html =~ target.email
    assert html =~ "local-model"
    refute html =~ "outside-model"
    assert has_element?(view, "a[href='#{org_path}/teams/#{team.id}']", "Back to users")

    updated = render_change(view, "filter", %{"range" => "all", "user" => other.id})
    assert_patch(view, path <> "?range=all")
    assert updated =~ "local-model"
    refute updated =~ "outside-model"

    for id <- [other.id, top_level.id, Ecto.UUID.generate()] do
      assert {:error, {:live_redirect, %{to: ^org_path, flash: %{"error" => "User not found"}}}} =
               live(conn, usage_path(id) <> "?user_id=#{target.id}")
    end

    assert {:ok, _} = Auth.update_user(target.id, %{"team_id" => outside_team.id})

    result = render_patch(view, path <> "?range=30d")
    assert {:error, {:live_redirect, %{to: ^org_path}}} = result
    assert {:ok, _view, html} = follow_redirect(result, conn, org_path)
    assert html =~ "User not found"
  end

  test "organization admins cannot see requests made before a user joined their organization" do
    {org, current_team} = create_scope("Current")
    {_previous_org, previous_team} = create_scope("Previous")
    admin = create_user("admin@example.com", current_team.id, "org_admin")
    user = create_user("transferred@example.com", previous_team.id)
    {:ok, %{key: key}} = Auth.generate_key(%{"user_id" => admin.id})
    now = DateTime.utc_now()
    log(user, "shared-model", now, 50, 0.5, "Previous Agent")
    log(user, "previous-model", now, 80, 0.8, "Previous Agent")

    assert {:ok, user} = Auth.update_user(user.id, %{"team_id" => current_team.id})
    log(user, "shared-model", now, 10, 0.125, "Current Agent")

    path = usage_path(user.id) <> "?range=all"
    {:ok, scoped, _html} = live(login(key), path)

    assert has_element?(
             scoped,
             "a[href='/access/organizations/#{org.id}/teams/#{current_team.id}']"
           )

    assert has_element?(
             scoped,
             "#user-usage-by-model tbody tr",
             ~r/shared-model\s+1\s+10\s+\$0\.125000/
           )

    refute has_element?(scoped, "#user-usage-by-model tbody th", "previous-model")
    refute has_element?(scoped, ".report-chart li", "Previous Agent")
    assert has_element?(scoped, "#user-usage-by-agent tbody th", "Current Agent")

    {:ok, global, _html} = live(login("usage-master-key"), path)

    assert has_element?(
             global,
             "#user-usage-by-model tbody tr",
             ~r/shared-model\s+2\s+60\s+\$0\.625000/
           )

    assert has_element?(global, "#user-usage-by-model tbody th", "previous-model")
  end

  test "requires sign-in and redirects missing or malformed user IDs" do
    assert {:error, {:redirect, %{to: "/login"}}} =
             live(build_conn(), usage_path(Ecto.UUID.generate()))

    conn = login("usage-master-key")

    for id <- [Ecto.UUID.generate(), "invalid-id"] do
      assert {:error,
              {:live_redirect, %{to: "/access/users", flash: %{"error" => "User not found"}}}} =
               live(conn, usage_path(id))
    end
  end

  defp login(key) do
    build_conn() |> post("/login", %{"master_key" => key}) |> recycle()
  end

  defp create_scope(name) do
    {:ok, org} = Auth.create_organization(%{"name" => name})
    {:ok, team} = Auth.create_team(%{"name" => name, "organization_id" => org.id})
    {org, team}
  end

  defp create_user(email, team_id \\ nil, role \\ "member") do
    {:ok, user} = Auth.create_user(%{"email" => email, "team_id" => team_id, "role" => role})
    user
  end

  defp usage_path(id), do: "/access/users/#{id}/usage"

  defp log(user, model, timestamp, tokens, spend, agent \\ nil) do
    id = Ecto.UUID.generate()

    SpendLogger.log(%{
      id: id,
      request_id: id,
      api_key_id: nil,
      team_id: user.team_id,
      user_id: user.id,
      model_name: model,
      provider: "openrouter",
      agent_harness: agent,
      prompt_tokens: tokens,
      completion_tokens: 0,
      total_tokens: tokens,
      spend_usd: spend,
      latency_ms: 1,
      status: "ok",
      inserted_at: timestamp
    })
  end
end
