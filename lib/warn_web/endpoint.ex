defmodule WarnWeb.Endpoint do
  use Phoenix.Endpoint, otp_app: :warn

  plug Plug.RequestId
  plug WarnWeb.Plugs.TracePlug
  plug Plug.Telemetry, event_prefix: [:phoenix, :endpoint]

  plug Plug.Parsers,
    parsers: [:urlencoded, :multipart, :json],
    pass: ["*/*"],
    json_decoder: Phoenix.json_library()

  plug Plug.MethodOverride
  plug Plug.Head
  plug WarnWeb.Router
end
