defmodule WaarnWeb.RollupUsageLiveTest do
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Waarn.{Auth, SpendLogger}

  @endpoint WaarnWeb.OpsEndpoint

  setup do
    Auth.reset()
    SpendLogger.reset()
    Auth.put_master_key("rollup-master")

    on_exit(fn ->
      Auth.put_master_key(nil)
      Auth.reset()
      SpendLogger.reset()
    end)

    org = organization("Acme")
    team = team(org, "Engineering")
    support = team(org, "Support")
    outside = organization("Other")
    outside_team = team(outside, "Private team")
    admin = user(team, "admin@acme.test", "org_admin")
    {:ok, %{key: key}} = Auth.generate_key(%{"user_id" => admin.id})

    %{
      org: org,
      team: team,
      support: support,
      outside: outside,
      outside_team: outside_team,
      key: key
    }
  end

  test "rolls up organization spend by team and drills down to users with the same filters",
       ctx do
    alice = user(ctx.team, "alice@acme.test")
    bob = user(ctx.team, "bob@acme.test")
    carol = user(ctx.support, "carol@acme.test")
    outside = user(ctx.outside_team, "private@example.test")
    day = ~U[2026-08-01 12:00:00Z]

    log(ctx.team, alice, "model-a", day, 100, 0.125, {"OpenCode", "1.0"})
    log(ctx.team, alice, "model-a", day, 200, 0.25, {"OpenCode", "2.0"})
    log(ctx.team, bob, "model-b", day, 400, 0.125, {"Claude Code", nil})
    log(ctx.support, carol, "model-a", day, 25, 0.0625)
    log(ctx.outside_team, outside, "model-a", day, 900, 2.0, {"Private agent", nil})
    log(ctx.team, alice, "model-a", DateTime.add(day, -1, :day), 900, 3.0)

    conn = login(ctx.key)
    org_path = org_path(ctx.org)
    team_path = team_path(ctx.org, ctx.team)
    {:ok, management, _} = live(conn, "/access/organizations/#{ctx.org.id}")
    assert has_element?(management, "a[href='#{org_path}']", "Organization usage")
    assert has_element?(management, "a[href='#{team_path}']", "Team usage")

    {:ok, org_view, _} = live(conn, org_path)

    org_view
    |> form("#rollup-usage-filter-form", %{"from" => "2026-08-01", "to" => "2026-08-01"})
    |> render_change(%{"_target" => ["from"]})

    assert_patch(org_view)

    assert has_element?(
             org_view,
             "#usage-rollup tbody tr",
             ~r/Engineering\s+3\s+700\s+\$0\.500000/
           )

    assert has_element?(org_view, "#usage-rollup tbody tr", ~r/Support\s+1\s+25\s+\$0\.062500/)
    assert has_element?(org_view, "#usage-rollup tfoot tr", ~r/Total\s+4\s+725\s+\$0\.562500/)
    refute has_element?(org_view, ".report-chart li", "Private team")

    assert has_element?(
             org_view,
             "#rollup-by-model tbody tr",
             ~r/model-a\s+3\s+325\s+\$0\.437500/
           )

    assert has_element?(org_view, "#rollup-by-agent tbody tr", ~r/Not reported\s+1\s+25/)
    refute has_element?(org_view, ".report-chart li", "Private agent")

    {:ok, team_view, _} =
      org_view
      |> element("#usage-rollup a", "Engineering")
      |> render_click()
      |> follow_redirect(conn)

    assert has_element?(team_view, "#rollup-usage-from[value='2026-08-01']")

    assert has_element?(
             team_view,
             "#usage-rollup tbody tr",
             ~r/alice@acme\.test\s+2\s+300\s+\$0\.375000/
           )

    assert has_element?(
             team_view,
             "#usage-rollup tbody tr",
             ~r/bob@acme\.test\s+1\s+400\s+\$0\.125000/
           )

    refute has_element?(team_view, "#usage-rollup tbody tr", ~r/carol|private/)

    team_view
    |> form("#rollup-usage-filter-form", %{"model" => "MODEL-A"})
    |> render_change()

    assert_patch(team_view)
    refute has_element?(team_view, "#usage-rollup tbody tr", ~r/bob@/)

    assert has_element?(
             team_view,
             "#rollup-by-model tbody tr",
             ~r/model-a\s+2\s+300\s+\$0\.375000/
           )

    assert has_element?(
             team_view,
             "#rollup-by-agent tbody tr",
             ~r/OpenCode 1\.0\s+1\s+100\s+\$0\.125000/
           )

    assert has_element?(team_view, "#rollup-by-agent tbody tr", ~r/OpenCode 2\.0\s+1\s+200/)
    refute has_element?(team_view, "#rollup-by-agent tbody tr", ~r/Claude Code|Not reported/)

    for table <- ["usage-rollup", "rollup-by-model", "rollup-by-agent"] do
      assert has_element?(team_view, "button[data-csv-table='#{table}']", "Download CSV")
    end

    {:ok, user_view, _} =
      team_view
      |> element("#usage-rollup a", alice.email)
      |> render_click()
      |> follow_redirect(conn)

    assert has_element?(user_view, "#user-usage-model[value='MODEL-A']")
    assert has_element?(user_view, "#user-usage-by-model tbody tr", ~r/model-a\s+2\s+300/)
  end

  test "historical team totals do not move with a user", ctx do
    member = user(ctx.team, "moving@acme.test")
    now = DateTime.utc_now()
    log(ctx.team, member, "model-a", now, 12, 0.125)
    assert {:ok, member} = Auth.update_user(member.id, %{"team_id" => ctx.support.id})
    log(ctx.support, member, "model-a", now, 25, 0.25)

    conn = login(ctx.key)
    {:ok, previous, _} = live(conn, team_path(ctx.org, ctx.team))
    assert has_element?(previous, "#usage-rollup tbody tr", ~r/Former user\s+1\s+12/)
    refute has_element?(previous, "#usage-rollup a", member.email)

    {:ok, current, _} = live(conn, team_path(ctx.org, ctx.support))
    assert has_element?(current, "#usage-rollup tbody tr", ~r/moving@acme\.test\s+1\s+25/)
  end

  test "enforces organization and team boundaries for direct report URLs", ctx do
    conn = login(ctx.key)
    assert {:error, {:live_redirect, %{to: "/access"}}} = live(conn, org_path(ctx.outside))

    assert {:error, {:live_redirect, %{to: "/access"}}} =
             live(conn, team_path(ctx.org, ctx.outside_team))

    assert {:error, {:live_redirect, %{to: "/access"}}} =
             live(conn, team_path(ctx.outside, ctx.outside_team))

    assert {:ok, _, html} = live(login("rollup-master"), team_path(ctx.outside, ctx.outside_team))
    assert html =~ "Private team"
    assert html =~ "No usage recorded for the selected filters."
  end

  defp login(key) do
    %{build_conn() | remote_ip: {192, 0, 2, 17}}
    |> post("/login", %{"master_key" => key})
    |> recycle()
  end

  defp organization(name) do
    {:ok, org} = Auth.create_organization(%{"name" => name})
    org
  end

  defp team(org, name) do
    {:ok, team} = Auth.create_team(%{"name" => name, "organization_id" => org.id})
    team
  end

  defp user(team, email, role \\ "member") do
    {:ok, user} = Auth.create_user(%{"team_id" => team.id, "email" => email, "role" => role})
    user
  end

  defp org_path(org), do: "/access/organizations/#{org.id}/usage"
  defp team_path(org, team), do: "/access/organizations/#{org.id}/teams/#{team.id}/usage"

  defp log(team, user, model, timestamp, tokens, spend, {agent, version} \\ {nil, nil}) do
    id = Ecto.UUID.generate()

    SpendLogger.log(%{
      id: id,
      request_id: id,
      api_key_id: nil,
      team_id: team.id,
      user_id: user.id,
      model_name: model,
      provider: "openrouter",
      agent_harness: agent,
      agent_version: version,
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
