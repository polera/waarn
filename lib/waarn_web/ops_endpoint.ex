defmodule WaarnWeb.OpsEndpoint do
  use Phoenix.Endpoint, otp_app: :waarn

  def session_options do
    [
      store: :cookie,
      key: "_waarn_admin_session",
      signing_salt: Application.get_env(:waarn, :session_signing_salt, "waarn_admin_salt"),
      same_site: "Lax",
      http_only: true,
      secure: Application.get_env(:waarn, :session_cookie_secure, false),
      max_age: 86_400
    ]
  end

  socket "/live", Phoenix.LiveView.Socket,
    websocket: [connect_info: [session: {__MODULE__, :session_options, []}]],
    longpoll: false

  plug Plug.Static,
    at: "/assets",
    from: :waarn,
    gzip: false,
    only: ~w(admin.css admin.js logo.svg),
    headers: %{"cache-control" => "no-cache"}

  plug Plug.Static,
    at: "/assets/phoenix",
    from: :phoenix,
    gzip: false,
    only: ~w(phoenix.min.js)

  plug Plug.Static,
    at: "/assets/phoenix_live_view",
    from: :phoenix_live_view,
    gzip: false,
    only: ~w(phoenix_live_view.min.js)

  plug Plug.RequestId
  plug Plug.Telemetry, event_prefix: [:phoenix, :ops_endpoint]

  plug Plug.Parsers,
    parsers: [:urlencoded, {:multipart, length: 1_000_000, file_length: 2_000_000}, :json],
    pass: ["*/*"],
    length: 2_000_000,
    json_decoder: Phoenix.json_library()

  plug Plug.MethodOverride
  plug Plug.Head
  plug :runtime_session
  plug WaarnWeb.OpsRouter

  defp runtime_session(conn, _opts) do
    Plug.Session.call(conn, Plug.Session.init(session_options()))
  end
end
