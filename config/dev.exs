import Config

config :warn,
  allow_open_dev_mode: true,
  allow_private_upstreams: true,
  session_cookie_secure: false

config :warn, WarnWeb.Endpoint,
  http: [ip: {0, 0, 0, 0}, port: 4000],
  debug_errors: true,
  code_reloader: false,
  check_origin: false,
  server: true

config :warn, WarnWeb.OpsEndpoint,
  http: [ip: {0, 0, 0, 0}, port: 4001],
  debug_errors: true,
  code_reloader: false,
  check_origin: false,
  live_view: [signing_salt: "warn_dev_lv_salt"],
  server: true

config :logger, level: :info
