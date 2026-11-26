defmodule Warn.Application do
  use Application

  @impl true
  def start(_type, _args) do
    children =
      [
        {Finch, name: Warn.Finch},
        {Phoenix.PubSub, name: Warn.PubSub},
        Warn.Telemetry,
        Warn.Router.DeploymentTracker,
        Warn.Auth,
        Warn.RateLimit,
        Warn.Cache,
        Warn.SpendLogger,
        Warn.Budget,
        Warn.Config
      ] ++
        redis_children() ++
        repo_children() ++
        [
          WarnWeb.Endpoint
        ] ++
        ops_children()

    opts = [strategy: :one_for_one, name: Warn.Supervisor]
    Supervisor.start_link(children, opts)
  end

  defp ops_children do
    if Application.get_env(:warn, :ops_server, false) do
      port = Application.get_env(:warn, :ops_port, 4001)
      [{Bandit, plug: WarnWeb.OpsRouter, ip: {0, 0, 0, 0}, port: port}]
    else
      []
    end
  end

  defp redis_children do
    case Application.get_env(:warn, :redis_url) do
      url when is_binary(url) and url != "" ->
        [{Redix, {url, [name: Warn.Redis]}}]

      _ ->
        []
    end
  end

  defp repo_children do
    if Application.get_env(:warn, :start_repo, false) do
      [
        Warn.Repo,
        {Task, fn -> Ecto.Migrator.run(Warn.Repo, :up, all: true) end}
      ]
    else
      []
    end
  end

  @impl true
  def config_change(changed, _new, removed) do
    WarnWeb.Endpoint.config_change(changed, removed)
    :ok
  end
end
