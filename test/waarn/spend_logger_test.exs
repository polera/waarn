defmodule Waarn.SpendLoggerTest do
  use ExUnit.Case, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias Waarn.{Auth, Repo, SpendLogger}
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

  @tag skip: if(is_nil(System.get_env("WAARN_TEST_DATABASE_URL")), do: "No test database URL")
  test "normalizes Postgres timestamps and user IDs on query and auth hydration" do
    start_supervised!(
      {Repo, url: System.fetch_env!("WAARN_TEST_DATABASE_URL"), pool: Sandbox, pool_size: 2}
    )

    Ecto.Migrator.run(Repo, :up, all: true)
    :ok = Sandbox.mode(Repo, :manual)
    :ok = Sandbox.checkout(Repo)
    :ok = Sandbox.mode(Repo, {:shared, self()})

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

    result = SpendLogger.query(user_id: alice.id, from: DateTime.add(ts, -60, :second))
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
