import Config

config :warn,
  start_repo: false,
  ops_server: false,
  config_path: nil

config :warn, WarnWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4002],
  server: false

config :logger, level: :warning
