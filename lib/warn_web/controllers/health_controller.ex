defmodule WarnWeb.HealthController do
  use Phoenix.Controller, formats: [:json]
  use OpenApiSpex.ControllerSpecs

  alias WarnWeb.Schemas.HealthResponse

  operation(:index,
    summary: "Health check",
    responses: [
      ok: {"Healthy", "application/json", HealthResponse}
    ]
  )

  def index(conn, _params) do
    json(conn, %{status: "ok"})
  end
end
