defmodule WarnWeb.ChatController do
  use Phoenix.Controller, formats: [:json]
  use OpenApiSpex.ControllerSpecs

  require Logger

  alias WarnWeb.Schemas.{ChatCompletionRequest, ChatCompletionResponse, ErrorResponse}

  operation(:create,
    summary: "Create chat completion",
    request_body: {"Chat completion request", "application/json", ChatCompletionRequest},
    responses: [
      ok: {"Chat completion", "application/json", ChatCompletionResponse},
      bad_request: {"Invalid request", "application/json", ErrorResponse},
      not_found: {"Model not found", "application/json", ErrorResponse}
    ]
  )

  def create(conn, %{"stream" => true} = params) do
    model = Map.get(params, "model", "")

    if model_available?(model) do
      conn =
        conn
        |> put_resp_content_type("text/event-stream")
        |> put_resp_header("cache-control", "no-cache")
        |> put_resp_header("connection", "keep-alive")
        |> send_chunked(200)

      on_chunk = fn chunk, %{conn: current_conn, usage: current_usage} ->
        next_usage = extract_stream_usage(chunk) || current_usage

        case Plug.Conn.chunk(current_conn, chunk) do
          {:ok, next_conn} -> {:ok, %{conn: next_conn, usage: next_usage}}
          {:error, reason} -> {:error, reason}
        end
      end

      opts = [
        principal: conn.assigns[:warn_principal],
        request_id: List.first(get_resp_header(conn, "x-request-id"))
      ]

      case Warn.Router.chat_completion_stream(params, %{conn: conn, usage: %{}}, on_chunk, opts) do
        {:ok, %{conn: final_conn}} ->
          final_conn

        {:error, reason} ->
          err_frame =
            "data: " <>
              Jason.encode!(%{error: %{message: format_reason(reason), type: "upstream_error"}}) <>
              "\n\n"

          case Plug.Conn.chunk(conn, err_frame) do
            {:ok, conn} -> conn
            {:error, _} -> conn
          end
      end
    else
      render_error(conn, :model_not_found)
    end
  end

  def create(conn, params) do
    opts =
      [
        principal: conn.assigns[:warn_principal],
        request_id: List.first(get_resp_header(conn, "x-request-id"))
      ] ++ cache_opts(conn)

    case Warn.Router.chat_completion(params, opts) do
      {:ok, response} ->
        conn
        |> maybe_put_cache_header(Warn.Router.last_cache_status())
        |> maybe_put_classifier_headers(Warn.Router.last_classifier_meta())
        |> json(response)

      {:error, reason} ->
        render_error(conn, reason)
    end
  end

  defp model_available?(model) do
    case Warn.Config.fetch_model(model) do
      {:ok, _} ->
        true

      {:error, _} ->
        settings = Warn.Config.classifier_settings()
        settings.enabled and Map.has_key?(settings.routes, model)
    end
  end

  defp maybe_put_classifier_headers(conn, nil), do: conn

  defp maybe_put_classifier_headers(conn, meta) do
    conn
    |> put_resp_header("x-warn-routed-model", to_string(meta.routed_model))
    |> put_resp_header("x-warn-classifier-label", to_string(meta.label))
    |> put_resp_header(
      "x-warn-classifier-confidence",
      :erlang.float_to_binary(meta.confidence * 1.0, decimals: 4)
    )
  end

  defp cache_opts(conn) do
    cc =
      conn
      |> get_req_header("cache-control")
      |> Enum.join(",")
      |> String.downcase()

    [
      no_cache: String.contains?(cc, "no-cache"),
      no_store: String.contains?(cc, "no-store")
    ]
  end

  defp maybe_put_cache_header(conn, nil), do: conn
  defp maybe_put_cache_header(conn, status), do: put_resp_header(conn, "x-warn-cache", status)

  defp extract_stream_usage("data: " <> rest) do
    case Jason.decode(String.trim(rest)) do
      {:ok, %{"usage" => usage}} when is_map(usage) -> usage
      _ -> nil
    end
  end

  defp extract_stream_usage(_), do: nil

  defp render_error(conn, :model_not_found) do
    conn
    |> put_status(404)
    |> json(%{error: %{message: "model not found", type: "invalid_request_error"}})
  end

  defp render_error(conn, :model_not_allowed) do
    conn
    |> put_status(403)
    |> json(%{error: %{message: "model not allowed for this api key", type: "permission_error"}})
  end

  defp render_error(conn, {:upstream_error, status, body}) do
    Logger.warning("upstream chat error status=#{status} body=#{inspect(body)}")

    conn
    |> put_status(status)
    |> json(%{error: %{message: format_upstream(body), type: "upstream_error"}})
  end

  defp render_error(conn, {:guardrail_blocked, message}) do
    conn
    |> put_status(400)
    |> json(%{error: %{message: message, type: "guardrail_blocked"}})
  end

  defp render_error(conn, {:config_error, message}) do
    Logger.warning("chat config error: #{message}")

    conn
    |> put_status(500)
    |> json(%{error: %{message: "provider configuration error", type: "configuration_error"}})
  end

  defp render_error(conn, reason) do
    Logger.warning("chat gateway error: #{inspect(reason)}")

    conn
    |> put_status(502)
    |> json(%{error: %{message: "upstream provider request failed", type: "gateway_error"}})
  end

  defp format_upstream(%{"error" => %{"message" => msg}}) when is_binary(msg), do: msg
  defp format_upstream(_body), do: "upstream provider returned an error"

  defp format_reason({:upstream_error, status, body}),
    do: "upstream #{status}: #{format_upstream(body)}"

  defp format_reason({:guardrail_blocked, message}), do: message
  defp format_reason(:model_not_allowed), do: "model not allowed for this api key"

  defp format_reason(reason) do
    Logger.warning("chat stream error: #{inspect(reason)}")
    "upstream provider request failed"
  end
end
