defmodule WaarnWeb.SpendReportTest do
  use WaarnWeb.ConnCase, async: false

  alias Waarn.{Auth, SpendLogger}

  setup do
    Auth.reset()
    SpendLogger.reset()
    Auth.put_master_key("report-master")

    on_exit(fn ->
      Auth.put_master_key(nil)
      Auth.reset()
      SpendLogger.reset()
    end)

    {:ok, org} = Auth.create_organization(%{"name" => "First"})
    {:ok, outside} = Auth.create_organization(%{"name" => "Second"})
    {:ok, admin_team} = Auth.create_team(%{"organization_id" => org.id})
    {:ok, local_team} = Auth.create_team(%{"organization_id" => org.id})
    {:ok, outside_team} = Auth.create_team(%{"organization_id" => outside.id})

    {local, member_key} = identity("Local@example.com", "member", local_team.id)
    {remote, _} = identity("remote@example.com", "member", outside_team.id)
    {_, org_key} = identity("org-admin@example.com", "org_admin", admin_team.id)
    {_, global_key} = identity("global@example.com", "global_admin", nil)
    {_, unscoped_key} = identity("unscoped@example.com", "org_admin", nil)

    %{
      local: local,
      remote: remote,
      org_key: org_key,
      global_key: global_key,
      member_key: member_key,
      unscoped_key: unscoped_key
    }
  end

  test "rolls up the entire inclusive UTC date range by user, day, and model", ctx do
    log(ctx.local, "a", ~U[2026-11-01 23:59:59.999999Z])
    log(ctx.local, "a", ~U[2026-11-02 00:00:00Z])
    log(ctx.local, "a", ~U[2026-11-02 23:59:59.999999Z])
    log(ctx.local, "b", ~U[2026-11-02 01:00:00Z])
    log(ctx.local, "a", ~U[2026-11-03 01:00:00Z])
    log(ctx.local, "a", ~U[2026-11-04 00:00:00Z])
    log(ctx.remote, "a", ~U[2026-11-02 01:00:00Z])
    log(nil, "a", ~U[2026-11-02 01:00:00Z])

    assert %{"data" => rows} = ctx.global_key |> report() |> json_response(200)

    assert Enum.map(
             rows,
             &{&1["date"], &1["user_id"], &1["model"], &1["requests"], &1["tokens"],
              &1["spend_usd"]}
           ) == [
             {"2026-11-02", ctx.local.id, "a", 2, 14, 0.25},
             {"2026-11-02", ctx.local.id, "b", 1, 7, 0.125},
             {"2026-11-02", ctx.remote.id, "a", 1, 7, 0.125},
             {"2026-11-03", ctx.local.id, "a", 1, 7, 0.125}
           ]

    assert %{"data" => [%{"user_email" => "Local@example.com"} | _] = filtered} =
             "report-master" |> report("&user_email=local%40example.com") |> json_response(200)

    assert filtered == Enum.reject(rows, &(&1["user_id"] == ctx.remote.id))
  end

  test "org admins see only their organization and cannot probe an out-of-scope email", ctx do
    log(ctx.local, "a", ~U[2026-11-02 01:00:00Z])
    log(ctx.remote, "a", ~U[2026-11-02 01:00:00Z])

    assert %{"data" => [%{"user_email" => "Local@example.com"}]} =
             ctx.org_key |> report() |> json_response(200)

    for email <- ["remote%40example.com", "missing%40example.com"] do
      assert %{"data" => []} =
               ctx.org_key |> report("&user_email=" <> email) |> json_response(200)
    end

    for key <- [ctx.member_key, ctx.unscoped_key] do
      assert %{"error" => %{"type" => "forbidden"}} = key |> report() |> json_response(403)
    end

    assert %{"error" => %{"type" => "authentication_error"}} =
             build_conn() |> get("/spend/report") |> json_response(401)
  end

  test "logs and summaries only include the requesting admin's organization", ctx do
    log(ctx.local, "local-model", ~U[2026-11-02 01:00:00Z])
    log(ctx.remote, "remote-model", ~U[2026-11-02 01:00:00Z])
    log(nil, "unassigned-model", ~U[2026-11-02 01:00:00Z])

    conn = put_req_header(build_conn(), "authorization", "Bearer " <> ctx.org_key)

    assert %{"data" => [%{"model_name" => "local-model"}]} =
             conn |> get("/spend/logs") |> json_response(200)

    assert %{"total_requests" => 1, "total_spend_usd" => 0.125} =
             conn |> get("/spend/summary") |> json_response(200)

    conn = put_req_header(build_conn(), "authorization", "Bearer " <> ctx.global_key)
    assert %{"total_requests" => 3} = conn |> get("/spend/summary") |> json_response(200)
  end

  test "daily reporting does not reveal usage recorded before a user joined the organization",
       ctx do
    log(ctx.remote, "old-model", ~U[2026-11-02 01:00:00Z])
    assert {:ok, moved} = Auth.update_user(ctx.remote.id, %{"team_id" => ctx.local.team_id})
    log(moved, "new-model", ~U[2026-11-02 02:00:00Z])

    assert %{"data" => [%{"model" => "new-model"}]} =
             ctx.org_key |> report() |> json_response(200)
  end

  test "rejects missing, invalid or reversed dates and blank email", ctx do
    for query <- [
          "",
          "from=2026-02-30&to=2026-03-01",
          "from=2026-11-03&to=2026-11-02",
          "from=2026-11-02&to=2026-11-02&user_email=%20"
        ] do
      assert %{"error" => %{"type" => "invalid_request_error"}} =
               build_conn()
               |> put_req_header("x-api-key", ctx.global_key)
               |> get("/spend/report?" <> query)
               |> json_response(400)
    end
  end

  defp identity(email, role, team_id) do
    {:ok, user} = Auth.create_user(%{"email" => email, "role" => role, "team_id" => team_id})
    {:ok, %{key: key}} = Auth.generate_key(%{"user_id" => user.id})
    {user, key}
  end

  defp log(user, model, timestamp) do
    SpendLogger.log(%{
      id: Ecto.UUID.generate(),
      user_id: user && user.id,
      model_name: model,
      inserted_at: timestamp,
      total_tokens: 7,
      spend_usd: 0.125
    })
  end

  defp report(key, extra \\ "") do
    build_conn()
    |> put_req_header("authorization", "Bearer " <> key)
    |> get("/spend/report?from=2026-11-02&to=2026-11-03" <> extra)
  end
end
