defmodule Waarn.Provider.OpenAI do
  @behaviour Waarn.Provider

  @default_base_url "https://api.openai.com/v1"
  @max_upload_bytes 25 * 1024 * 1024

  @impl true
  def chat_completion(deployment, params) do
    url = endpoint_url(deployment, "/chat/completions")
    body = params |> Map.put("model", deployment.model) |> Map.put("stream", false)

    case Waarn.Security.pinned_post(url, req_options(deployment, json: body)) do
      {:ok, %Req.Response{status: status, body: resp_body}} when status in 200..299 ->
        {:ok, rewrite_model(resp_body, deployment.model_name)}

      {:ok, %Req.Response{status: status, body: resp_body}} ->
        {:error, {:upstream_error, status, resp_body}}

      {:error, reason} ->
        {:error, {:transport_error, reason}}
    end
  end

  @impl true
  def chat_completion_stream(deployment, params, acc, on_chunk) when is_function(on_chunk, 2) do
    url = endpoint_url(deployment, "/chat/completions")

    body =
      params
      |> Map.put("model", deployment.model)
      |> Map.put("stream", true)
      |> Map.put_new("stream_options", %{"include_usage" => true})

    into_fun = fn {:data, chunk}, {req, resp} ->
      if resp.status in 200..299 do
        buffer = Req.Response.get_private(resp, :sse_buffer, "") <> chunk
        current_acc = Req.Response.get_private(resp, :stream_acc, acc)
        {events, rest} = split_sse_events(buffer)

        result =
          Enum.reduce_while(events, {:ok, current_acc}, fn event, {:ok, inner_acc} ->
            rewritten = rewrite_sse_event(event, deployment.model_name)

            case on_chunk.(rewritten, inner_acc) do
              {:ok, next_acc} -> {:cont, {:ok, next_acc}}
              {:error, reason} -> {:halt, {:error, reason}}
            end
          end)

        resp = Req.Response.put_private(resp, :sse_buffer, rest)

        case result do
          {:ok, next_acc} ->
            {:cont, {req, Req.Response.put_private(resp, :stream_acc, next_acc)}}

          {:error, _} ->
            {:halt, {req, resp}}
        end
      else
        err_body = Req.Response.get_private(resp, :error_body, "") <> chunk
        {:cont, {req, Req.Response.put_private(resp, :error_body, err_body)}}
      end
    end

    case Waarn.Security.pinned_post(url, req_options(deployment, json: body, into: into_fun)) do
      {:ok, %Req.Response{status: status} = resp} when status in 200..299 ->
        {:ok, Req.Response.get_private(resp, :stream_acc, acc)}

      {:ok, %Req.Response{status: status} = resp} ->
        raw = Req.Response.get_private(resp, :error_body, "")
        {:error, {:upstream_error, status, decode_json_or_raw(raw)}}

      {:error, reason} ->
        {:error, {:transport_error, reason}}
    end
  end

  @impl true
  def embeddings(deployment, params) do
    url = endpoint_url(deployment, "/embeddings")
    body = Map.put(params, "model", deployment.model)

    case Waarn.Security.pinned_post(url, req_options(deployment, json: body)) do
      {:ok, %Req.Response{status: status, body: resp_body}} when status in 200..299 ->
        {:ok, rewrite_model(resp_body, deployment.model_name)}

      {:ok, %Req.Response{status: status, body: resp_body}} ->
        {:error, {:upstream_error, status, resp_body}}

      {:error, reason} ->
        {:error, {:transport_error, reason}}
    end
  end

  @impl true
  def image_generation(deployment, params) do
    url = endpoint_url(deployment, "/images/generations")
    body = Map.put(params, "model", deployment.model)

    case Waarn.Security.pinned_post(url, req_options(deployment, json: body)) do
      {:ok, %Req.Response{status: status, body: resp_body}} when status in 200..299 ->
        {:ok, resp_body}

      {:ok, %Req.Response{status: status, body: resp_body}} ->
        {:error, {:upstream_error, status, resp_body}}

      {:error, reason} ->
        {:error, {:transport_error, reason}}
    end
  end

  @impl true
  def audio_speech(deployment, params) do
    url = endpoint_url(deployment, "/audio/speech")
    body = Map.put(params, "model", deployment.model)

    case Waarn.Security.pinned_post(url, req_options(deployment, json: body, decode_body: false)) do
      {:ok, %Req.Response{status: status, body: resp_body} = resp} when status in 200..299 ->
        content_type =
          resp
          |> Req.Response.get_header("content-type")
          |> List.first() || "audio/mpeg"

        {:ok, resp_body, content_type}

      {:ok, %Req.Response{status: status, body: resp_body}} ->
        {:error, {:upstream_error, status, decode_json_or_raw(resp_body)}}

      {:error, reason} ->
        {:error, {:transport_error, reason}}
    end
  end

  @impl true
  def audio_transcription(deployment, params) do
    url = endpoint_url(deployment, "/audio/transcriptions")

    with {:ok, form} <- build_transcription_multipart(deployment.model, params) do
      case Waarn.Security.pinned_post(url, req_options(deployment, form_multipart: form)) do
        {:ok, %Req.Response{status: status, body: resp_body}} when status in 200..299 ->
          {:ok, if(is_map(resp_body), do: resp_body, else: %{"text" => resp_body})}

        {:ok, %Req.Response{status: status, body: resp_body}} ->
          {:error, {:upstream_error, status, resp_body}}

        {:error, reason} ->
          {:error, {:transport_error, reason}}
      end
    end
  end

  @impl true
  def rerank(deployment, params) do
    url = endpoint_url(deployment, "/rerank")
    body = Map.put(params, "model", deployment.model)

    case Waarn.Security.pinned_post(url, req_options(deployment, json: body)) do
      {:ok, %Req.Response{status: status, body: resp_body}} when status in 200..299 ->
        {:ok, resp_body}

      {:ok, %Req.Response{status: status, body: resp_body}} ->
        {:error, {:upstream_error, status, resp_body}}

      {:error, reason} ->
        {:error, {:transport_error, reason}}
    end
  end

  defp build_transcription_multipart(model, params) do
    base = [{"model", model}]

    with {:ok, file_part} <- read_upload_part(params["file"]) do
      optional =
        ["language", "prompt", "response_format", "temperature"]
        |> Enum.flat_map(fn key ->
          case params[key] do
            nil -> []
            val -> [{key, to_string(val)}]
          end
        end)

      {:ok, base ++ file_part ++ optional}
    end
  end

  defp read_upload_part(%Plug.Upload{path: path, filename: filename, content_type: ct}) do
    case File.stat(path) do
      {:ok, %{size: size}} when size <= @max_upload_bytes ->
        case File.read(path) do
          {:ok, data} ->
            {:ok, [{:file, {data, filename: filename, content_type: ct || "audio/mpeg"}}]}

          {:error, _} ->
            {:error, {:invalid_request, "failed to read uploaded file"}}
        end

      {:ok, _} ->
        {:error, {:invalid_request, "uploaded file exceeds maximum allowed size"}}

      {:error, _} ->
        {:error, {:invalid_request, "uploaded file unavailable"}}
    end
  end

  defp read_upload_part(binary) when is_binary(binary) do
    if byte_size(binary) <= @max_upload_bytes do
      {:ok, [{:file, {binary, filename: "audio.mp3", content_type: "audio/mpeg"}}]}
    else
      {:error, {:invalid_request, "uploaded file exceeds maximum allowed size"}}
    end
  end

  defp read_upload_part(_), do: {:ok, []}

  defp endpoint_url(deployment, path) do
    base =
      case deployment[:api_base] do
        nil -> @default_base_url
        "" -> @default_base_url
        custom -> String.trim_trailing(custom, "/")
      end

    base <> path
  end

  defp req_options(deployment, extra) do
    headers =
      deployment
      |> Map.get(:headers, %{})
      |> Enum.map(fn {k, v} -> {to_string(k), to_string(v)} end)
      |> maybe_add_auth(deployment[:api_key])

    [
      finch: [name: Waarn.Finch],
      headers: headers,
      receive_timeout: 120_000,
      retry: false,
      redirect: false
    ] ++ extra
  end

  defp maybe_add_auth(headers, nil), do: headers
  defp maybe_add_auth(headers, ""), do: headers
  defp maybe_add_auth(headers, api_key), do: [{"authorization", "Bearer #{api_key}"} | headers]

  defp rewrite_model(body, model_name) when is_map(body) do
    Map.put(body, "model", model_name)
  end

  defp rewrite_model(body, _model_name), do: body

  defp split_sse_events(buffer) do
    normalized = String.replace(buffer, "\r\n", "\n")
    parts = String.split(normalized, "\n\n")

    case parts do
      [only] -> {[], only}
      many -> {Enum.slice(many, 0..-2//1), List.last(many)}
    end
  end

  defp rewrite_sse_event(event, model_name) do
    case String.trim(event) do
      "data: [DONE]" ->
        "data: [DONE]\n\n"

      "data: " <> json_str ->
        case Jason.decode(json_str) do
          {:ok, decoded} when is_map(decoded) ->
            "data: " <> Jason.encode!(Map.put(decoded, "model", model_name)) <> "\n\n"

          _ ->
            event <> "\n\n"
        end

      _ ->
        event <> "\n\n"
    end
  end

  defp decode_json_or_raw(raw) do
    case Jason.decode(raw) do
      {:ok, decoded} -> decoded
      _ -> raw
    end
  end
end
