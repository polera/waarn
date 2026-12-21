defmodule WaarnWeb.Router do
  use Phoenix.Router

  pipeline :api do
    plug :accepts, ["json"]
    plug OpenApiSpex.Plug.PutApiSpec, module: WaarnWeb.ApiSpec
  end

  pipeline :proxy_auth do
    plug WaarnWeb.Plugs.AuthPlug, mode: :proxy
  end

  pipeline :admin_auth do
    plug WaarnWeb.Plugs.AuthPlug, mode: :admin
  end

  pipeline :user_admin_auth do
    plug WaarnWeb.Plugs.AuthPlug, mode: :user_admin
  end

  scope "/" do
    pipe_through :api

    get "/health", WaarnWeb.HealthController, :index
    get "/ready", WaarnWeb.HealthController, :ready
  end

  scope "/v1", WaarnWeb do
    pipe_through [:api, :proxy_auth]

    get "/models", ModelsController, :index
    get "/model/info", ModelsController, :info
    post "/chat/completions", ChatController, :create
    post "/embeddings", EmbeddingsController, :create
    post "/responses", ResponsesController, :create
    post "/messages", MessagesController, :create
    post "/images/generations", MediaController, :image_generation
    post "/audio/speech", MediaController, :audio_speech
    post "/audio/transcriptions", MediaController, :audio_transcription
    post "/rerank", MediaController, :rerank
  end

  pipeline :report_auth do
    plug WaarnWeb.Plugs.AuthPlug, mode: :report
  end

  scope "/", WaarnWeb do
    pipe_through [:api, :report_auth]

    get "/spend/report", SpendReportController, :index
  end

  scope "/", WaarnWeb do
    pipe_through [:api, :admin_auth]

    post "/key/generate", AdminController, :generate_key
    get "/key/info", AdminController, :key_info
    post "/key/update", AdminController, :update_key
    post "/key/delete", AdminController, :delete_key

    post "/organization/new", AdminController, :create_organization
    get "/organization/list", AdminController, :list_organizations
    post "/organization/update", AdminController, :update_organization
    post "/organization/delete", AdminController, :delete_organization

    post "/team/new", AdminController, :create_team
    get "/team/list", AdminController, :list_teams
    post "/team/update", AdminController, :update_team
    post "/team/delete", AdminController, :delete_team

    post "/credentials/set", AdminController, :set_credential
    get "/credentials/list", AdminController, :list_credentials
    post "/credentials/delete", AdminController, :delete_credential

    get "/sink/list", AdminController, :list_sinks
    get "/sink/info", AdminController, :sink_info
    post "/sink/set", AdminController, :set_sink
    post "/sink/delete", AdminController, :delete_sink
  end

  scope "/", WaarnWeb do
    pipe_through [:api, :user_admin_auth]

    get "/spend/logs", AdminController, :spend_logs
    get "/spend/summary", AdminController, :spend_summary

    post "/key/sub-key/generate", AdminController, :generate_sub_key
    post "/user/new", AdminController, :create_user
    get "/user/list", AdminController, :list_users
    post "/user/update", AdminController, :update_user
    post "/user/delete", AdminController, :delete_user
  end
end
