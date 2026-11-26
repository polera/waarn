defmodule WarnWeb.OpsRouter do
  use Phoenix.Router
  import Phoenix.LiveView.Router

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, html: {WarnWeb.Layouts, :root}
    plug :protect_from_forgery
    plug :put_secure_browser_headers
  end

  pipeline :ops_api do
    plug :accepts, ["json"]
    plug OpenApiSpex.Plug.PutApiSpec, module: WarnWeb.ApiSpec
  end

  pipeline :swagger_ui do
    plug :accepts, ["html"]
  end

  scope "/" do
    pipe_through :ops_api

    get "/health", WarnWeb.HealthController, :index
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
