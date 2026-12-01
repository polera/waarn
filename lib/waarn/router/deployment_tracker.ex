defmodule Waarn.Router.DeploymentTracker do
  use GenServer

  @table :waarn_deployment_tracker
  @alpha 0.3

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

  def record_success(deployment_id, latency_ms) do
    prev_ewma = latency(deployment_id)

    new_ewma =
      if prev_ewma == 0.0 do
        latency_ms * 1.0
      else
        @alpha * latency_ms + (1.0 - @alpha) * prev_ewma
      end

    :ets.insert(
      @table,
      {{:stats, deployment_id}, %{ewma_ms: new_ewma, failures: 0, cooldown_until: nil}}
    )

    :ok
  end

  def record_failure(deployment_id, failure_threshold, cooldown_time_ms) do
    apply_remote_failure(deployment_id, failure_threshold, cooldown_time_ms)

    Waarn.Cluster.broadcast(
      {:deployment_failure, deployment_id, failure_threshold, cooldown_time_ms}
    )

    :ok
  end

  def apply_remote_failure(deployment_id, failure_threshold, cooldown_time_ms) do
    current =
      case :ets.lookup(@table, {:stats, deployment_id}) do
        [{_, stats}] -> stats
        [] -> %{ewma_ms: 0.0, failures: 0, cooldown_until: nil}
      end

    failures = current.failures + 1

    cooldown_until =
      if failures >= failure_threshold do
        System.monotonic_time(:millisecond) + cooldown_time_ms
      else
        current.cooldown_until
      end

    :ets.insert(
      @table,
      {{:stats, deployment_id}, %{current | failures: failures, cooldown_until: cooldown_until}}
    )

    :ok
  end

  def in_cooldown?(deployment_id) do
    case :ets.lookup(@table, {:stats, deployment_id}) do
      [{_, %{cooldown_until: until}}] when is_integer(until) ->
        System.monotonic_time(:millisecond) < until

      _ ->
        false
    end
  end

  def latency(deployment_id) do
    case :ets.lookup(@table, {:stats, deployment_id}) do
      [{_, %{ewma_ms: ewma}}] -> ewma
      _ -> 0.0
    end
  end

  def next_rr_index(model_name) do
    :ets.update_counter(@table, {:rr, model_name}, {2, 1}, {{:rr, model_name}, -1})
  end

  def reset do
    :ets.delete_all_objects(@table)
    :ok
  end

  def clear_cooldown(deployment_id) do
    apply_remote_clear(deployment_id)
    Waarn.Cluster.broadcast({:deployment_clear_cooldown, deployment_id})
    :ok
  end

  def apply_remote_clear(deployment_id) do
    case :ets.lookup(@table, {:stats, deployment_id}) do
      [{_, stats}] ->
        :ets.insert(
          @table,
          {{:stats, deployment_id}, %{stats | failures: 0, cooldown_until: nil}}
        )

      [] ->
        :ok
    end

    :ok
  end
end
