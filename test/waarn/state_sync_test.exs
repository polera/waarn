defmodule Waarn.StateSyncTest do
  use ExUnit.Case, async: false

  alias Waarn.StateSync

  setup do
    prev_repo = Application.get_env(:waarn, :start_repo)
    prev_topologies = Application.get_env(:waarn, :cluster_topologies)
    prev_staleness = Application.get_env(:waarn, :key_sync_max_staleness_ms)

    on_exit(fn ->
      restore_env(:start_repo, prev_repo)
      restore_env(:cluster_topologies, prev_topologies)
      restore_env(:key_sync_max_staleness_ms, prev_staleness)

      if :ets.whereis(StateSync) != :undefined do
        :ets.delete(StateSync)
      end

      :persistent_term.erase({StateSync, :settings})
    end)

    :ok
  end

  test "reads mutable domains from ETS and enforces freshness on get/2 and fetch/1" do
    Application.put_env(:waarn, :start_repo, true)
    Application.put_env(:waarn, :cluster_topologies, test: [strategy: Cluster.Strategy.Gossip])
    Application.put_env(:waarn, :key_sync_max_staleness_ms, 5_000)

    :ets.new(StateSync, [:named_table, :public, read_concurrency: true])
    now = System.monotonic_time(:millisecond)

    :ets.insert(StateSync, {:checked_at, now})
    :ets.insert(StateSync, {{:domain, :identities}, %{users: %{"u1" => %{id: "u1"}}}})
    :ets.insert(StateSync, {{:domain, :credentials}, %{"cred1" => %{name: "cred1"}}})
    :persistent_term.put({StateSync, :settings}, %{cache: %{enabled: true}})

    assert {:ok, %{users: %{"u1" => %{id: "u1"}}}} = StateSync.fetch(:identities)
    assert %{"cred1" => %{name: "cred1"}} = StateSync.get(:credentials, fn -> :fallback end)
    assert %{cache: %{enabled: true}} = StateSync.get(:settings, fn -> :fallback end)
    assert :persistent_term.get({StateSync, :identities}, :absent) == :absent
    assert :persistent_term.get({StateSync, :credentials}, :absent) == :absent

    :ets.insert(StateSync, {:checked_at, now - 10_000})

    assert :error = StateSync.fetch(:identities)
    assert :error = StateSync.fetch(:settings)
    assert :fallback == StateSync.get(:identities, fn -> :fallback end)
    assert :fallback == StateSync.get(:credentials, fn -> :fallback end)
    assert :fallback == StateSync.get(:settings, fn -> :fallback end)
  end

  defp restore_env(key, nil), do: Application.delete_env(:waarn, key)
  defp restore_env(key, val), do: Application.put_env(:waarn, key, val)
end
