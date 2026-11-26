import Config

if config_env() != :test do
  port = String.to_integer(System.get_env("PORT") || "4000")
  ops_port = String.to_integer(System.get_env("OPS_PORT") || "4001")
  host = System.get_env("PHX_HOST") || "localhost"

  secret_key_base =
    System.get_env("SECRET_KEY_BASE") ||
      "warn_local_dev_secret_key_base_change_in_production_64_bytes_minimum_value"

  config :warn, WarnWeb.Endpoint,
    url: [host: host, port: port],
    http: [ip: {0, 0, 0, 0}, port: port],
    secret_key_base: secret_key_base

  config :warn, WarnWeb.OpsEndpoint,
    url: [host: host, port: ops_port],
    http: [ip: {0, 0, 0, 0}, port: ops_port],
    secret_key_base: secret_key_base,
    check_origin: false

  if config_path = System.get_env("WARN_CONFIG_PATH") do
    config :warn, config_path: config_path
  end

  if master_key = System.get_env("WARN_MASTER_KEY") do
    config :warn, master_key: master_key
  end

  if valkey_url = System.get_env("VALKEY_URL") do
    config :warn, valkey_url: valkey_url
  end

  case System.get_env("CLUSTER_STRATEGY") do
    "dns" ->
      config :warn,
        cluster_topologies: [
          warn: [
            strategy: Cluster.Strategy.DNSPoll,
            config: [
              polling_interval: 5_000,
              query: System.get_env("CLUSTER_DNS_QUERY") || "warn",
              node_basename: System.get_env("CLUSTER_NODE_BASENAME") || "warn"
            ]
          ]
        ]

    "gossip" ->
      config :warn,
        cluster_topologies: [
          warn: [
            strategy: Cluster.Strategy.Gossip,
            config: [
              port: String.to_integer(System.get_env("CLUSTER_GOSSIP_PORT") || "45892"),
              multicast_addr: System.get_env("CLUSTER_MULTICAST_ADDR") || "230.1.1.251",
              secret: System.get_env("RELEASE_COOKIE") || "warn_cluster_cookie"
            ]
          ]
        ]

    "epmd" ->
      hosts =
        (System.get_env("CLUSTER_HOSTS") || "")
        |> String.split(",", trim: true)
        |> Enum.map(&String.trim/1)
        |> Enum.reject(&(&1 == ""))
        |> Enum.map(&String.to_atom/1)

      if hosts != [] do
        config :warn,
          cluster_topologies: [
            warn: [
              strategy: Cluster.Strategy.Epmd,
              config: [hosts: hosts]
            ]
          ]
      end

    _ ->
      :ok
  end

  if database_url = System.get_env("DATABASE_URL") do
    config :warn,
      start_repo: true

    config :warn, Warn.Repo,
      url: database_url,
      pool_size: String.to_integer(System.get_env("POOL_SIZE") || "10")
  end
end
