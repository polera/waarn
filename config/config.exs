import Config

config :warn,
  ecto_repos: [Warn.Repo],
  start_repo: false,
  config_path: "warn.yaml"

config :warn, WarnWeb.Endpoint,
  url: [host: "localhost"],
  adapter: Bandit.PhoenixAdapter,
  render_errors: [
    formats: [json: WarnWeb.ErrorJSON],
    layout: false
  ],
  pubsub_server: Warn.PubSub

config :warn, WarnWeb.OpsEndpoint,
  url: [host: "localhost"],
  adapter: Bandit.PhoenixAdapter,
  render_errors: [
    formats: [json: WarnWeb.ErrorJSON],
    layout: false
  ],
  pubsub_server: Warn.PubSub

config :phoenix, :json_library, Jason

config :logger, :console,
  format: "$time $metadata[$level] $message\n",
  metadata: [:request_id, :trace_id, :audit, :audit_action]

import_config "#{config_env()}.exs"
