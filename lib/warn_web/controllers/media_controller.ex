defmodule WarnWeb.MediaController do
  use Phoenix.Controller, formats: [:json]
  use OpenApiSpex.ControllerSpecs

  require Logger

  alias Warn.Security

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
        |> put_resp_content_type(Security.sanitize_audio_content_type(content_type))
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

  defp render_error(conn, {:invalid_request, message}) do
    conn
    |> put_status(400)
    |> json(%{error: %{message: message, type: "invalid_request_error"}})
  end

  defp render_error(conn, {:guardrail_blocked, message}) do
    conn
    |> put_status(400)
    |> json(%{error: %{message: message, type: "guardrail_blocked"}})
  end

  defp render_error(conn, {:upstream_error, status, body}) do
    Logger.warning("upstream media error status=#{status} body=#{inspect(body)}")

    msg =
      case body do
        %{"error" => %{"message" => m}} when is_binary(m) -> m
        _ -> "upstream provider returned an error"
      end

    conn
    |> put_status(status)
    |> json(%{error: %{message: msg, type: "upstream_error"}})
  end

  defp render_error(conn, reason) do
    Logger.warning("media gateway error: #{inspect(reason)}")

    conn
    |> put_status(502)
    |> json(%{error: %{message: "upstream provider request failed", type: "gateway_error"}})
  end

  defp request_opts(conn) do
    [
      principal: conn.assigns[:warn_principal],
      request_id: List.first(get_resp_header(conn, "x-request-id"))
    ]
  end
end
