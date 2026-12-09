defmodule Waarn.Cluster do
  use GenServer

  alias Waarn.{Auth, Budget, Cache, Config, Credentials, StateSync}
  alias Waarn.Router.DeploymentTracker

  @topic "waarn:cluster"
  @ui_topic "waarn:cluster_ui"

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    Phoenix.PubSub.subscribe(Waarn.PubSub, @topic)
    :net_kernel.monitor_nodes(true)
    {:ok, %{}}
  end

  def nodes do
    [Node.self() | Node.list()]
  end

  def broadcast(event) do
    event =
      cond do
        Waarn.KeySync.enabled?() and key_event?(event) ->
          Waarn.KeySync.changed()
          :key_changed

        StateSync.enabled?() and durable_event?(event) ->
          StateSync.changed()
          :state_changed

        true ->
          event
      end

    if Process.whereis(Waarn.PubSub) != nil do
      Phoenix.PubSub.broadcast(Waarn.PubSub, @topic, {:cluster_event, Node.self(), event})
    end

    :ok
  end

  @impl true
  def handle_info({:cluster_event, origin, _event}, state) when origin == node() do
    {:noreply, state}
  end

  @impl true
  def handle_info({:cluster_event, _origin, event}, state) do
    unless (StateSync.enabled?() and durable_event?(event)) or
             (Waarn.KeySync.enabled?() and key_event?(event)),
           do: apply_event(event)

    {:noreply, state}
  end

  @impl true
  def handle_info({:nodeup, _node}, state) do
    Phoenix.PubSub.broadcast(Waarn.PubSub, @ui_topic, {:cluster_nodes_changed, nodes()})
    {:noreply, state}
  end

  @impl true
  def handle_info({:nodedown, _node}, state) do
    Phoenix.PubSub.broadcast(Waarn.PubSub, @ui_topic, {:cluster_nodes_changed, nodes()})
    {:noreply, state}
  end

  defp apply_event({:deployment_failure, deployment_id, threshold, cooldown_ms}) do
    DeploymentTracker.apply_remote_failure(deployment_id, threshold, cooldown_ms)
  end

  defp apply_event({:deployment_clear_cooldown, deployment_id}) do
    DeploymentTracker.apply_remote_clear(deployment_id)
  end

  defp apply_event({:key_upsert, record}) do
    Auth.apply_remote_key_upsert(record)
  end

  defp apply_event({:key_delete, key_hash, id}) do
    Auth.apply_remote_key_delete(key_hash, id)
  end

  defp apply_event({:org_upsert, org}) do
    Auth.apply_remote_org_upsert(org)
  end

  defp apply_event({:org_delete, id}) do
    Auth.apply_remote_org_delete(id)
  end

  defp apply_event({:team_upsert, team}) do
    Auth.apply_remote_team_upsert(team)
  end

  defp apply_event({:team_delete, id}) do
    Auth.apply_remote_team_delete(id)
  end

  defp apply_event({:user_upsert, user}) do
    Auth.apply_remote_user_upsert(user)
  end

  defp apply_event({:user_delete, id}) do
    Auth.apply_remote_user_delete(id)
  end

  defp apply_event({:models, models}) do
    Config.apply_remote_models(models)
  end

  defp apply_event({:router_settings, settings}) do
    Config.apply_remote_router_settings(settings)
  end

  defp apply_event({:spend_add, scope_key, amount}) do
    Budget.apply_remote_spend(scope_key, amount)
  end

  defp apply_event({:cache_settings, settings}) do
    Config.apply_remote_cache_settings(settings)
  end

  defp apply_event(:cache_flush) do
    Cache.apply_remote_reset()
  end

  defp apply_event({:guardrails, guardrails}) do
    Config.apply_remote_guardrails(guardrails)
  end

  defp apply_event({:classifier_settings, settings}) do
    Config.apply_remote_classifier_settings(Map.merge(Config.classifier_settings(), settings))
  end

  defp apply_event({:sinks, sinks}) do
    Config.apply_remote_sinks(sinks)
  end

  defp apply_event({:credential_upsert, record}) do
    Credentials.apply_remote_upsert(record)
  end

  defp apply_event({:credential_delete, name}) do
    Credentials.apply_remote_delete(name)
  end

  defp apply_event(_), do: :ok

  defp key_event?({:key_upsert, _}), do: true
  defp key_event?({:key_delete, _, _}), do: true
  defp key_event?(_), do: false

  defp durable_event?(event) when is_tuple(event) and tuple_size(event) > 0 do
    elem(event, 0) in [
      :org_upsert,
      :org_delete,
      :team_upsert,
      :team_delete,
      :user_upsert,
      :user_delete,
      :models,
      :router_settings,
      :cache_settings,
      :guardrails,
      :classifier_settings,
      :sinks,
      :credential_upsert,
      :credential_delete
    ]
  end

  defp durable_event?(_), do: false
end
