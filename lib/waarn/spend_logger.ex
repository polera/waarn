defmodule Waarn.SpendLogger do
  use GenServer

  require Logger

  alias Waarn.Queries.SpendLogs

  @table :waarn_spend_logs_buffer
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
    entry = Map.merge(%{agent_harness: nil, agent_version: nil}, entry)
    seq = System.unique_integer([:monotonic, :positive])
    :ets.insert(@table, {seq, entry})
    Phoenix.PubSub.broadcast(Waarn.PubSub, "waarn:spend", {:spend_logged, entry})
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

  def query(opts \\ []) do
    filters = normalize_query_opts(opts)

    if filters.user_filter == :none do
      empty_query_result(filters.per_page)
    else
      if Process.whereis(Waarn.Repo) != nil do
        flush_now()

        case query_repo(filters) do
          {:ok, result} ->
            result

          {:error, reason} ->
            Logger.error("spend_logs query failed: #{inspect(reason)}")
            query_ets(filters)
        end
      else
        query_ets(filters)
      end
    end
  end

  def daily_by_user(users, _from, _to) when map_size(users) == 0, do: {:ok, []}

  def daily_by_user(users, from, to) do
    result =
      if Process.whereis(Waarn.Repo) do
        flush_now()

        SpendLogs.summarize_daily_by_user(
          user_ids: Enum.map(Map.keys(users), &Ecto.UUID.dump!/1),
          from_date: from,
          to_date: to
        )
      else
        {:ok, daily_by_user_ets(users, from, to)}
      end

    with {:ok, rows} <- result do
      {:ok,
       rows
       |> Enum.map(fn row ->
         row = normalize_db_row(row)

         Map.merge(row, %{
           user_email: Map.fetch!(users, row.user_id),
           spend_usd: Float.round(to_float(row.spend_usd), 8)
         })
       end)
       |> Enum.sort_by(&{Date.to_iso8601(&1.date), &1.user_email, &1.model})}
    end
  end

  defp daily_by_user_ets(users, from, to) do
    @table
    |> :ets.tab2list()
    |> Enum.reduce(%{}, fn {_seq, entry}, rows ->
      date =
        entry.inserted_at
        |> DateTime.to_unix(:microsecond)
        |> DateTime.from_unix!(:microsecond)
        |> DateTime.to_date()

      if Map.has_key?(users, entry[:user_id]) and Date.compare(date, from) != :lt and
           Date.compare(date, to) != :gt do
        key = {date, entry.user_id, entry.model_name}

        Map.update(rows, key, {1, entry.total_tokens, entry.spend_usd}, fn {count, tokens, spend} ->
          {count + 1, tokens + entry.total_tokens, spend + entry.spend_usd}
        end)
      else
        rows
      end
    end)
    |> Enum.map(fn {{date, user_id, model}, {requests, tokens, spend}} ->
      %{
        date: date,
        user_id: user_id,
        model: model,
        requests: requests,
        tokens: tokens,
        spend_usd: spend
      }
    end)
  end

  def flush_now do
    if Process.whereis(__MODULE__) != nil do
      GenServer.call(__MODULE__, :flush_now)
    else
      :ok
    end
  end

  def reset do
    GenServer.call(__MODULE__, :reset)
  end

  def hydrate_from_repo do
    if Process.whereis(Waarn.Repo) != nil do
      case SpendLogs.list_spend_logs(limit: @max_recent_logs) do
        {:ok, rows} ->
          rows
          |> Enum.reverse()
          |> Enum.each(fn row ->
            entry = normalize_db_row(row)
            seq = System.unique_integer([:monotonic, :positive])
            :ets.insert(@table, {seq, entry})
          end)

        {:error, reason} ->
          Logger.error("spend_logs hydration failed: #{inspect(reason)}")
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

      {k, %NaiveDateTime{} = ndt} ->
        {k, DateTime.from_naive!(ndt, "Etc/UTC")}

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
  def handle_call(:flush_now, _from, %{pending: []} = state) do
    {:reply, :ok, state}
  end

  @impl true
  def handle_call(:flush_now, _from, %{pending: pending} = state) do
    flush_entries(pending)
    {:reply, :ok, %{state | pending: []}}
  end

  @impl true
  def handle_info(:flush, %{pending: []} = state) do
    schedule_flush()
    {:noreply, state}
  end

  @impl true
  def handle_info(:flush, %{pending: pending} = state) do
    flush_entries(pending)
    schedule_flush()
    {:noreply, %{state | pending: []}}
  end

  defp flush_entries(pending) do
    if Process.whereis(Waarn.Repo) != nil do
      pending
      |> Enum.reverse()
      |> Enum.each(fn entry ->
        try do
          SpendLogs.insert_spend_log(dump_uuids(entry))
        rescue
          err ->
            Logger.error("spend_logs flush failed: #{Exception.message(err)}")
        end
      end)
    end
  end

  defp normalize_query_opts(opts) do
    map = Map.new(opts)
    page = max(parse_pos_int(Map.get(map, :page), 1), 1)
    per_page = map |> Map.get(:per_page) |> parse_pos_int(25) |> max(1) |> min(100)

    model =
      case Map.get(map, :model) do
        val when is_binary(val) ->
          trimmed = String.trim(val)
          if trimmed == "", do: nil, else: trimmed

        _ ->
          nil
      end

    %{
      user_filter: parse_user_filter(Map.get(map, :user_id)),
      model: model,
      from: normalize_datetime(Map.get(map, :from)),
      to: normalize_datetime(Map.get(map, :to)),
      page: page,
      per_page: per_page,
      include_by_model: Map.get(map, :include_by_model, false) == true
    }
  end

  defp parse_user_filter(nil), do: :all
  defp parse_user_filter(""), do: :all
  defp parse_user_filter(:all), do: :all
  defp parse_user_filter(:unassigned), do: :unassigned
  defp parse_user_filter("unassigned"), do: :unassigned

  defp parse_user_filter(val) when is_binary(val) do
    trimmed = String.trim(val)

    cond do
      trimmed == "" ->
        :all

      trimmed == "unassigned" ->
        :unassigned

      true ->
        case Ecto.UUID.dump(trimmed) do
          {:ok, bin} -> {:user, trimmed, bin}
          :error -> :none
        end
    end
  end

  defp parse_user_filter(_), do: :none

  defp normalize_datetime(%DateTime{} = dt), do: dt
  defp normalize_datetime(_), do: nil

  defp parse_pos_int(val, _default) when is_integer(val) and val > 0, do: val

  defp parse_pos_int(val, default) when is_binary(val) do
    case Integer.parse(String.trim(val)) do
      {n, ""} when n > 0 -> n
      _ -> default
    end
  end

  defp parse_pos_int(_, default), do: default

  defp empty_query_result(per_page) do
    %{
      entries: [],
      total_count: 0,
      page: 1,
      per_page: per_page,
      total_pages: 1,
      summary: %{total_requests: 0, total_tokens: 0, total_spend_usd: 0.0},
      by_model: []
    }
  end

  defp query_repo(filters) do
    {unassigned_only, user_id_bin} =
      case filters.user_filter do
        :unassigned -> {true, nil}
        {:user, _str, bin} -> {false, bin}
        :all -> {false, nil}
      end

    base_params = %{
      unassigned_only: unassigned_only,
      user_id: user_id_bin,
      model_query: filters.model,
      from_ts: filters.from,
      to_ts: filters.to
    }

    with {:ok, summary_rows} <- SpendLogs.summarize_spend_logs(base_params),
         summary_row = List.first(summary_rows) || %{},
         total_count = to_int(Map.get(summary_row, :total_requests, 0)),
         total_pages = calc_total_pages(total_count, filters.per_page),
         page = min(filters.page, total_pages),
         offset = (page - 1) * filters.per_page,
         {:ok, log_rows} <-
           SpendLogs.query_spend_logs(
             Map.merge(base_params, %{limit: filters.per_page, offset: offset})
           ),
         {:ok, by_model} <- fetch_repo_by_model(filters.include_by_model, base_params) do
      {:ok,
       %{
         entries: Enum.map(log_rows, &normalize_db_row/1),
         total_count: total_count,
         page: page,
         per_page: filters.per_page,
         total_pages: total_pages,
         summary: %{
           total_requests: total_count,
           total_tokens: to_int(Map.get(summary_row, :total_tokens, 0)),
           total_spend_usd: Float.round(to_float(Map.get(summary_row, :total_spend_usd, 0.0)), 8)
         },
         by_model: by_model
       }}
    end
  end

  defp fetch_repo_by_model(false, _params), do: {:ok, []}

  defp fetch_repo_by_model(true, params) do
    case SpendLogs.summarize_spend_by_model(params) do
      {:ok, rows} ->
        mapped =
          Enum.map(rows, fn row ->
            %{
              model: Map.get(row, :model_name),
              requests: to_int(Map.get(row, :requests, 0)),
              tokens: to_int(Map.get(row, :tokens, 0)),
              spend: Float.round(to_float(Map.get(row, :spend_usd, 0.0)), 8)
            }
          end)

        {:ok, mapped}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp query_ets(filters) do
    model_down = if filters.model, do: String.downcase(filters.model)

    matching =
      :ets.tab2list(@table)
      |> Enum.map(fn {_key, entry} -> entry end)
      |> Enum.filter(&matches_filters?(&1, filters, model_down))
      |> Enum.sort_by(
        fn entry -> {DateTime.to_unix(entry.inserted_at, :microsecond), entry.id} end,
        :desc
      )

    total_count = length(matching)
    total_pages = calc_total_pages(total_count, filters.per_page)
    page = min(filters.page, total_pages)
    offset = (page - 1) * filters.per_page
    entries = matching |> Enum.drop(offset) |> Enum.take(filters.per_page)

    summary =
      Enum.reduce(
        matching,
        %{total_requests: 0, total_tokens: 0, total_spend_usd: 0.0},
        fn entry, acc ->
          %{
            total_requests: acc.total_requests + 1,
            total_tokens: acc.total_tokens + entry.total_tokens,
            total_spend_usd: Float.round(acc.total_spend_usd + entry.spend_usd, 8)
          }
        end
      )

    by_model =
      if filters.include_by_model do
        matching
        |> Enum.group_by(& &1.model_name)
        |> Enum.map(fn {model, list} ->
          %{
            model: model,
            requests: length(list),
            tokens: Enum.reduce(list, 0, &(&1.total_tokens + &2)),
            spend: Float.round(Enum.reduce(list, 0.0, &(&1.spend_usd + &2)), 8)
          }
        end)
        |> Enum.sort_by(fn row -> {-row.spend, -row.requests, row.model} end)
      else
        []
      end

    %{
      entries: entries,
      total_count: total_count,
      page: page,
      per_page: filters.per_page,
      total_pages: total_pages,
      summary: summary,
      by_model: by_model
    }
  end

  defp matches_filters?(entry, filters, model_down) do
    matches_user?(entry, filters.user_filter) and
      matches_model?(entry, model_down) and
      matches_from?(entry, filters.from) and
      matches_to?(entry, filters.to)
  end

  defp matches_user?(_entry, :all), do: true
  defp matches_user?(entry, :unassigned), do: is_nil(entry[:user_id])
  defp matches_user?(entry, {:user, uuid, _bin}), do: entry[:user_id] == uuid

  defp matches_model?(_entry, nil), do: true

  defp matches_model?(entry, model_down) do
    entry
    |> Map.get(:model_name, "")
    |> to_string()
    |> String.downcase()
    |> String.contains?(model_down)
  end

  defp matches_from?(_entry, nil), do: true

  defp matches_from?(entry, from_dt) do
    DateTime.compare(entry.inserted_at, from_dt) != :lt
  end

  defp matches_to?(_entry, nil), do: true

  defp matches_to?(entry, to_dt) do
    DateTime.compare(entry.inserted_at, to_dt) != :gt
  end

  defp calc_total_pages(0, _per_page), do: 1
  defp calc_total_pages(total, per_page), do: div(total + per_page - 1, per_page)

  defp to_int(%Decimal{} = d), do: Decimal.to_integer(d)
  defp to_int(n) when is_integer(n), do: n
  defp to_int(_), do: 0

  defp to_float(%Decimal{} = d), do: Decimal.to_float(d)
  defp to_float(n) when is_number(n), do: n * 1.0
  defp to_float(_), do: 0.0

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
