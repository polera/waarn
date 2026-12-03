defmodule Waarn.Budget do
  use GenServer

  require Logger

  alias Waarn.Budget.Pricing
  alias Waarn.Queries.SpendLogs
  alias Waarn.SpendLogger

  @table :waarn_budget_spend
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

    {:ok, %{}}
  end

  def reset do
    :ets.delete_all_objects(@table)
    :ok
  end

  def check_budget(nil), do: :ok
  def check_budget(%{type: :master}), do: :ok

  def check_budget(principal) do
    with :ok <- check_cap({:key, principal.id}, principal[:max_budget_usd]),
         :ok <- check_user_cap(principal[:user_id]),
         :ok <- check_team_cap(principal[:team_id]),
         :ok <- check_org_cap(principal[:organization_id]) do
      :ok
    end
  end

  def current_spend(scope_key) do
    case :ets.lookup(@table, scope_key) do
      [{_, micro}] when is_integer(micro) -> micro / @micro_scale
      [] -> 0.0
    end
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

    if is_map(principal) and principal[:type] == :virtual_key do
      add_spend({:key, principal.id}, spend_usd)
      if principal[:user_id], do: add_spend({:user, principal.user_id}, spend_usd)
      if principal[:team_id], do: add_spend({:team, principal.team_id}, spend_usd)
      if principal[:organization_id], do: add_spend({:org, principal.organization_id}, spend_usd)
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

  defp hydrate_scope(query_fun, id_col, scope_tag) do
    case query_fun.([]) do
      {:ok, rows} ->
        Enum.each(rows, fn row ->
          with {:ok, uuid} <- load_uuid(Map.get(row, id_col)),
               micro when micro > 0 <- to_micro(Map.get(row, :total_spend_usd)) do
            :ets.insert(@table, {{scope_tag, uuid}, micro})
          end
        end)

      {:error, reason} ->
        Logger.error("budget hydration failed for #{scope_tag}: #{inspect(reason)}")
    end
  end

  defp load_uuid(<<_::128>> = bin), do: Ecto.UUID.load(bin)
  defp load_uuid(str) when is_binary(str), do: {:ok, str}
  defp load_uuid(_), do: :error

  defp to_micro(%Decimal{} = d), do: d |> Decimal.to_float() |> to_micro()
  defp to_micro(val) when is_number(val) and val > 0, do: max(round(val * @micro_scale), 1)
  defp to_micro(_), do: 0

  defp check_cap(_scope_key, nil), do: :ok

  defp check_cap(scope_key, max_budget) when is_number(max_budget) do
    if current_spend(scope_key) >= max_budget do
      {:error, :budget_exceeded}
    else
      :ok
    end
  end

  defp check_user_cap(nil), do: :ok

  defp check_user_cap(user_id) do
    case Waarn.Auth.get_user(user_id) do
      nil -> :ok
      user -> check_cap({:user, user_id}, user.max_budget_usd)
    end
  end

  defp check_team_cap(nil), do: :ok

  defp check_team_cap(team_id) do
    case Waarn.Auth.get_team(team_id) do
      nil -> :ok
      team -> check_cap({:team, team_id}, team.max_budget_usd)
    end
  end

  defp check_org_cap(nil), do: :ok

  defp check_org_cap(org_id) do
    case Waarn.Auth.get_organization(org_id) do
      nil -> :ok
      org -> check_cap({:org, org_id}, org.max_budget_usd)
    end
  end

  defp add_spend(scope_key, amount) when is_number(amount) and amount > 0 do
    apply_remote_spend(scope_key, amount)
    Waarn.Cluster.broadcast({:spend_add, scope_key, amount})
    :ok
  end

  defp add_spend(_scope_key, _amount), do: :ok

  def apply_remote_spend(scope_key, amount) when is_number(amount) and amount > 0 do
    micro = max(round(amount * @micro_scale), 1)
    :ets.update_counter(@table, scope_key, {2, micro}, {scope_key, 0})
    :ok
  end

  def apply_remote_spend(_scope_key, _amount), do: :ok
end
