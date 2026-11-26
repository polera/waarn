defmodule Warn.SpendLogger do
  use GenServer

  alias Warn.Queries.SpendLogs

  @table :warn_spend_logs_buffer
  @flush_interval_ms 2_000
  @max_recent_logs 500

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    :ets.new(@table, [:named_table, :public, :ordered_set, read_concurrency: true])
    schedule_flush()
    {:ok, %{pending: []}}
  end

  def log(entry) when is_map(entry) do
    seq = System.unique_integer([:monotonic, :positive])
    :ets.insert(@table, {seq, entry})
    Phoenix.PubSub.broadcast(Warn.PubSub, "warn:spend", {:spend_logged, entry})
    GenServer.cast(__MODULE__, {:enqueue, entry})
  end

  def list_recent(limit \\ 50) do
    :ets.tab2list(@table)
    |> Enum.reverse()
    |> Enum.take(limit)
    |> Enum.map(fn {_key, entry} -> entry end)
  end

  def summary do
    logs = list_recent(@max_recent_logs)

    Enum.reduce(
      logs,
      %{total_requests: 0, total_tokens: 0, total_spend_usd: 0.0},
      fn entry, acc ->
        %{
          total_requests: acc.total_requests + 1,
          total_tokens: acc.total_tokens + entry.total_tokens,
          total_spend_usd: Float.round(acc.total_spend_usd + entry.spend_usd, 8)
        }
      end
    )
  end

  def reset do
    GenServer.call(__MODULE__, :reset)
  end

  def hydrate_from_repo do
    if Process.whereis(Warn.Repo) != nil do
      case SpendLogs.list_spend_logs(limit: @max_recent_logs) do
        {:ok, rows} ->
          rows
          |> Enum.reverse()
          |> Enum.each(fn row ->
            entry = normalize_db_row(row)
            seq = System.unique_integer([:monotonic, :positive])
            :ets.insert(@table, {seq, entry})

            if entry.api_key_id do
              Warn.Budget.apply_remote_spend({:key, entry.api_key_id}, entry.spend_usd)
            end

            if entry.team_id do
              Warn.Budget.apply_remote_spend({:team, entry.team_id}, entry.spend_usd)
            end
          end)

        _ ->
          :ok
      end
    end

    :ok
  end

  defp normalize_db_row(row) do
    Map.new(row, fn
      {k, %Decimal{} = d} ->
        {k, Decimal.to_float(d)}

      {k, <<_::128>> = bin} when k in [:id, :api_key_id, :team_id, :user_id] ->
        {k, Ecto.UUID.load!(bin)}

      {k, v} ->
        {k, v}
    end)
  end

  @impl true
  def handle_cast({:enqueue, entry}, state) do
    trim_recent()
    {:noreply, %{state | pending: [entry | state.pending]}}
  end

  @impl true
  def handle_call(:reset, _from, _state) do
    :ets.delete_all_objects(@table)
    {:reply, :ok, %{pending: []}}
  end

  @impl true
  def handle_info(:flush, %{pending: []} = state) do
    schedule_flush()
    {:noreply, state}
  end

  @impl true
  def handle_info(:flush, %{pending: pending} = state) do
    if Process.whereis(Warn.Repo) != nil do
      pending
      |> Enum.reverse()
      |> Enum.each(fn entry ->
        try do
          SpendLogs.insert_spend_log(dump_uuids(entry))
        rescue
          _ -> :ok
        end
      end)
    end

    schedule_flush()
    {:noreply, %{state | pending: []}}
  end

  defp trim_recent do
    size = :ets.info(@table, :size)

    if size > @max_recent_logs do
      first = :ets.first(@table)
      if first != :"$end_of_table", do: :ets.delete(@table, first)
    end
  end

  defp schedule_flush do
    Process.send_after(self(), :flush, @flush_interval_ms)
  end

  defp dump_uuids(map) do
    Enum.reduce([:id, :api_key_id, :team_id, :user_id], map, fn field, acc ->
      case Map.get(acc, field) do
        val when is_binary(val) ->
          case Ecto.UUID.dump(val) do
            {:ok, bin} -> Map.put(acc, field, bin)
            :error -> acc
          end

        _ ->
          acc
      end
    end)
  end
end
