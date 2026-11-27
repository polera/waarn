import Config

config :warn,
  start_repo: false,
  config_path: nil,
  allow_open_dev_mode: true,
  allow_private_upstreams: true,
  session_cookie_secure: false

config :warn, WarnWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4002],
  secret_key_base: "warn_test_secret_key_base_minimum_64_bytes_value_for_endpoint_sessions",
  server: false

config :warn, WarnWeb.OpsEndpoint,
  http: [ip: {127, 0, 0, 1}, port: 4003],
  secret_key_base: "warn_test_secret_key_base_minimum_64_bytes_value_for_ops_endpoint_sessions",
  live_view: [signing_salt: "warn_test_lv_salt"],
  server: false

config :logger, level: :warning
