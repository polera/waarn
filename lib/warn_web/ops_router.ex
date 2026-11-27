defmodule WarnWeb.OpsRouter do
  use Phoenix.Router
  import Phoenix.LiveView.Router

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, html: {WarnWeb.Layouts, :root}
    plug :protect_from_forgery

    plug :put_secure_browser_headers, %{
      "content-security-policy" =>
        "default-src 'self'; script-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; connect-src 'self' ws: wss:; frame-ancestors 'none'; base-uri 'self'; form-action 'self'"
    }
  end

  pipeline :ops_public do
    plug :accepts, ["json"]
    plug WarnWeb.Plugs.SecurityHeadersPlug
  end

  pipeline :ops_api do
    plug :accepts, ["json"]
    plug WarnWeb.Plugs.SecurityHeadersPlug
    plug WarnWeb.Plugs.OpsAuthPlug, allow_metrics_token: true
    plug OpenApiSpex.Plug.PutApiSpec, module: WarnWeb.ApiSpec
  end

  pipeline :swagger_ui do
    plug :accepts, ["html"]

    plug :put_secure_browser_headers, %{
      "content-security-policy" =>
        "default-src 'self'; script-src 'self' 'unsafe-inline' https://cdnjs.cloudflare.com; style-src 'self' 'unsafe-inline' https://cdnjs.cloudflare.com; img-src 'self' data:; connect-src 'self'; frame-ancestors 'none'; base-uri 'self'"
    }

    plug WarnWeb.Plugs.OpsAuthPlug
  end

  scope "/" do
    pipe_through :ops_public

    get "/health", WarnWeb.HealthController, :index
  end

  scope "/" do
    pipe_through :ops_api

    get "/metrics", WarnWeb.OpsMetricsController, :index
    get "/api/openapi", OpenApiSpex.Plug.RenderSpec, []
  end

  scope "/" do
    pipe_through :swagger_ui

    get "/swaggerui", OpenApiSpex.Plug.SwaggerUI, path: "/api/openapi"
  end

  scope "/", WarnWeb do
    pipe_through :browser

    get "/login", SessionController, :new
    post "/login", SessionController, :create
    post "/logout", SessionController, :delete

    live_session :admin,
      on_mount: [{WarnWeb.AdminAuth, :ensure_authenticated}],
      layout: {WarnWeb.Layouts, :app} do
      live "/", DashboardLive, :index
      live "/models", ModelsLive, :index
      live "/keys", KeysLive, :index
      live "/access", AccessLive, :index
      live "/usage", UsageLive, :index
      live "/settings", SettingsLive, :index
    end
  end
end
