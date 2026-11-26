defmodule WarnWeb.MediaController do
  use Phoenix.Controller, formats: [:json]
  use OpenApiSpex.ControllerSpecs

  alias WarnWeb.Schemas.{
    AudioSpeechRequest,
    ErrorResponse,
    ImageGenerationRequest,
    RerankRequest
  }

  operation(:image_generation,
    summary: "Generate images",
    request_body: {"Image generation request", "application/json", ImageGenerationRequest},
    responses: [
      ok: {"Generated images", "application/json", %OpenApiSpex.Schema{type: :object}},
      not_found: {"Model not found", "application/json", ErrorResponse}
    ]
  )

  def image_generation(conn, params) do
    handle_json(conn, Warn.Router.image_generation(params, request_opts(conn)))
  end

  operation(:audio_speech,
    summary: "Generate speech audio",
    request_body: {"Text to speech request", "application/json", AudioSpeechRequest},
    responses: [
      ok: {"Audio stream", "audio/mpeg", %OpenApiSpex.Schema{type: :string, format: :binary}},
      not_found: {"Model not found", "application/json", ErrorResponse}
    ]
  )

  def audio_speech(conn, params) do
    case Warn.Router.audio_speech(params, request_opts(conn)) do
      {:ok, binary, content_type} ->
        conn
        |> put_resp_content_type(content_type)
        |> send_resp(200, binary)

      {:error, reason} ->
        render_error(conn, reason)
    end
  end

  operation(:audio_transcription,
    summary: "Transcribe audio",
    responses: [
      ok: {"Transcription", "application/json", %OpenApiSpex.Schema{type: :object}},
      not_found: {"Model not found", "application/json", ErrorResponse}
    ]
  )

  def audio_transcription(conn, params) do
    handle_json(conn, Warn.Router.audio_transcription(params, request_opts(conn)))
  end

  operation(:rerank,
    summary: "Rerank documents",
    request_body: {"Rerank request", "application/json", RerankRequest},
    responses: [
      ok: {"Rerank results", "application/json", %OpenApiSpex.Schema{type: :object}},
      not_found: {"Model not found", "application/json", ErrorResponse}
    ]
  )

  def rerank(conn, params) do
    handle_json(conn, Warn.Router.rerank(params, request_opts(conn)))
  end

  defp handle_json(conn, {:ok, resp}), do: json(conn, resp)
  defp handle_json(conn, {:error, reason}), do: render_error(conn, reason)

  defp render_error(conn, :model_not_found) do
    conn
    |> put_status(404)
    |> json(%{error: %{message: "model not found", type: "invalid_request_error"}})
  end

  defp render_error(conn, {:upstream_error, status, body}) do
    conn
    |> put_status(status)
    |> json(%{error: %{message: inspect(body), type: "upstream_error"}})
  end

  defp render_error(conn, reason) do
    conn
    |> put_status(502)
    |> json(%{error: %{message: inspect(reason), type: "gateway_error"}})
  end

  defp request_opts(conn) do
    [
      principal: conn.assigns[:warn_principal],
      request_id: List.first(get_resp_header(conn, "x-request-id"))
    ]
  end
end
