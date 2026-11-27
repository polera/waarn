defmodule WarnWeb.EmbeddingsController do
  use Phoenix.Controller, formats: [:json]
  use OpenApiSpex.ControllerSpecs

  require Logger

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
        Logger.warning("upstream embeddings error status=#{status} body=#{inspect(body)}")

        msg =
          case body do
            %{"error" => %{"message" => m}} when is_binary(m) -> m
            _ -> "upstream provider returned an error"
          end

        conn
        |> put_status(status)
        |> json(%{error: %{message: msg, type: "upstream_error"}})

      {:error, reason} ->
        Logger.warning("embeddings gateway error: #{inspect(reason)}")

        conn
        |> put_status(502)
        |> json(%{error: %{message: "upstream provider request failed", type: "gateway_error"}})
    end
  end
end
