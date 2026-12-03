defmodule Waarn.KeySync do
  use GenServer

  require Logger

  alias Waarn.{Auth, KeySnapshotPeers, Repo}

  @poll_ms 2_000
  @max_delta 1_000
  @retire_table_ms 5_000

  def enabled? do
    Application.get_env(:waarn, :start_repo, false) and
      Application.get_env(:waarn, :cluster_topologies, []) != []
  end

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  def ready?, do: not enabled?() or match?({:ok, _}, fresh_snapshot())

  def lookup(hash), do: lookup_with_retry(hash, 1)

  defp lookup_with_retry(hash, retries) do
    with {:ok, table} <- fresh_snapshot() do
      case :ets.lookup(table, hash) do
        [{^hash, record}] when is_map(record) -> {:ok, record}
        _ -> :error
      end
    else
      _ -> {:error, :key_sync_unavailable}
    end
  rescue
    ArgumentError ->
      if retries > 0,
        do: lookup_with_retry(hash, retries - 1),
        else: {:error, :key_sync_unavailable}
  end

  def changed do
    if Process.whereis(__MODULE__) != nil and not Repo.in_transaction?() do
      GenServer.call(__MODULE__, :refresh, 5_000)
    end

    :ok
  catch
    :exit, _ -> :ok
  end

  def records, do: records_with_retry(1)

  defp records_with_retry(retries) do
    case fresh_snapshot() do
      {:ok, table} -> :ets.select(table, [{{:_, :"$1"}, [{:is_map, :"$1"}], [:"$1"]}])
      :error -> []
    end
  rescue
    ArgumentError ->
      if retries > 0, do: records_with_retry(retries - 1), else: []
  end

  def lookup_id(id), do: lookup_id_with_retry(id, 1)

  defp lookup_id_with_retry(id, retries) do
    with {:ok, table} <- fresh_snapshot(),
         [{{:id, ^id}, hash}] when is_binary(hash) <- :ets.lookup(table, {:id, id}) do
      lookup(hash)
    else
      _ -> :error
    end
  rescue
    ArgumentError ->
      if retries > 0, do: lookup_id_with_retry(id, retries - 1), else: :error
  end

  @impl true
  def init(_) do
    :ets.new(__MODULE__, [:named_table, :protected, read_concurrency: true])
    Phoenix.PubSub.subscribe(Waarn.PubSub, "waarn:cluster")
    :net_kernel.monitor_nodes(true)
    send(self(), :poll)
    {:ok, {nil, nil}}
  end

  @impl true
  def handle_call(:refresh, _from, state), do: {:reply, :ok, refresh(state)}

  @impl true
  def handle_info(:poll, state) do
    state = refresh(state)
    Process.send_after(self(), :poll, @poll_ms)
    {:noreply, state}
  end

  def handle_info(:publish_peer_snapshot, {revision, table} = state) do
    :ets.delete(__MODULE__, :peer_publication_pending)

    if KeySnapshotPeers.enabled?() and is_integer(revision) and not cached_revision?(revision) do
      records = :ets.select(table, [{{:_, :"$1"}, [{:is_map, :"$1"}], [:"$1"]}])
      cache_peer_snapshot(revision, records, nil)
    end

    {:noreply, state}
  end

  def handle_info({:delete_retired_table, retired}, state) do
    try do
      :ets.delete(retired)
    rescue
      ArgumentError -> :ok
    end

    {:noreply, state}
  end

  def handle_info({:nodeup, _}, state), do: {:noreply, refresh(state)}

  def handle_info({:cluster_event, origin, :key_changed}, state) when origin != node(),
    do: {:noreply, refresh(state)}

  def handle_info({:cluster_event, _, {:key_upsert, _}}, state), do: {:noreply, refresh(state)}
  def handle_info({:cluster_event, _, {:key_delete, _, _}}, state), do: {:noreply, refresh(state)}
  def handle_info(_, state), do: {:noreply, state}

  defp refresh(state) do
    started_at = now()
    {result, {revision, _} = next_state} = refresh(state, started_at)

    :telemetry.execute(
      [:waarn, :key_sync, :refresh],
      %{count: 1, duration: now() - started_at, revision: revision || 0},
      %{result: result}
    )

    next_state
  end

  defp refresh({revision, table} = state, checked_at) do
    case Repo.transaction(fn ->
           Repo.query!("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY")
           %{rows: [[head]]} = Repo.query!("SELECT revision FROM key_sync_head WHERE id = 1")

           cond do
             head == revision ->
               :unchanged

             is_integer(revision) and head > revision and head - revision <= @max_delta ->
               read_delta(revision, head)

             true ->
               if KeySnapshotPeers.enabled?() do
                 {:need_peer_snapshot, head}
               else
                 read_database_snapshot(head)
               end
           end
         end) do
      {:ok, :unchanged} ->
        :ets.insert(__MODULE__, {:snapshot, table, checked_at})

        if KeySnapshotPeers.enabled?() and not cached_revision?(revision) do
          schedule_peer_publication()
        end

        {:unchanged, state}

      {:ok, {:delta, head, changes}} ->
        apply_delta(table, changes)
        :ets.insert(__MODULE__, {:snapshot, table, checked_at})
        schedule_peer_publication()
        {:delta, {head, table}}

      {:ok, {:need_peer_snapshot, head}} ->
        case KeySnapshotPeers.fetch(head) do
          {:ok, records, peer_snapshot} ->
            install_snapshot(table, head, records, peer_snapshot, checked_at)

          {:error, reason} ->
            :telemetry.execute([:waarn, :key_snapshot, :fallback], %{count: 1}, %{reason: reason})
            refresh_database_snapshot(state, checked_at)
        end

      {:ok, {:snapshot, head, records, peer_snapshot}} ->
        install_snapshot(table, head, records, peer_snapshot, checked_at)

      {:error, _} ->
        refresh_failed(state)
    end
  rescue
    _ in [DBConnection.ConnectionError, Postgrex.Error] -> refresh_failed(state)
  end

  defp refresh_database_snapshot({_revision, table} = state, checked_at) do
    case Repo.transaction(fn ->
           Repo.query!("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY")
           %{rows: [[head]]} = Repo.query!("SELECT revision FROM key_sync_head WHERE id = 1")
           read_database_snapshot(head)
         end) do
      {:ok, {:snapshot, head, records, nil}} ->
        install_snapshot(table, head, records, nil, checked_at)

      _ ->
        refresh_failed(state)
    end
  rescue
    _ in [DBConnection.ConnectionError, Postgrex.Error] -> refresh_failed(state)
  end

  defp install_snapshot(old_table, head, records, peer_snapshot, checked_at) do
    next = :ets.new(__MODULE__, [:protected, read_concurrency: true])
    :ets.insert(next, Enum.flat_map(records, &key_entries/1))

    :ets.insert(__MODULE__, {:snapshot, next, checked_at})

    if old_table,
      do: Process.send_after(self(), {:delete_retired_table, old_table}, @retire_table_ms)

    cache_peer_snapshot(head, records, peer_snapshot)
    result = if peer_snapshot, do: :peer_snapshot, else: :snapshot
    {result, {head, next}}
  end

  defp refresh_failed(state) do
    Logger.warning("virtual key snapshot refresh failed")
    {:error, state}
  end

  defp read_delta(revision, head) do
    case Auth.key_changes(revision) do
      {:ok, changes} ->
        if Enum.map(changes, &elem(&1, 0)) == Enum.to_list((revision + 1)..head) do
          {:delta, head, Enum.uniq_by(changes, &elem(&1, 1))}
        else
          if KeySnapshotPeers.enabled?() do
            {:need_peer_snapshot, head}
          else
            read_database_snapshot(head)
          end
        end

      {:error, reason} ->
        Repo.rollback(reason)
    end
  end

  defp read_database_snapshot(head) do
    case Auth.key_snapshot() do
      {:ok, records} -> {:snapshot, head, records, nil}
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp schedule_peer_publication do
    if KeySnapshotPeers.enabled?() and
         :ets.insert_new(__MODULE__, {:peer_publication_pending, true}) do
      Process.send_after(self(), :publish_peer_snapshot, @poll_ms)
    end
  end

  defp cached_revision?(revision) do
    match?(
      [{:peer_snapshot, %Waarn.KeySnapshotManifest{revision: ^revision}, _}],
      :ets.lookup(__MODULE__, :peer_snapshot)
    )
  end

  defp cache_peer_snapshot(head, records, snapshot) do
    if KeySnapshotPeers.enabled?() do
      {manifest, chunks} = snapshot || KeySnapshotPeers.publish(head, records)
      :ets.insert(__MODULE__, {:peer_snapshot, manifest, chunks})
    end
  rescue
    _ in [DBConnection.ConnectionError, Postgrex.Error] ->
      Logger.warning("virtual key peer snapshot publication failed")
  end

  defp apply_delta(table, changes) do
    removals =
      Enum.flat_map(changes, fn {_, id, _} ->
        case :ets.lookup(table, {:id, id}) do
          [{{:id, ^id}, hash}] -> [{hash, nil}, {{:id, id}, nil}]
          [] -> []
        end
      end)

    upserts =
      Enum.flat_map(changes, fn
        {_, _, nil} -> []
        {_, _, record} -> key_entries(record)
      end)

    entries = Map.new(removals ++ upserts)
    :ets.insert(table, Map.to_list(entries))

    for {key, nil} <- entries do
      :ets.delete(table, key)
    end
  end

  defp key_entries(record), do: [{record.key_hash, record}, {{:id, record.id}, record.key_hash}]

  defp fresh_snapshot do
    with [{:snapshot, table, checked_at}] <- :ets.lookup(__MODULE__, :snapshot),
         true <-
           now() - checked_at < Application.get_env(:waarn, :key_sync_max_staleness_ms, 10_000) do
      {:ok, table}
    else
      _ -> :error
    end
  rescue
    ArgumentError -> :error
  end

  defp now, do: System.monotonic_time(:millisecond)
end
