defmodule WarnWeb.ModelsController do
  use Phoenix.Controller, formats: [:json]
  use OpenApiSpex.ControllerSpecs

  alias WarnWeb.Schemas.ModelListResponse

  operation(:index,
    summary: "List configured models",
    responses: [
      ok: {"Model list", "application/json", ModelListResponse}
    ]
  )

  def index(conn, _params) do
    models =
      Warn.Config.list_models()
      |> Enum.map(fn deployment ->
        %{
          id: deployment.model_name,
          object: "model",
          owned_by: to_string(deployment.provider)
        }
      end)

    json(conn, %{object: "list", data: models})
  end
end
