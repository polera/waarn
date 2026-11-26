defmodule WarnWeb.ApiSpec do
  alias OpenApiSpex.{Info, OpenApi, Paths, Server}
  @behaviour OpenApi

  @impl OpenApi
  def spec do
    %OpenApi{
      servers: [
        Server.from_endpoint(WarnWeb.Endpoint)
      ],
      info: %Info{
        title: "warn AI Gateway",
        version: "0.1.0"
      },
      paths: Paths.from_router(WarnWeb.Router)
    }
    |> OpenApiSpex.resolve_schema_modules()
  end
end
