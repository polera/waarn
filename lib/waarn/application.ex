defmodule Waarn.Application do
  use Application

  @impl true
  def start(_type, _args) do
    Waarn.Config.configure_logging()

    children =
      [
        {Finch, name: Waarn.Finch},
        {Phoenix.PubSub, name: Waarn.PubSub},
        Waarn.Telemetry,
        Waarn.Router.DeploymentTracker,
        Waarn.Auth,
        Waarn.Credentials,
        Waarn.RateLimit,
        Waarn.Cache,
        Waarn.SpendLogger,
        Waarn.Budget
      ] ++
        repo_children() ++
        [Waarn.Config, Waarn.Cluster] ++
        key_sync_children() ++
        cluster_children() ++
        valkey_children() ++
        [
          WaarnWeb.Endpoint,
          WaarnWeb.OpsEndpoint
        ]

    opts = [strategy: :one_for_one, name: Waarn.Supervisor]
    Supervisor.start_link(children, opts)
  end

  defp key_sync_children do
    if Waarn.KeySync.enabled?(), do: [Waarn.KeySync, Waarn.StateSync], else: []
  end

  defp cluster_children do
    case Application.get_env(:waarn, :cluster_topologies, []) do
      [] -> []
      topologies -> [{Cluster.Supervisor, [topologies, [name: Waarn.ClusterSupervisor]]}]
    end
  end

  defp valkey_children do
    case Application.get_env(:waarn, :valkey_url) do
      url when is_binary(url) and url != "" ->
        opts = [name: Waarn.Valkey]

        opts =
          if Application.get_env(:waarn, :valkey_ssl, false) or
               String.starts_with?(url, "rediss://") do
            Keyword.put(opts, :ssl, true)
          else
            opts
          end

        [{Redix, {url, opts}}]

      _ ->
        []
    end
  end

  defp repo_children do
    if Application.get_env(:waarn, :start_repo, false) do
      [
        Waarn.Repo,
        %{id: :repo_bootstrap, start: {__MODULE__, :initialize_repo, []}, restart: :temporary}
      ]
    else
      []
    end
  end

  def initialize_repo do
    Ecto.Migrator.run(Waarn.Repo, :up, all: true)
    Waarn.Auth.hydrate_from_repo()
    Waarn.Credentials.hydrate_from_repo()
    Waarn.Budget.hydrate_from_repo()
    Waarn.SpendLogger.hydrate_from_repo()
    :ignore
  end

  @impl true
  def config_change(changed, _new, removed) do
    WaarnWeb.Endpoint.config_change(changed, removed)
    :ok
  end
end
