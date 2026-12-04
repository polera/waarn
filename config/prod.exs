import Config

config :waarn, env: :prod
config :waarn, enable_swagger_ui: false
config :waarn, WaarnWeb.Endpoint, server: true
config :waarn, WaarnWeb.OpsEndpoint, server: true
