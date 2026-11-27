defmodule WarnWeb.OpsEndpoint do
  use Phoenix.Endpoint, otp_app: :warn

  @session_options [
    store: :cookie,
    key: "_warn_admin_session",
    signing_salt: "warn_admin_salt",
    same_site: "Lax"
  ]

  socket "/live", Phoenix.LiveView.Socket,
    websocket: [connect_info: [session: @session_options]],
    longpoll: false

  plug Plug.Static,
    at: "/assets",
    from: :warn,
    gzip: false,
    only: ~w(admin.css admin.js),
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
    parsers: [:urlencoded, :multipart, :json],
    pass: ["*/*"],
    json_decoder: Phoenix.json_library()

  plug Plug.MethodOverride
  plug Plug.Head
  plug Plug.Session, @session_options
  plug WarnWeb.OpsRouter
end
