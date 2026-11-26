import Config

config :warn,
  ops_server: true,
  ops_port: 4001

config :warn, WarnWeb.Endpoint,
  http: [ip: {0, 0, 0, 0}, port: 4000],
  debug_errors: true,
  code_reloader: false,
  check_origin: false,
  server: true

config :logger, level: :info
