defmodule WarnWeb.EmbeddingsController do
  use Phoenix.Controller, formats: [:json]
  use OpenApiSpex.ControllerSpecs

  alias WarnWeb.Schemas.{EmbeddingRequest, EmbeddingResponse, ErrorResponse}

  operation(:create,
    summary: "Create embeddings",
    request_body: {"Embedding request", "application/json", EmbeddingRequest},
    responses: [
      ok: {"Embeddings", "application/json", EmbeddingResponse},
      bad_request: {"Invalid request", "application/json", ErrorResponse},
      not_found: {"Model not found", "application/json", ErrorResponse}
    ]
  )

  def create(conn, params) do
    opts = [
      principal: conn.assigns[:warn_principal],
      request_id: List.first(get_resp_header(conn, "x-request-id"))
    ]

    case Warn.Router.embeddings(params, opts) do
      {:ok, response} ->
        json(conn, response)

      {:error, :model_not_found} ->
        conn
        |> put_status(404)
        |> json(%{error: %{message: "model not found", type: "invalid_request_error"}})

      {:error, {:guardrail_blocked, message}} ->
        conn
        |> put_status(400)
        |> json(%{error: %{message: message, type: "guardrail_blocked"}})

      {:error, {:upstream_error, status, body}} ->
        conn
        |> put_status(status)
        |> json(%{error: %{message: inspect(body), type: "upstream_error"}})

      {:error, reason} ->
        conn
        |> put_status(502)
        |> json(%{error: %{message: inspect(reason), type: "gateway_error"}})
    end
  end
end
