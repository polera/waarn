defmodule WarnWeb.Endpoint do
  use Phoenix.Endpoint, otp_app: :warn

  plug Plug.RequestId
  plug WarnWeb.Plugs.TracePlug
  plug WarnWeb.Plugs.SecurityHeadersPlug
  plug Plug.Telemetry, event_prefix: [:phoenix, :endpoint]

  plug Plug.Parsers,
    parsers: [:urlencoded, :multipart, :json],
    pass: ["*/*"],
    length: 8_000_000,
    json_decoder: Phoenix.json_library()

  plug Plug.MethodOverride
  plug Plug.Head
  plug WarnWeb.Router
end
