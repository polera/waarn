defmodule WaarnWeb.OpsRouter do
  use Phoenix.Router
  import Phoenix.LiveView.Router

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, html: {WaarnWeb.Layouts, :root}
    plug :protect_from_forgery

    plug :put_secure_browser_headers, %{
      "content-security-policy" =>
        "default-src 'self'; script-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; connect-src 'self' ws: wss:; frame-ancestors 'none'; base-uri 'self'; form-action 'self'"
    }
  end

  pipeline :ops_public do
    plug :accepts, ["json"]
    plug WaarnWeb.Plugs.SecurityHeadersPlug
  end

  pipeline :ops_metrics do
    plug :accepts, ["json"]
    plug WaarnWeb.Plugs.SecurityHeadersPlug
    plug WaarnWeb.Plugs.OpsAuthPlug, allow_metrics_token: true
  end

  pipeline :ops_api do
    plug :accepts, ["json"]
    plug WaarnWeb.Plugs.SecurityHeadersPlug
    plug WaarnWeb.Plugs.OpsAuthPlug, allow_metrics_token: false
    plug OpenApiSpex.Plug.PutApiSpec, module: WaarnWeb.ApiSpec
  end

  pipeline :swagger_ui do
    plug :accepts, ["html"]
    plug :ensure_swagger_ui_enabled

    plug :put_secure_browser_headers, %{
      "content-security-policy" =>
        "default-src 'self'; script-src 'self' 'unsafe-inline' https://cdnjs.cloudflare.com; style-src 'self' 'unsafe-inline' https://cdnjs.cloudflare.com; img-src 'self' data:; connect-src 'self'; frame-ancestors 'none'; base-uri 'self'"
    }

    plug WaarnWeb.Plugs.OpsAuthPlug
  end

  scope "/" do
    pipe_through :ops_public

    get "/health", WaarnWeb.HealthController, :index
  end

  scope "/" do
    pipe_through :ops_metrics

    get "/metrics", WaarnWeb.OpsMetricsController, :index
  end

  scope "/" do
    pipe_through :ops_api

    get "/api/openapi", OpenApiSpex.Plug.RenderSpec, []
  end

  scope "/" do
    pipe_through :swagger_ui

    get "/swaggerui", OpenApiSpex.Plug.SwaggerUI, path: "/api/openapi"
  end

  scope "/", WaarnWeb do
    pipe_through :browser

    get "/login", SessionController, :new
    post "/login", SessionController, :create
    post "/logout", SessionController, :delete

    live_session :admin,
      on_mount: [{WaarnWeb.AdminAuth, :ensure_authenticated}],
      layout: {WaarnWeb.Layouts, :app} do
      live "/models", ModelsLive, :index
      live "/keys", KeysLive, :index
      live "/settings", SettingsLive, :index
    end

    live_session :access,
      on_mount: [{WaarnWeb.AdminAuth, :ensure_access_authenticated}],
      layout: {WaarnWeb.Layouts, :app} do
      live "/", DashboardLive, :index
      live "/usage", UsageLive, :index
      live "/access", AccessLive, :index
      live "/access/users", AccessLive, :top_level_users
      live "/access/users/:user_id/usage", UserUsageLive, :show
      live "/access/organizations/:organization_id", AccessLive, :organization
      live "/access/organizations/:organization_id/teams/:team_id", AccessLive, :team
      live "/access/organizations/:organization_id/usage", RollupUsageLive, :organization
      live "/access/organizations/:organization_id/teams/:team_id/usage", RollupUsageLive, :team
    end
  end

  defp ensure_swagger_ui_enabled(conn, _opts) do
    if Application.get_env(:waarn, :enable_swagger_ui, true) do
      conn
    else
      conn
      |> Plug.Conn.send_resp(404, "not found")
      |> Plug.Conn.halt()
    end
  end
end
