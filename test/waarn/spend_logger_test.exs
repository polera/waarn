defmodule Waarn.SpendLoggerTest do
  use ExUnit.Case, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias Waarn.{Auth, Budget, Repo, SpendLogger}
  alias WaarnWeb.SpendFilters

  setup do
    SpendLogger.reset()

    on_exit(fn ->
      SpendLogger.reset()
    end)

    :ok
  end

  defp log_entry(attrs) do
    base = %{
      id: Ecto.UUID.generate(),
      request_id: "req-" <> Integer.to_string(System.unique_integer([:positive])),
      api_key_id: nil,
      team_id: nil,
      user_id: nil,
      model_name: "gpt-4o-mini",
      provider: "openai",
      prompt_tokens: 10,
      completion_tokens: 5,
      total_tokens: 15,
      spend_usd: 0.001,
      latency_ms: 25,
      status: "ok",
      inserted_at: DateTime.utc_now()
    }

    SpendLogger.log(Map.merge(base, attrs))
  end

  test "buffers error details and defaults omitted details to nil" do
    detail = "Provider rejected the request"

    assert %{id: failed_id, error_detail: ^detail} =
             Budget.record_request(status: "error", error_detail: detail)

    assert :ok = log_entry(%{})

    assert [
             %{status: "ok", error_detail: nil},
             %{id: ^failed_id, status: "error", error_detail: ^detail}
           ] = SpendLogger.list_recent()
  end

  @tag skip: if(is_nil(System.get_env("WAARN_TEST_DATABASE_URL")), do: "No test database URL")
  test "round-trips nullable error details through Postgres queries and hydration" do
    start_repo()

    detail = "Provider error: " <> String.duplicate("requête refusée\n", 20)
    now = DateTime.utc_now()
    failed_id = Ecto.UUID.generate()
    successful_id = Ecto.UUID.generate()

    assert :ok =
             log_entry(%{id: failed_id, status: "error", error_detail: detail, inserted_at: now})

    assert :ok = log_entry(%{id: successful_id, inserted_at: DateTime.add(now, 1, :second)})
    assert :ok = SpendLogger.flush_now()
    assert :ok = SpendLogger.reset()

    assert %{entries: entries} = SpendLogger.query()

    assert [
             %{id: ^successful_id, status: "ok", error_detail: nil},
             %{id: ^failed_id, status: "error", error_detail: ^detail}
           ] = entries

    assert :ok = SpendLogger.hydrate_from_repo()
    assert SpendLogger.list_recent() == entries
  end

  test "filters by user_id, unassigned, model, and date range" do
    alice = Ecto.UUID.generate()
    bob = Ecto.UUID.generate()
    now = DateTime.utc_now()
    ten_days_ago = DateTime.add(now, -10 * 86_400, :second)
    two_days_ago = DateTime.add(now, -2 * 86_400, :second)

    log_entry(%{
      user_id: alice,
      model_name: "claude-sonnet",
      total_tokens: 100,
      spend_usd: 0.01,
      inserted_at: two_days_ago
    })

    log_entry(%{
      user_id: alice,
      model_name: "gpt-4o-mini",
      total_tokens: 50,
      spend_usd: 0.002,
      inserted_at: ten_days_ago
    })

    log_entry(%{
      user_id: bob,
      model_name: "claude-sonnet",
      total_tokens: 200,
      spend_usd: 0.02,
      inserted_at: now
    })

    log_entry(%{
      user_id: nil,
      model_name: "openrouter-auto",
      total_tokens: 80,
      spend_usd: 0.005,
      inserted_at: now
    })

    alice_res = SpendLogger.query(user_id: alice, include_by_model: true)
    assert alice_res.total_count == 2
    assert alice_res.summary.total_tokens == 150
    assert_in_delta alice_res.summary.total_spend_usd, 0.012, 1.0e-8
    assert Enum.map(alice_res.by_model, & &1.model) == ["claude-sonnet", "gpt-4o-mini"]

    unassigned_res = SpendLogger.query(user_id: :unassigned)
    assert unassigned_res.total_count == 1
    assert [%{model_name: "openrouter-auto"}] = unassigned_res.entries

    recent_cutoff = DateTime.add(now, -7 * 86_400, :second)
    recent_alice = SpendLogger.query(user_id: alice, from: recent_cutoff)
    assert recent_alice.total_count == 1
    assert [%{model_name: "claude-sonnet"}] = recent_alice.entries

    model_res = SpendLogger.query(model: "SONNET")
    assert model_res.total_count == 2
    assert model_res.summary.total_tokens == 300

    invalid_user = SpendLogger.query(user_id: "not-a-uuid")
    assert invalid_user.total_count == 0
    assert invalid_user.entries == []
  end

  test "paginates newest-first while summarizing the full filtered dataset" do
    now = DateTime.utc_now()

    for idx <- 1..5 do
      log_entry(%{
        model_name: "model-#{idx}",
        total_tokens: idx * 10,
        spend_usd: idx * 0.001,
        inserted_at: DateTime.add(now, -idx * 60, :second)
      })
    end

    page1 = SpendLogger.query(page: 1, per_page: 2, include_by_model: true)
    assert page1.total_count == 5
    assert page1.total_pages == 3
    assert page1.page == 1
    assert Enum.map(page1.entries, & &1.model_name) == ["model-1", "model-2"]
    assert page1.summary.total_requests == 5
    assert page1.summary.total_tokens == 150
    assert length(page1.by_model) == 5

    page2 = SpendLogger.query(page: 2, per_page: 2)
    assert Enum.map(page2.entries, & &1.model_name) == ["model-3", "model-4"]

    clamped = SpendLogger.query(page: 99, per_page: 2)
    assert clamped.page == 3
    assert Enum.map(clamped.entries, & &1.model_name) == ["model-5"]
  end

  test "formats timestamps and resolves log user from user_id or api_key_id fallback" do
    assert SpendFilters.format_timestamp(~U[2026-11-27 05:07:26.123456Z]) == "2026-11-27 05:07:26"
    assert SpendFilters.format_timestamp(~N[2026-11-27 05:07:26.123456]) == "2026-11-27 05:07:26"
    assert SpendFilters.format_timestamp(nil) == "—"

    user_id = Ecto.UUID.generate()
    key_with_user = Ecto.UUID.generate()
    key_without_user = Ecto.UUID.generate()
    user_map = %{user_id => "alice@example.com"}

    key_map = %{
      key_with_user => %{id: key_with_user, user_id: user_id, key_prefix: "sk-waarn-u123"},
      key_without_user => %{id: key_without_user, user_id: nil, key_prefix: "sk-waarn-k456"}
    }

    assert SpendFilters.format_log_user(%{user_id: user_id, api_key_id: nil}, user_map, key_map) ==
             "alice@example.com"

    assert SpendFilters.format_log_user(
             %{user_id: nil, api_key_id: key_with_user},
             user_map,
             key_map
           ) == "alice@example.com"

    assert SpendFilters.format_log_user(
             %{user_id: nil, api_key_id: key_without_user},
             user_map,
             key_map
           ) == "sk-waarn-k456"

    assert SpendFilters.format_log_user(%{user_id: nil, api_key_id: nil}, user_map, key_map) ==
             "—"
  end

  test "scopes buffered spend at the time it was recorded" do
    assert_scoped_spend(fn -> :ok end)
  end

  @tag skip: if(is_nil(System.get_env("WAARN_TEST_DATABASE_URL")), do: "No test database URL")
  test "scopes persisted spend at the time it was recorded" do
    start_repo()

    assert_scoped_spend(fn ->
      assert :ok = SpendLogger.flush_now()
      assert :ok = SpendLogger.reset()
    end)
  end

  test "records the user's current team only when it agrees with the recorded organization" do
    Auth.reset()
    on_exit(fn -> Auth.reset() end)

    {:ok, org} = Auth.create_organization(%{"name" => "Home"})
    {:ok, other} = Auth.create_organization(%{"name" => "Away"})
    {:ok, team} = Auth.create_team(%{"organization_id" => org.id})
    {:ok, explicit_team} = Auth.create_team(%{"organization_id" => org.id})
    {:ok, user} = Auth.create_user(%{"email" => "member@example.test", "team_id" => team.id})
    {:ok, key} = Auth.generate_key(%{"user_id" => user.id})

    log_entry(%{user_id: user.id, model_name: "inferred"})
    log_entry(%{api_key_id: key.id, model_name: "via-key"})
    log_entry(%{user_id: user.id, team_id: explicit_team.id, model_name: "explicit"})
    log_entry(%{user_id: user.id, organization_id: other.id, model_name: "mismatched"})

    recorded =
      SpendLogger.list_recent()
      |> Map.new(&{&1.model_name, {&1.team_id, &1.organization_id}})

    assert recorded["inferred"] == {team.id, org.id}
    assert recorded["via-key"] == {team.id, org.id}
    assert recorded["explicit"] == {explicit_team.id, org.id}
    assert recorded["mismatched"] == {nil, nil}
  end

  defp assert_scoped_spend(persist) do
    Auth.reset()
    on_exit(fn -> Auth.reset() end)

    {:ok, org} = Auth.create_organization(%{"name" => "First"})
    {:ok, other} = Auth.create_organization(%{"name" => "Second"})
    {:ok, team} = Auth.create_team(%{"organization_id" => org.id})
    {:ok, other_team} = Auth.create_team(%{"organization_id" => other.id})
    {:ok, user} = Auth.create_user(%{"email" => "moving@example.test", "team_id" => team.id})
    {:ok, key} = Auth.generate_key(%{"organization_id" => org.id})

    ts = ~U[2026-11-27 05:10:00.000000Z]
    day = DateTime.to_date(ts)

    log_entry(%{user_id: user.id, model_name: "user-attributed", inserted_at: ts})
    log_entry(%{team_id: team.id, model_name: "team-attributed", inserted_at: ts})
    log_entry(%{api_key_id: key.id, model_name: "org-attributed", inserted_at: ts})
    log_entry(%{model_name: "master", inserted_at: ts})
    persist.()

    assert {:ok, _} = Auth.update_user(user.id, %{"team_id" => other_team.id})
    assert {:ok, _} = Auth.update_key(key.id, %{"organization_id" => other.id})
    log_entry(%{user_id: user.id, model_name: "after-transfer", inserted_at: ts})
    log_entry(%{team_id: team.id, user_id: user.id, model_name: "conflicting", inserted_at: ts})
    persist.()

    scope = {:organization, org.id}
    other_scope = {:organization, other.id}
    result = SpendLogger.query(scope: scope, include_by_model: true, per_page: 2, page: 2)
    assert %{total_count: 3, page: 2, total_pages: 2, entries: [_]} = result
    assert result.summary == %{total_requests: 3, total_tokens: 45, total_spend_usd: 0.003}

    assert Enum.map(result.by_model, & &1.model) ==
             ~w(org-attributed team-attributed user-attributed)

    assert %{total_count: 2} = SpendLogger.query(scope: scope, user_id: :unassigned)
    assert %{total_count: 0} = SpendLogger.query(scope: scope, model: "master")
    assert %{total_count: 0} = SpendLogger.query(scope: {:organization, nil})
    assert %{total_count: 6} = SpendLogger.query()
    assert %{entries: [%{model_name: "after-transfer"}]} = SpendLogger.query(scope: other_scope)

    assert [
             %{id: team_id, requests: 2, tokens: 30, spend: 0.002},
             %{id: nil, requests: 1, tokens: 15, spend: 0.001}
           ] = SpendLogger.query(scope: scope, group_by: :team).breakdown

    assert team_id == team.id

    team_scoped = SpendLogger.query(scope: scope, team_id: team.id, group_by: :user)
    assert team_scoped.total_count == 2
    assert [%{id: user_id, requests: 1}, %{id: nil, requests: 1}] = team_scoped.breakdown
    assert user_id == user.id

    assert [%{id: ^user_id, requests: 2}, %{id: nil, requests: 1}] =
             SpendLogger.query(team_id: team.id, group_by: :user).breakdown

    assert [%{id: other_team_id, requests: 1}] =
             SpendLogger.query(scope: other_scope, group_by: :team).breakdown

    assert other_team_id == other_team.id

    assert [%{id: ^team_id, requests: 1}] =
             SpendLogger.query(scope: scope, user_id: user.id, group_by: :team).breakdown

    assert %{total_count: 0, breakdown: []} =
             SpendLogger.query(team_id: "not-a-uuid", group_by: :user)

    assert %{breakdown: []} = SpendLogger.query(scope: scope)

    users = %{user.id => user.email}

    assert {:ok, [%{model: "user-attributed"}]} =
             SpendLogger.daily_by_user(users, day, day, scope: scope)

    assert {:ok, [%{model: "after-transfer"}]} =
             SpendLogger.daily_by_user(users, day, day, scope: other_scope)
  end

  defp start_repo do
    start_supervised!(
      {Repo, url: System.fetch_env!("WAARN_TEST_DATABASE_URL"), pool: Sandbox, pool_size: 2}
    )

    Ecto.Migrator.run(Repo, :up, all: true)
    :ok = Sandbox.mode(Repo, :manual)
    :ok = Sandbox.checkout(Repo)
    :ok = Sandbox.mode(Repo, {:shared, self()})
  end

  @tag skip: if(is_nil(System.get_env("WAARN_TEST_DATABASE_URL")), do: "No test database URL")
  test "normalizes Postgres timestamps and user IDs on query and auth hydration" do
    start_repo()
    Auth.reset()

    on_exit(fn ->
      Auth.reset()
      SpendLogger.reset()
    end)

    {:ok, alice} = Auth.create_user(%{"email" => "pg-alice@example.com"})
    {:ok, bob} = Auth.create_user(%{"email" => "pg-bob@example.com"})
    {:ok, %{id: key_id}} = Auth.generate_key(%{"user_id" => alice.id})

    ts = ~U[2026-11-27 05:10:00.000000Z]

    log_entry(%{
      api_key_id: key_id,
      user_id: alice.id,
      model_name: "gemini4-neon",
      agent_harness: "Claude Code",
      agent_version: "2.1.0",
      inserted_at: ts
    })

    assert :ok = SpendLogger.flush_now()
    assert :ok = SpendLogger.reset()

    result =
      SpendLogger.query(
        user_id: alice.id,
        from: DateTime.add(ts, -60, :second),
        include_by_agent: true
      )

    assert [%{agent: "Claude Code 2.1.0", requests: 1, tokens: 15, spend: 0.001}] =
             result.by_agent

    assert result.total_count == 1
    assert [entry] = result.entries
    assert %DateTime{} = entry.inserted_at
    assert entry.user_id == alice.id
    assert entry.api_key_id == key_id
    assert entry.agent_harness == "Claude Code"
    assert entry.agent_version == "2.1.0"
    assert SpendFilters.format_timestamp(entry.inserted_at) == "2026-11-27 05:10:00"

    assert {:ok,
            [
              %{
                user_id: user_id,
                user_email: "pg-alice@example.com",
                date: ~D[2026-11-27],
                model: "gemini4-neon",
                requests: 1,
                tokens: 15,
                spend_usd: 0.001
              }
            ]} =
             SpendLogger.daily_by_user(%{alice.id => alice.email}, ~D[2026-11-27], ~D[2026-11-27])

    assert user_id == alice.id

    assert {:ok, []} =
             SpendLogger.daily_by_user(%{bob.id => bob.email}, ~D[2026-11-27], ~D[2026-11-27])

    Auth.reset()
    assert :ok = Auth.hydrate_from_repo()
    users = Auth.list_users()
    assert Enum.map(users, & &1.id) |> MapSet.new() == MapSet.new([alice.id, bob.id])
    assert Enum.all?(users, &match?(%DateTime{}, &1.inserted_at))
  end
end
