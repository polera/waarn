import Config

config :waarn,
  ecto_repos: [Waarn.Repo],
  start_repo: false,
  config_path: "waarn.yaml",
  aws_iam_auth: false,
  gcp_wif_auth: false

config :waarn, WaarnWeb.Endpoint,
  url: [host: "localhost"],
  adapter: Bandit.PhoenixAdapter,
  render_errors: [
    formats: [json: WaarnWeb.ErrorJSON],
    layout: false
  ],
  pubsub_server: Waarn.PubSub

config :waarn, WaarnWeb.OpsEndpoint,
  url: [host: "localhost"],
  adapter: Bandit.PhoenixAdapter,
  render_errors: [
    formats: [json: WaarnWeb.ErrorJSON],
    layout: false
  ],
  pubsub_server: Waarn.PubSub

config :phoenix, :json_library, Jason

config :logger, :console,
  format: "$time $metadata[$level] $message\n",
  metadata: [:request_id, :trace_id, :audit, :audit_action]

import_config "#{config_env()}.exs"
