defmodule Waarn.Application do
  use Application

  alias Waarn.Repo

  @impl true
  def start(_type, _args) do
    Waarn.Config.configure_logging()

    children =
      [
        {Finch, name: Waarn.Finch},
        {Phoenix.PubSub, name: Waarn.PubSub},
        Waarn.Telemetry
      ] ++
        repo_children() ++
        [
          Waarn.Router.DeploymentTracker,
          Waarn.Auth,
          Waarn.Credentials,
          Waarn.CloudAuth.GcpTokenCache,
          Waarn.RateLimit,
          Waarn.Cache,
          Waarn.SpendLogger,
          Waarn.Budget,
          Waarn.Config,
          Waarn.Sink.Supervisor,
          Waarn.Cluster
        ] ++
        aws_iam_children() ++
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

  defp aws_iam_children do
    if Application.get_env(:waarn, :aws_iam_auth, false) do
      [Waarn.CloudAuth.AwsCredentials]
    else
      []
    end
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
        opts =
          case Application.get_env(:waarn, :valkey_password) do
            nil -> [name: Waarn.Valkey]
            password -> [name: Waarn.Valkey, password: password]
          end

        opts =
          if Application.get_env(:waarn, :valkey_ssl, false) or
               String.starts_with?(url, "rediss://") do
            opts
            |> Keyword.put(:ssl, true)
            |> Keyword.put(:socket_options, valkey_ssl_socket_options())
          else
            opts
          end

        [{Redix, {url, opts}}]

      _ ->
        []
    end
  end

  defp valkey_ssl_socket_options do
    ca_opts =
      case Application.get_env(:waarn, :valkey_ca_cert_file) do
        path when is_binary(path) and path != "" -> [cacertfile: path]
        _ -> [cacerts: :public_key.cacerts_get()]
      end

    [
      verify: :verify_peer,
      customize_hostname_check: [
        match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
      ]
    ] ++ ca_opts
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
    with :ok <- check_repo_schema() do
      if Process.whereis(Waarn.Auth), do: Waarn.Auth.hydrate_from_repo()
      if Process.whereis(Waarn.Credentials), do: Waarn.Credentials.hydrate_from_repo()
      if Process.whereis(Waarn.Budget), do: Waarn.Budget.hydrate_from_repo()
      if Process.whereis(Waarn.SpendLogger), do: Waarn.SpendLogger.hydrate_from_repo()
      :ignore
    end
  end

  defp check_repo_schema do
    migrations =
      Ecto.Migrator.migrations(Repo, [Ecto.Migrator.migrations_path(Repo)],
        skip_table_creation: true,
        migration_lock: false
      )

    case Enum.find(migrations, &match?({:down, _, _}, &1)) do
      nil ->
        :ok

      {:down, version, name} ->
        migration_required("PostgreSQL is missing migration #{version}_#{name}")
    end
  rescue
    error in Postgrex.Error ->
      case error.postgres do
        %{code: :undefined_table} -> migration_required("PostgreSQL schema is not initialized")
        _ -> reraise error, __STACKTRACE__
      end
  end

  defp migration_required(message) do
    {:error,
     {:database_migration_required,
      "#{message}. Run /app/bin/waarn eval 'Waarn.Release.migrate()' before starting Waarn " <>
        "(or mix ecto.migrate in development)."}}
  end

  @impl true
  def config_change(changed, _new, removed) do
    WaarnWeb.Endpoint.config_change(changed, removed)
    WaarnWeb.OpsEndpoint.config_change(changed, removed)
    :ok
  end
end
