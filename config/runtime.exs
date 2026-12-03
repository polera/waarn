import Config

if config_env() != :test do
  port = String.to_integer(System.get_env("PORT") || "4000")
  ops_port = String.to_integer(System.get_env("OPS_PORT") || "4001")
  host = System.get_env("PHX_HOST") || "localhost"
  prod? = config_env() == :prod
  allow_insecure_dev = System.get_env("WAARN_ALLOW_INSECURE_DEV") == "true" or not prod?

  tls_opts =
    case {System.get_env("TLS_CERT_FILE", ""), System.get_env("TLS_KEY_FILE", "")} do
      {"", ""} ->
        nil

      {certfile, keyfile} when certfile != "" and keyfile != "" ->
        [certfile: certfile, keyfile: keyfile]

      _ ->
        raise "TLS_CERT_FILE and TLS_KEY_FILE must be set together to enable HTTPS"
    end

  endpoint_opts = fn port ->
    scheme = if tls_opts, do: "https", else: "http"
    url_opts = [scheme: scheme, host: host, port: port]
    bind_opts = [ip: {0, 0, 0, 0}, port: port]

    if tls_opts do
      [url: url_opts, http: false, https: bind_opts ++ tls_opts]
    else
      [url: url_opts, http: bind_opts]
    end
  end

  secret_key_base =
    case System.get_env("SECRET_KEY_BASE") do
      val when is_binary(val) and byte_size(val) >= 64 ->
        val

      _ when allow_insecure_dev ->
        "waarn_local_dev_secret_key_base_change_in_production_64_bytes_minimum_value"

      _ ->
        raise "SECRET_KEY_BASE must be set (>= 64 bytes) in production"
    end

  encryption_key =
    case System.get_env("WAARN_ENCRYPTION_KEY") do
      val when is_binary(val) and val != "" ->
        val

      _ when allow_insecure_dev ->
        "waarn_local_dev_encryption_key"

      _ ->
        raise "WAARN_ENCRYPTION_KEY must be set in production"
    end

  master_key =
    case System.get_env("WAARN_MASTER_KEY") do
      val when is_binary(val) and val != "" ->
        val

      _ when allow_insecure_dev ->
        nil

      _ ->
        raise "WAARN_MASTER_KEY must be set in production (or set WAARN_ALLOW_INSECURE_DEV=true for local dev)"
    end

  lv_signing_salt =
    System.get_env("LIVE_VIEW_SIGNING_SALT") ||
      :crypto.hash(:sha256, "lv:" <> secret_key_base)
      |> Base.url_encode64(padding: false)
      |> binary_part(0, 16)

  session_signing_salt =
    System.get_env("SESSION_SIGNING_SALT") ||
      :crypto.hash(:sha256, "sess:" <> secret_key_base)
      |> Base.url_encode64(padding: false)
      |> binary_part(0, 16)

  allowed_origins =
    case System.get_env("WAARN_ALLOWED_ORIGINS") do
      val when is_binary(val) and val != "" ->
        val
        |> String.split(",", trim: true)
        |> Enum.map(&String.trim/1)
        |> Enum.reject(&(&1 == ""))

      _ ->
        [
          "//#{host}:#{ops_port}",
          "//#{host}",
          "//localhost:#{ops_port}",
          "//127.0.0.1:#{ops_port}"
        ]
        |> Enum.uniq()
    end

  session_cookie_secure =
    case System.get_env("SESSION_COOKIE_SECURE") do
      "true" -> true
      "false" -> false
      _ -> prod? and not allow_insecure_dev
    end

  allow_private_upstreams =
    case System.get_env("WAARN_ALLOW_PRIVATE_UPSTREAMS") do
      "true" -> true
      "false" -> false
      _ -> allow_insecure_dev
    end

  trusted_proxy_cidrs =
    (System.get_env("WAARN_TRUSTED_PROXY_CIDRS") || "")
    |> String.split(",", trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))

  config :waarn,
    master_key: master_key,
    encryption_key: encryption_key,
    allow_open_dev_mode: allow_insecure_dev,
    allow_private_upstreams: allow_private_upstreams,
    trusted_proxy_cidrs: trusted_proxy_cidrs,
    session_cookie_secure: session_cookie_secure,
    session_signing_salt: session_signing_salt,
    secrets_dir: System.get_env("WAARN_SECRETS_DIR") || "/secrets",
    aws_iam_auth: System.get_env("WAARN_AWS_IAM_AUTH") == "true",
    gcp_wif_auth: System.get_env("WAARN_GCP_WIF_AUTH") == "true",
    ops_metrics_token: System.get_env("OPS_METRICS_TOKEN"),
    valkey_ssl: System.get_env("VALKEY_SSL") == "true",
    valkey_ca_cert_file: System.get_env("VALKEY_CA_CERT_FILE"),
    valkey_password: System.get_env("VALKEY_PASSWORD"),
    enable_swagger_ui: System.get_env("WAARN_ENABLE_SWAGGER_UI") == "true"

  force_ssl_opts =
    if System.get_env("FORCE_SSL") == "true" do
      [force_ssl: [rewrite_on: [:x_forwarded_proto]]]
    else
      []
    end

  config :waarn,
         WaarnWeb.Endpoint,
         [secret_key_base: secret_key_base] ++ endpoint_opts.(port) ++ force_ssl_opts

  config :waarn,
         WaarnWeb.OpsEndpoint,
         [
           secret_key_base: secret_key_base,
           live_view: [signing_salt: lv_signing_salt],
           check_origin: allowed_origins
         ] ++ endpoint_opts.(ops_port) ++ force_ssl_opts

  if config_path = System.get_env("WAARN_CONFIG_PATH") do
    config :waarn, config_path: config_path
  end

  if valkey_url = System.get_env("VALKEY_URL") do
    config :waarn, valkey_url: valkey_url
  end

  if System.get_env("WAARN_KEY_SNAPSHOT_PEERS") == "true" do
    config :waarn, key_snapshot_peers: true
  end

  if value = System.get_env("WAARN_KEY_SYNC_MAX_STALENESS_MS") do
    case Integer.parse(value) do
      {ms, ""} when ms > 2_000 -> config :waarn, key_sync_max_staleness_ms: ms
      _ -> raise "WAARN_KEY_SYNC_MAX_STALENESS_MS must be an integer greater than 2000"
    end
  end

  case System.get_env("CLUSTER_STRATEGY") do
    "dns" ->
      config :waarn,
        cluster_topologies: [
          waarn: [
            strategy: Cluster.Strategy.DNSPoll,
            config: [
              polling_interval: 5_000,
              query: System.get_env("CLUSTER_DNS_QUERY") || "waarn",
              node_basename: System.get_env("CLUSTER_NODE_BASENAME") || "waarn"
            ]
          ]
        ]

    "gossip" ->
      cookie =
        case System.get_env("RELEASE_COOKIE") do
          val when is_binary(val) and val != "" -> val
          _ when allow_insecure_dev -> "waarn_cluster_cookie"
          _ -> raise "RELEASE_COOKIE must be set when CLUSTER_STRATEGY=gossip in production"
        end

      config :waarn,
        cluster_topologies: [
          waarn: [
            strategy: Cluster.Strategy.Gossip,
            config: [
              port: String.to_integer(System.get_env("CLUSTER_GOSSIP_PORT") || "45892"),
              multicast_addr: System.get_env("CLUSTER_MULTICAST_ADDR") || "230.1.1.251",
              secret: cookie
            ]
          ]
        ]

    "epmd" ->
      if prod? and not allow_insecure_dev and (System.get_env("RELEASE_COOKIE") || "") == "" do
        raise "RELEASE_COOKIE must be set when CLUSTER_STRATEGY=epmd in production"
      end

      hosts =
        (System.get_env("CLUSTER_HOSTS") || "")
        |> String.split(",", trim: true)
        |> Enum.map(&String.trim/1)
        |> Enum.reject(&(&1 == ""))
        |> Enum.map(&String.to_atom/1)

      if hosts != [] do
        config :waarn,
          cluster_topologies: [
            waarn: [
              strategy: Cluster.Strategy.Epmd,
              config: [hosts: hosts]
            ]
          ]
      end

    _ ->
      :ok
  end

  if database_url = System.get_env("DATABASE_URL") do
    config :waarn,
      start_repo: true

    repo_opts = [
      url: database_url,
      pool_size: String.to_integer(System.get_env("POOL_SIZE") || "10")
    ]

    repo_opts =
      if System.get_env("DATABASE_SSL") == "true" do
        ca_opts =
          case System.get_env("DATABASE_CA_CERT_FILE") do
            nil -> [cacerts: :public_key.cacerts_get()]
            path -> [cacertfile: path]
          end

        Keyword.put(repo_opts, :ssl, [verify: :verify_peer] ++ ca_opts)
      else
        repo_opts
      end

    config :waarn, Waarn.Repo, repo_opts
  end
end
