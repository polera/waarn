defmodule WaarnWeb.ApiSpec do
  alias OpenApiSpex.{Info, OpenApi, Paths, Server}
  @behaviour OpenApi

  @impl OpenApi
  def spec do
    %OpenApi{
      servers: [
        Server.from_endpoint(WaarnWeb.Endpoint)
      ],
      info: %Info{
        title: "waarn AI Gateway",
        version: "0.1.0"
      },
      paths: Paths.from_router(WaarnWeb.Router)
    }
    |> OpenApiSpex.resolve_schema_modules()
  end
end
