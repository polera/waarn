defmodule Warn.Application do
  use Application

  @impl true
  def start(_type, _args) do
    Warn.Config.configure_logging()

    children =
      [
        {Finch, name: Warn.Finch},
        {Phoenix.PubSub, name: Warn.PubSub},
        Warn.Telemetry,
        Warn.Router.DeploymentTracker,
        Warn.Auth,
        Warn.Credentials,
        Warn.RateLimit,
        Warn.Cache,
        Warn.SpendLogger,
        Warn.Budget
      ] ++
        repo_children() ++
        [Warn.Config, Warn.Cluster] ++
        key_sync_children() ++
        cluster_children() ++
        valkey_children() ++
        [
          WarnWeb.Endpoint,
          WarnWeb.OpsEndpoint
        ]

    opts = [strategy: :one_for_one, name: Warn.Supervisor]
    Supervisor.start_link(children, opts)
  end

  defp key_sync_children do
    if Warn.KeySync.enabled?(), do: [Warn.KeySync, Warn.StateSync], else: []
  end

  defp cluster_children do
    case Application.get_env(:warn, :cluster_topologies, []) do
      [] -> []
      topologies -> [{Cluster.Supervisor, [topologies, [name: Warn.ClusterSupervisor]]}]
    end
  end

  defp valkey_children do
    case Application.get_env(:warn, :valkey_url) do
      url when is_binary(url) and url != "" ->
        opts = [name: Warn.Valkey]

        opts =
          if Application.get_env(:warn, :valkey_ssl, false) or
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
    if Application.get_env(:warn, :start_repo, false) do
      [
        Warn.Repo,
        %{id: :repo_bootstrap, start: {__MODULE__, :initialize_repo, []}, restart: :temporary}
      ]
    else
      []
    end
  end

  def initialize_repo do
    Ecto.Migrator.run(Warn.Repo, :up, all: true)
    Warn.Auth.hydrate_from_repo()
    Warn.Credentials.hydrate_from_repo()
    Warn.Budget.hydrate_from_repo()
    Warn.SpendLogger.hydrate_from_repo()
    :ignore
  end

  @impl true
  def config_change(changed, _new, removed) do
    WarnWeb.Endpoint.config_change(changed, removed)
    :ok
  end
end
