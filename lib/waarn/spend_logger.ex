defmodule Waarn.SpendLogger do
  use GenServer

  require Logger

  alias Waarn.Auth
  alias Waarn.Queries.SpendLogs

  @table :waarn_spend_logs_buffer
  @flush_interval_ms 2_000
  @max_recent_logs 500
  @max_pending_logs 10_000
  @batch_size 500
  @insert_columns [
    :id,
    :request_id,
    :api_key_id,
    :team_id,
    :organization_id,
    :user_id,
    :model_name,
    :provider,
    :agent_harness,
    :agent_version,
    :prompt_tokens,
    :completion_tokens,
    :total_tokens,
    :spend_usd,
    :latency_ms,
    :status,
    :error_detail,
    :inserted_at
  ]

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    :ets.new(@table, [:named_table, :public, :ordered_set, read_concurrency: true])
    schedule_flush()
    {:ok, %{pending: [], pending_count: 0}, {:continue, :hydrate}}
  end

  @impl true
  def handle_continue(:hydrate, state) do
    hydrate_from_repo()
    {:noreply, state}
  end

  def log(entry) when is_map(entry) do
    entry =
      %{agent_harness: nil, agent_version: nil, error_detail: nil}
      |> Map.merge(entry)
      |> Map.merge(resolve_attribution(entry))

    seq = System.unique_integer([:monotonic, :positive])
    :ets.insert(@table, {seq, entry})
    GenServer.cast(__MODULE__, {:enqueue, entry})
    Phoenix.PubSub.broadcast(Waarn.PubSub, topic(nil), {:spend_logged, entry})

    if entry.organization_id do
      Phoenix.PubSub.broadcast(Waarn.PubSub, topic(entry.organization_id), {:spend_logged, entry})
    end

    :ok
  end

  def topic(nil), do: "waarn:spend"
  def topic(org_id) when is_binary(org_id), do: "waarn:spend:#{org_id}"

  defp resolve_attribution(entry) do
    key =
      case entry do
        %{organization_id: _trusted_org} -> %{}
        %{api_key_id: id} when is_binary(id) -> existing_key(id)
        _ -> %{}
      end

    team = Auth.get_team(Map.get(entry, :team_id) || key[:team_id])
    user = Auth.get_user(Map.get(entry, :user_id) || key[:user_id])

    organization_id =
      [
        Map.get(entry, :organization_id, key[:organization_id]),
        team && team.organization_id,
        user && Auth.user_organization_id(user)
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
      |> case do
        [org_id] -> org_id
        _ -> nil
      end

    %{
      organization_id: organization_id,
      team_id: recorded_team_id(entry, team, user, organization_id)
    }
  end

  defp recorded_team_id(%{team_id: team_id}, _team, _user, _org_id) when is_binary(team_id),
    do: team_id

  defp recorded_team_id(_entry, %{id: team_id}, _user, _org_id), do: team_id

  defp recorded_team_id(_entry, nil, %{team_id: team_id}, org_id) when is_binary(team_id) do
    case Auth.get_team(team_id) do
      %{organization_id: ^org_id} -> team_id
      _ -> nil
    end
  end

  defp recorded_team_id(_entry, _team, _user, _org_id), do: nil

  defp existing_key(id) do
    case Auth.get_key_info(id) do
      {:ok, %{id: ^id} = key} -> key
      _ -> %{}
    end
  end

  def list_recent(limit \\ 50) when is_integer(limit) and limit >= 0 do
    take_recent_from_ets(:ets.last(@table), limit, [])
  end

  defp take_recent_from_ets(_key, 0, acc), do: Enum.reverse(acc)
  defp take_recent_from_ets(:"$end_of_table", _remaining, acc), do: Enum.reverse(acc)

  defp take_recent_from_ets(key, remaining, acc) do
    next_acc =
      case :ets.lookup(@table, key) do
        [{^key, entry}] -> [entry | acc]
        _ -> acc
      end

    take_recent_from_ets(:ets.prev(@table, key), remaining - 1, next_acc)
  end

  defp reduce_ets_entries(acc, fun) do
    do_reduce_ets(:ets.select(@table, [{{:_, :"$1"}, [], [:"$1"]}], 100), acc, fun)
  end

  defp do_reduce_ets(:"$end_of_table", acc, _fun), do: acc

  defp do_reduce_ets({entries, continuation}, acc, fun) do
    next_acc = Enum.reduce(entries, acc, fun)
    do_reduce_ets(:ets.select(continuation), next_acc, fun)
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

    if filters.scope == :none or filters.user_filter == :none or filters.team_filter == :none do
      empty_query_result(filters.per_page)
    else
      if Process.whereis(Waarn.Repo) != nil do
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

  def daily_by_user(users, from, to, opts \\ []) do
    scope = normalize_scope(Keyword.get(opts, :scope, :all))

    if scope == :none or map_size(users) == 0,
      do: {:ok, []},
      else: fetch_daily_by_user(users, from, to, scope)
  end

  defp fetch_daily_by_user(users, from, to, scope) do
    result =
      if Process.whereis(Waarn.Repo) do
        SpendLogs.summarize_daily_by_user(
          user_ids: Enum.map(Map.keys(users), &Ecto.UUID.dump!/1),
          organization_id: organization_param(scope),
          from_date: from,
          to_date: to
        )
      else
        {:ok, daily_by_user_ets(users, from, to, scope)}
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

  defp daily_by_user_ets(users, from, to, scope) do
    reduce_ets_entries(%{}, fn entry, rows ->
      date =
        entry.inserted_at
        |> DateTime.to_unix(:microsecond)
        |> DateTime.from_unix!(:microsecond)
        |> DateTime.to_date()

      if matches_scope?(entry, scope) and Map.has_key?(users, entry[:user_id]) and
           Date.compare(date, from) != :lt and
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

      {k, <<_::128>> = bin} when k in [:id, :api_key_id, :team_id, :organization_id, :user_id] ->
        {k, Ecto.UUID.load!(bin)}

      {k, %NaiveDateTime{} = ndt} ->
        {k, DateTime.from_naive!(ndt, "Etc/UTC")}

      {k, v} ->
        {k, v}
    end)
  end

  @impl true
  def handle_cast({:enqueue, entry}, %{pending_count: count} = state) do
    trim_recent()

    if count >= @max_pending_logs do
      :telemetry.execute([:waarn, :spend_logger, :dropped], %{count: 1}, %{})
      Logger.warning("spend_logs pending buffer full (#{@max_pending_logs}); dropping entry")
      {:noreply, state}
    else
      {:noreply, %{state | pending: [entry | state.pending], pending_count: count + 1}}
    end
  end

  @impl true
  def handle_call(:reset, _from, _state) do
    :ets.delete_all_objects(@table)
    {:reply, :ok, %{pending: [], pending_count: 0}}
  end

  @impl true
  def handle_call(:flush_now, _from, %{pending: []} = state) do
    {:reply, :ok, state}
  end

  @impl true
  def handle_call(:flush_now, _from, %{pending: pending} = state) do
    remaining = flush_entries(pending)
    {:reply, :ok, %{state | pending: remaining, pending_count: length(remaining)}}
  end

  @impl true
  def handle_info(:flush, %{pending: []} = state) do
    schedule_flush()
    {:noreply, state}
  end

  @impl true
  def handle_info(:flush, %{pending: pending} = state) do
    remaining = flush_entries(pending)
    schedule_flush()
    {:noreply, %{state | pending: remaining, pending_count: length(remaining)}}
  end

  defp flush_entries(pending) do
    if Process.whereis(Waarn.Repo) != nil do
      pending
      |> Enum.reverse()
      |> Enum.chunk_every(@batch_size)
      |> Enum.flat_map(&insert_batch/1)
      |> Enum.take(@max_pending_logs)
      |> Enum.reverse()
    else
      []
    end
  end

  defp insert_batch(entries) do
    rows = Enum.map(entries, &prepare_row/1)

    try do
      Waarn.Repo.insert_all("spend_logs", rows, on_conflict: :nothing)
      []
    rescue
      err ->
        Logger.error("spend_logs batch flush failed: #{Exception.message(err)}")
        entries
    end
  end

  defp prepare_row(entry) do
    entry
    |> dump_uuids()
    |> Map.take(@insert_columns)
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
      scope: normalize_scope(Map.get(map, :scope, :all)),
      user_filter: parse_user_filter(Map.get(map, :user_id)),
      team_filter: parse_team_filter(Map.get(map, :team_id)),
      group_by: normalize_group_by(Map.get(map, :group_by)),
      model: model,
      from: normalize_datetime(Map.get(map, :from)),
      to: normalize_datetime(Map.get(map, :to)),
      page: page,
      per_page: per_page,
      include_by_model: Map.get(map, :include_by_model, false) == true,
      include_by_agent: Map.get(map, :include_by_agent, false) == true
    }
  end

  defp normalize_scope(:all), do: :all

  defp normalize_scope({:organization, id}) do
    case Ecto.UUID.dump(id) do
      {:ok, bin} -> {:organization, Ecto.UUID.load!(bin), bin}
      :error -> :none
    end
  end

  defp normalize_scope(_), do: :none

  defp organization_param(:all), do: nil
  defp organization_param({:organization, _id, bin}), do: bin

  defp matches_scope?(_entry, :all), do: true
  defp matches_scope?(entry, {:organization, id, _bin}), do: entry[:organization_id] == id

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

  defp parse_team_filter(nil), do: :all
  defp parse_team_filter(""), do: :all

  defp parse_team_filter(val) when is_binary(val) do
    case Ecto.UUID.dump(String.trim(val)) do
      {:ok, bin} -> {:team, Ecto.UUID.load!(bin), bin}
      :error -> :none
    end
  end

  defp parse_team_filter(_), do: :none

  defp normalize_group_by(group_by) when group_by in [:user, :team], do: group_by
  defp normalize_group_by("user"), do: :user
  defp normalize_group_by("team"), do: :team
  defp normalize_group_by(_), do: nil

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
      by_model: [],
      by_agent: [],
      breakdown: []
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
      organization_id: organization_param(filters.scope),
      team_id: team_param(filters.team_filter),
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
         {:ok, by_model} <-
           fetch_breakdown(
             filters.include_by_model,
             base_params,
             &SpendLogs.summarize_spend_by_model/1,
             :model_name,
             :model
           ),
         {:ok, by_agent} <-
           fetch_breakdown(
             filters.include_by_agent,
             base_params,
             &SpendLogs.summarize_spend_by_agent/1,
             :agent,
             :agent
           ),
         {:ok, breakdown} <- fetch_group_breakdown(filters.group_by, base_params) do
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
         by_model: by_model,
         by_agent: by_agent,
         breakdown: breakdown
       }}
    end
  end

  defp team_param(:all), do: nil
  defp team_param({:team, _id, bin}), do: bin

  defp fetch_group_breakdown(nil, _params), do: {:ok, []}

  defp fetch_group_breakdown(group_by, params) do
    query =
      case group_by do
        :user -> &SpendLogs.summarize_spend_by_user/1
        :team -> &SpendLogs.summarize_spend_by_team/1
      end

    with {:ok, rows} <- query.(params) do
      {:ok,
       rows
       |> Enum.map(fn row ->
         row = normalize_db_row(row)

         %{
           id: row.id,
           requests: to_int(row.requests),
           tokens: to_int(row.tokens),
           spend: Float.round(to_float(row.spend_usd), 8)
         }
       end)
       |> sort_group_breakdown()}
    end
  end

  defp sort_group_breakdown(rows) do
    Enum.sort_by(rows, &{-&1.spend, -&1.requests, is_nil(&1.id), &1.id})
  end

  defp fetch_breakdown(false, _params, _query, _column, _key), do: {:ok, []}

  defp fetch_breakdown(true, params, query, column, key) do
    case query.(params) do
      {:ok, rows} ->
        mapped =
          Enum.map(rows, fn row ->
            %{
              key => Map.get(row, column),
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
      reduce_ets_entries([], fn entry, acc ->
        if matches_filters?(entry, filters, model_down), do: [entry | acc], else: acc
      end)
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

    by_model = breakdown(filters.include_by_model, matching, :model, & &1.model_name)
    by_agent = breakdown(filters.include_by_agent, matching, :agent, &agent_name/1)

    group_breakdown =
      case filters.group_by do
        nil -> []
        :user -> matching |> breakdown_rows(:id, & &1[:user_id]) |> sort_group_breakdown()
        :team -> matching |> breakdown_rows(:id, & &1[:team_id]) |> sort_group_breakdown()
      end

    %{
      entries: entries,
      total_count: total_count,
      page: page,
      per_page: filters.per_page,
      total_pages: total_pages,
      summary: summary,
      by_model: by_model,
      by_agent: by_agent,
      breakdown: group_breakdown
    }
  end

  defp breakdown(false, _entries, _key, _group), do: []

  defp breakdown(true, entries, key, group) do
    entries
    |> breakdown_rows(key, group)
    |> Enum.sort_by(fn row -> {-row.spend, -row.requests, row[key]} end)
  end

  defp breakdown_rows(entries, key, group) do
    entries
    |> Enum.group_by(group)
    |> Enum.map(fn {name, list} ->
      %{
        key => name,
        requests: length(list),
        tokens: Enum.reduce(list, 0, &(&1.total_tokens + &2)),
        spend: Float.round(Enum.reduce(list, 0.0, &(&1.spend_usd + &2)), 8)
      }
    end)
  end

  defp agent_name(%{agent_harness: agent} = entry) when is_binary(agent) do
    case String.trim(agent, " ") do
      "" ->
        nil

      name ->
        version = String.trim(entry[:agent_version] || "", " ")
        if version == "", do: name, else: "#{name} #{version}"
    end
  end

  defp agent_name(_), do: nil

  defp matches_filters?(entry, filters, model_down) do
    matches_scope?(entry, filters.scope) and
      matches_team?(entry, filters.team_filter) and
      matches_user?(entry, filters.user_filter) and
      matches_model?(entry, model_down) and
      matches_from?(entry, filters.from) and
      matches_to?(entry, filters.to)
  end

  defp matches_team?(_entry, :all), do: true
  defp matches_team?(entry, {:team, uuid, _bin}), do: entry[:team_id] == uuid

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
    case :ets.info(@table, :size) do
      size when is_integer(size) and size > @max_recent_logs ->
        first = :ets.first(@table)

        if first != :"$end_of_table" do
          :ets.delete(@table, first)
          trim_recent()
        end

      _ ->
        :ok
    end
  end

  defp schedule_flush do
    Process.send_after(self(), :flush, @flush_interval_ms)
  end

  defp dump_uuids(map) do
    Enum.reduce([:id, :api_key_id, :team_id, :organization_id, :user_id], map, fn field, acc ->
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
