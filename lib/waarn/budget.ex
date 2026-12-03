defmodule Waarn.Budget do
  use GenServer

  require Logger

  alias Waarn.Budget.Pricing
  alias Waarn.Queries.SpendLogs
  alias Waarn.SpendLogger

  @table :waarn_budget_spend
  @valkey_prefix "waarn:budget:spend:"
  @micro_scale 1_000_000

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    :ets.new(@table, [
      :named_table,
      :public,
      :set,
      read_concurrency: true,
      write_concurrency: true
    ])

    {:ok, %{}, {:continue, :hydrate}}
  end

  @impl true
  def handle_continue(:hydrate, state) do
    hydrate_from_repo()
    {:noreply, state}
  end

  def reset do
    ets_keys =
      @table
      |> :ets.tab2list()
      |> Enum.map(&elem(&1, 0))

    :ets.delete_all_objects(@table)
    clear_valkey(ets_keys)
    :ok
  end

  def check_budget(nil), do: :ok
  def check_budget(%{type: :master}), do: :ok

  def check_budget(principal) do
    principal
    |> principal_scopes()
    |> Enum.reduce_while(:ok, fn {scope_key, max_budget}, :ok ->
      case check_cap(scope_key, max_budget) do
        :ok -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  def reserve_budget(principal, estimated_usd \\ 0.0)
  def reserve_budget(nil, _estimated_usd), do: {:ok, nil}
  def reserve_budget(%{type: :master}, _estimated_usd), do: {:ok, nil}

  def reserve_budget(principal, estimated_usd) do
    scopes = principal_scopes(principal)
    reserve_micro = to_micro(estimated_usd)

    if reserve_micro == 0 do
      with :ok <- check_budget(principal) do
        {:ok,
         %{
           principal: principal,
           scopes: Enum.map(scopes, &elem(&1, 0)),
           reserved_micro: 0
         }}
      end
    else
      case reserve_scopes(scopes, reserve_micro) do
        {:ok, reserved_scopes} ->
          ordered_scopes = Enum.reverse(reserved_scopes)
          reserve_usd = reserve_micro / @micro_scale

          Enum.each(ordered_scopes, fn scope_key ->
            Waarn.Cluster.broadcast({:spend_add, scope_key, reserve_usd})
          end)

          {:ok,
           %{
             principal: principal,
             scopes: ordered_scopes,
             reserved_micro: reserve_micro
           }}

        {:error, :budget_exceeded} = error ->
          error
      end
    end
  end

  def settle_reservation(nil, _actual_spend_usd), do: :ok

  def settle_reservation(%{scopes: scopes, reserved_micro: reserved_micro}, actual_spend_usd)
      when is_list(scopes) and is_integer(reserved_micro) do
    actual_micro = to_micro(actual_spend_usd)
    delta_micro = actual_micro - reserved_micro

    if delta_micro != 0 do
      delta_usd = delta_micro / @micro_scale

      Enum.each(scopes, fn scope_key ->
        increment_micro(scope_key, delta_micro)
        Waarn.Cluster.broadcast({:spend_add, scope_key, delta_usd})
      end)
    end

    :ok
  end

  def release_reservation(reservation), do: settle_reservation(reservation, 0.0)

  def get_spend(scope_key), do: current_spend(scope_key)

  def current_spend(scope_key) do
    resolved_key = effective_scope_key(scope_key)
    read_micro(resolved_key) / @micro_scale
  end

  def record_request(opts) do
    principal = opts[:principal]
    model_name = opts[:model_name] || "unknown"
    provider_model = opts[:provider_model] || model_name
    provider = to_string(opts[:provider] || "unknown")
    prompt_tokens = opts[:prompt_tokens] || 0
    completion_tokens = opts[:completion_tokens] || 0
    total_tokens = opts[:total_tokens] || prompt_tokens + completion_tokens
    latency_ms = opts[:latency_ms] || 0
    status = to_string(opts[:status] || "ok")

    spend_usd =
      case opts[:cost_usd] do
        cost when is_number(cost) and cost >= 0 ->
          Float.round(cost * 1.0, 8)

        _ ->
          Pricing.calculate_usd(provider_model, prompt_tokens, completion_tokens)
      end

    case opts[:reservation] do
      %{scopes: _, reserved_micro: _} = reservation ->
        settle_reservation(reservation, spend_usd)

      _ ->
        if is_map(principal) and principal[:type] == :virtual_key do
          add_spend({:key, principal.id}, spend_usd)
          if principal[:user_id], do: add_spend({:user, principal.user_id}, spend_usd)
          if principal[:team_id], do: add_spend({:team, principal.team_id}, spend_usd)

          if principal[:organization_id],
            do: add_spend({:org, principal.organization_id}, spend_usd)
        end
    end

    Waarn.RateLimit.record_tokens(principal, total_tokens)

    entry = %{
      id: Ecto.UUID.generate(),
      request_id: opts[:request_id] || Ecto.UUID.generate(),
      api_key_id: if(is_map(principal) and principal[:type] == :virtual_key, do: principal.id),
      team_id: if(is_map(principal), do: principal[:team_id]),
      user_id: if(is_map(principal), do: principal[:user_id]),
      model_name: model_name,
      provider: provider,
      agent_harness: opts[:agent_harness],
      agent_version: opts[:agent_version],
      prompt_tokens: prompt_tokens,
      completion_tokens: completion_tokens,
      total_tokens: total_tokens,
      spend_usd: spend_usd,
      latency_ms: latency_ms,
      status: status,
      error_detail: opts[:error_detail],
      inserted_at: DateTime.utc_now()
    }

    SpendLogger.log(Map.put(entry, :organization_id, principal && principal[:organization_id]))

    :telemetry.execute(
      [:waarn, :budget, :recorded],
      %{total_tokens: total_tokens, spend_microusd: round(spend_usd * @micro_scale)},
      %{provider: provider, model: model_name}
    )

    entry
  end

  def hydrate_from_repo do
    if Process.whereis(Waarn.Repo) != nil do
      hydrate_scope(&SpendLogs.sum_spend_all_keys/1, :api_key_id, :key)
      hydrate_scope(&SpendLogs.sum_spend_all_teams/1, :team_id, :team)
      hydrate_scope(&SpendLogs.sum_spend_all_users/1, :user_id, :user)
      hydrate_scope(&SpendLogs.sum_spend_all_orgs/1, :organization_id, :org)
    end

    :ok
  end

  def apply_remote_spend(scope_key, amount) when is_number(amount) and amount > 0 do
    resolved_key = effective_scope_key(scope_key)
    update_ets_micro(resolved_key, to_micro(amount))
    :ok
  end

  def apply_remote_spend(scope_key, amount) when is_number(amount) and amount < 0 do
    resolved_key = effective_scope_key(scope_key)
    update_ets_micro(resolved_key, -to_micro(abs(amount)))
    :ok
  end

  def apply_remote_spend(_scope_key, _amount), do: :ok

  defp hydrate_scope(query_fun, id_col, scope_tag) do
    case query_fun.([]) do
      {:ok, rows} ->
        Enum.each(rows, fn row ->
          with {:ok, uuid} <- load_uuid(Map.get(row, id_col)),
               micro when micro > 0 <- to_micro(Map.get(row, :total_spend_usd)) do
            resolved_key = effective_scope_key({scope_tag, uuid})
            sync_hydrated_micro(resolved_key, micro)
          end
        end)

      {:error, reason} ->
        Logger.error("budget hydration failed for #{scope_tag}: #{inspect(reason)}")
    end
  end

  defp sync_hydrated_micro(resolved_key, micro) do
    :ets.insert(@table, {resolved_key, micro})

    case valkey_conn() do
      nil ->
        :ok

      conn ->
        key = valkey_key(resolved_key)

        case Redix.command(conn, ["GET", key]) do
          {:ok, nil} ->
            _ = Redix.command(conn, ["SET", key, micro])
            :ok

          {:ok, val} ->
            case parse_valkey_micro(val) do
              {:ok, existing} when existing >= micro ->
                :ets.insert(@table, {resolved_key, existing})
                :ok

              _ ->
                _ = Redix.command(conn, ["SET", key, micro])
                :ok
            end

          _ ->
            :ok
        end
    end
  end

  defp principal_scopes(principal) do
    [{{:key, principal.id}, principal[:max_budget_usd]}]
    |> maybe_add_user_scope(principal[:user_id])
    |> maybe_add_team_scope(principal[:team_id])
    |> maybe_add_org_scope(principal[:organization_id])
  end

  defp maybe_add_user_scope(scopes, nil), do: scopes

  defp maybe_add_user_scope(scopes, user_id) do
    cap =
      case lookup_user(user_id) do
        nil -> nil
        user -> user.max_budget_usd
      end

    scopes ++ [{{:user, user_id}, cap}]
  end

  defp maybe_add_team_scope(scopes, nil), do: scopes

  defp maybe_add_team_scope(scopes, team_id) do
    cap =
      case lookup_team(team_id) do
        nil -> nil
        team -> team.max_budget_usd
      end

    scopes ++ [{{:team, team_id}, cap}]
  end

  defp maybe_add_org_scope(scopes, nil), do: scopes

  defp maybe_add_org_scope(scopes, org_id) do
    case lookup_org(org_id) do
      nil -> scopes ++ [{{:org, org_id}, nil}]
      org -> scopes ++ [{org_scope_key(org), org.max_budget_usd}]
    end
  end

  defp org_scope_key(%{id: org_id, budget_reset_at: %DateTime{} = reset_at}) do
    if DateTime.compare(reset_at, DateTime.utc_now()) != :gt do
      {:org, org_id, DateTime.to_unix(reset_at, :microsecond)}
    else
      {:org, org_id}
    end
  end

  defp org_scope_key(%{id: org_id}), do: {:org, org_id}

  defp effective_scope_key({:org, org_id} = scope_key) do
    case lookup_org(org_id) do
      nil -> scope_key
      org -> org_scope_key(org)
    end
  end

  defp effective_scope_key(scope_key), do: scope_key

  defp lookup_user(user_id) do
    if Process.whereis(Waarn.Auth) != nil, do: Waarn.Auth.get_user(user_id), else: nil
  end

  defp lookup_team(team_id) do
    if Process.whereis(Waarn.Auth) != nil, do: Waarn.Auth.get_team(team_id), else: nil
  end

  defp lookup_org(org_id) do
    if Process.whereis(Waarn.Auth) != nil, do: Waarn.Auth.get_organization(org_id), else: nil
  end

  defp check_cap(_scope_key, nil), do: :ok

  defp check_cap(scope_key, max_budget) when is_number(max_budget) do
    if read_micro(scope_key) >= max_budget_to_micro(max_budget) do
      {:error, :budget_exceeded}
    else
      :ok
    end
  end

  defp reserve_scopes(scopes, reserve_micro) do
    Enum.reduce_while(scopes, {:ok, []}, fn {scope_key, max_budget}, {:ok, applied} ->
      new_total = increment_micro(scope_key, reserve_micro)

      if exceeded_reservation?(new_total, max_budget) do
        rollback_scopes([scope_key | applied], reserve_micro)
        {:halt, {:error, :budget_exceeded}}
      else
        {:cont, {:ok, [scope_key | applied]}}
      end
    end)
  end

  defp exceeded_reservation?(_new_total, nil), do: false

  defp exceeded_reservation?(new_total, max_budget) when is_number(max_budget) do
    new_total > max_budget_to_micro(max_budget)
  end

  defp rollback_scopes(scope_keys, reserve_micro) do
    Enum.each(scope_keys, fn scope_key ->
      increment_micro(scope_key, -reserve_micro)
    end)
  end

  defp add_spend(scope_key, amount) when is_number(amount) and amount > 0 do
    resolved_key = effective_scope_key(scope_key)
    micro = to_micro(amount)
    increment_micro(resolved_key, micro)
    Waarn.Cluster.broadcast({:spend_add, resolved_key, micro / @micro_scale})
    :ok
  end

  defp add_spend(_scope_key, _amount), do: :ok

  defp read_micro(resolved_key) do
    case valkey_conn() do
      nil ->
        read_ets_micro(resolved_key)

      conn ->
        case Redix.command(conn, ["GET", valkey_key(resolved_key)]) do
          {:ok, nil} ->
            0

          {:ok, val} ->
            case parse_valkey_micro(val) do
              {:ok, micro} ->
                :ets.insert(@table, {resolved_key, micro})
                micro

              :error ->
                read_ets_micro(resolved_key)
            end

          _ ->
            read_ets_micro(resolved_key)
        end
    end
  end

  defp increment_micro(resolved_key, micro) when is_integer(micro) and micro != 0 do
    case valkey_conn() do
      nil ->
        update_ets_micro(resolved_key, micro)

      conn ->
        key = valkey_key(resolved_key)

        case Redix.command(conn, ["INCRBY", key, micro]) do
          {:ok, total} when is_integer(total) ->
            clamped = clamp_non_negative(conn, key, total)
            :ets.insert(@table, {resolved_key, clamped})
            clamped

          _ ->
            update_ets_micro(resolved_key, micro)
        end
    end
  end

  defp increment_micro(resolved_key, 0), do: read_micro(resolved_key)

  defp clamp_non_negative(_conn, _key, total) when total >= 0, do: total

  defp clamp_non_negative(conn, key, _total) do
    _ = Redix.command(conn, ["SET", key, 0])
    0
  end

  defp read_ets_micro(resolved_key) do
    case :ets.lookup(@table, resolved_key) do
      [{_, micro}] when is_integer(micro) -> micro
      [] -> 0
    end
  end

  defp update_ets_micro(resolved_key, micro) when micro > 0 do
    :ets.update_counter(@table, resolved_key, {2, micro}, {resolved_key, 0})
  end

  defp update_ets_micro(resolved_key, micro) when micro < 0 do
    :ets.update_counter(@table, resolved_key, {2, micro, 0, 0}, {resolved_key, 0})
  end

  defp update_ets_micro(resolved_key, 0), do: read_ets_micro(resolved_key)

  defp clear_valkey(ets_keys) do
    case valkey_conn() do
      nil ->
        :ok

      conn ->
        case scan_valkey_keys(conn, "0", []) do
          {:ok, keys} ->
            delete_valkey_keys(conn, keys)

          :error ->
            delete_valkey_keys(conn, Enum.map(ets_keys, &valkey_key/1))
        end
    end
  end

  defp delete_valkey_keys(_conn, []), do: :ok

  defp delete_valkey_keys(conn, keys) do
    keys
    |> Enum.chunk_every(500)
    |> Enum.each(fn chunk -> _ = Redix.command(conn, ["DEL" | chunk]) end)

    :ok
  end

  defp scan_valkey_keys(conn, cursor, acc) do
    case Redix.command(conn, ["SCAN", cursor, "MATCH", "#{@valkey_prefix}*", "COUNT", "500"]) do
      {:ok, ["0", keys]} when is_list(keys) ->
        {:ok, acc ++ keys}

      {:ok, [next_cursor, keys]} when is_binary(next_cursor) and is_list(keys) ->
        scan_valkey_keys(conn, next_cursor, acc ++ keys)

      _ ->
        :error
    end
  end

  defp valkey_conn do
    Process.whereis(Waarn.Valkey)
  end

  defp valkey_key({:org, id, reset_us}), do: "#{@valkey_prefix}org:#{id}:reset:#{reset_us}"
  defp valkey_key({scope_tag, id}), do: "#{@valkey_prefix}#{scope_tag}:#{id}"

  defp parse_valkey_micro(val) when is_integer(val), do: {:ok, val}

  defp parse_valkey_micro(val) when is_binary(val) do
    case Integer.parse(val) do
      {micro, ""} -> {:ok, micro}
      _ -> :error
    end
  end

  defp parse_valkey_micro(_), do: :error

  defp load_uuid(<<_::128>> = bin), do: Ecto.UUID.load(bin)
  defp load_uuid(str) when is_binary(str), do: {:ok, str}
  defp load_uuid(_), do: :error

  defp to_micro(%Decimal{} = d), do: d |> Decimal.to_float() |> to_micro()
  defp to_micro(val) when is_number(val) and val > 0, do: max(round(val * @micro_scale), 1)
  defp to_micro(_), do: 0

  defp max_budget_to_micro(val) when is_number(val) and val > 0,
    do: max(round(val * @micro_scale), 1)

  defp max_budget_to_micro(_), do: 0
end
