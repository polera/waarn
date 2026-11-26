defmodule Warn.Budget do
  use GenServer

  alias Warn.Budget.Pricing
  alias Warn.SpendLogger

  @table :warn_budget_spend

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
         :ok <- check_team_cap(principal[:team_id]),
         :ok <- check_org_cap(principal[:organization_id]) do
      :ok
    end
  end

  def current_spend(scope_key) do
    case :ets.lookup(@table, scope_key) do
      [{_, total}] -> total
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

    spend_usd = Pricing.calculate_usd(provider_model, prompt_tokens, completion_tokens)

    if is_map(principal) and principal[:type] == :virtual_key do
      add_spend({:key, principal.id}, spend_usd)
      if principal[:team_id], do: add_spend({:team, principal.team_id}, spend_usd)
      if principal[:organization_id], do: add_spend({:org, principal.organization_id}, spend_usd)
    end

    Warn.RateLimit.record_tokens(principal, total_tokens)

    entry = %{
      id: Ecto.UUID.generate(),
      request_id: opts[:request_id] || Ecto.UUID.generate(),
      api_key_id: if(is_map(principal) and principal[:type] == :virtual_key, do: principal.id),
      team_id: if(is_map(principal), do: principal[:team_id]),
      user_id: if(is_map(principal), do: principal[:user_id]),
      model_name: model_name,
      provider: provider,
      prompt_tokens: prompt_tokens,
      completion_tokens: completion_tokens,
      total_tokens: total_tokens,
      spend_usd: spend_usd,
      latency_ms: latency_ms,
      status: status,
      inserted_at: DateTime.utc_now()
    }

    SpendLogger.log(entry)

    :telemetry.execute(
      [:warn, :budget, :recorded],
      %{total_tokens: total_tokens, spend_microusd: round(spend_usd * 1_000_000)},
      %{provider: provider, model: model_name}
    )

    entry
  end

  defp check_cap(_scope_key, nil), do: :ok

  defp check_cap(scope_key, max_budget) when is_number(max_budget) do
    if current_spend(scope_key) >= max_budget do
      {:error, :budget_exceeded}
    else
      :ok
    end
  end

  defp check_team_cap(nil), do: :ok

  defp check_team_cap(team_id) do
    case Warn.Auth.get_team(team_id) do
      nil -> :ok
      team -> check_cap({:team, team_id}, team.max_budget_usd)
    end
  end

  defp check_org_cap(nil), do: :ok

  defp check_org_cap(org_id) do
    case Warn.Auth.get_organization(org_id) do
      nil -> :ok
      org -> check_cap({:org, org_id}, org.max_budget_usd)
    end
  end

  defp add_spend(scope_key, amount) when amount > 0 do
    apply_remote_spend(scope_key, amount)
    Warn.Cluster.broadcast({:spend_add, scope_key, amount})
    :ok
  end

  defp add_spend(_scope_key, _amount), do: :ok

  def apply_remote_spend(scope_key, amount) when amount > 0 do
    prev = current_spend(scope_key)
    :ets.insert(@table, {scope_key, Float.round(prev + amount, 8)})
    :ok
  end

  def apply_remote_spend(_scope_key, _amount), do: :ok
end
