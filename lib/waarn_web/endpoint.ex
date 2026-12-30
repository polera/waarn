defmodule WaarnWeb.Endpoint do
  use Phoenix.Endpoint, otp_app: :waarn

  plug Plug.RequestId
  plug WaarnWeb.Plugs.TracePlug
  plug WaarnWeb.Plugs.SecurityHeadersPlug
  plug Plug.Telemetry, event_prefix: [:phoenix, :endpoint]

  plug Plug.Parsers,
    parsers: [:urlencoded, {:multipart, length: 1_000_000, file_length: 8_000_000}, :json],
    pass: ["*/*"],
    length: 8_000_000,
    json_decoder: Phoenix.json_library()

  plug Plug.MethodOverride
  plug Plug.Head
  plug WaarnWeb.Router
end
