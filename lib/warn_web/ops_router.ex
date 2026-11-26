defmodule WarnWeb.OpsRouter do
  use Plug.Router

  plug :match
  plug :dispatch

  get "/health" do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Jason.encode!(%{status: "ok"}))
  end

  get "/metrics" do
    conn
    |> put_resp_content_type("text/plain; version=0.0.4; charset=utf-8")
    |> send_resp(200, Warn.Telemetry.scrape())
  end

  get "/api/openapi" do
    conn
    |> OpenApiSpex.Plug.PutApiSpec.call(OpenApiSpex.Plug.PutApiSpec.init(module: WarnWeb.ApiSpec))
    |> OpenApiSpex.Plug.RenderSpec.call(OpenApiSpex.Plug.RenderSpec.init([]))
  end

  get "/swaggerui" do
    OpenApiSpex.Plug.SwaggerUI.call(
      conn,
      OpenApiSpex.Plug.SwaggerUI.init(path: "/api/openapi")
    )
  end

  match _ do
    send_resp(conn, 404, "not found")
  end
end
