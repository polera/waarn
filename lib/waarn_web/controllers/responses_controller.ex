defmodule WaarnWeb.ResponsesController do
  use Phoenix.Controller, formats: [:json]
  use OpenApiSpex.ControllerSpecs

  require Logger

  alias WaarnWeb.Schemas.{ErrorResponse, ResponsesRequest, ResponsesResponse}

  operation(:create,
    summary: "Create response (OpenAI Responses API)",
    request_body: {"Responses API request", "application/json", ResponsesRequest},
    responses: [
      ok: {"Response object", "application/json", ResponsesResponse},
      not_found: {"Model not found", "application/json", ErrorResponse}
    ]
  )

  def create(conn, params) do
    chat_params = to_chat_params(params)

    opts = WaarnWeb.ProxyRequest.opts(conn, :openai_responses)

    case Waarn.Router.chat_completion(chat_params, opts) do
      {:ok, chat_resp} ->
        json(conn, to_responses_payload(chat_resp))

      {:error, :model_not_found} ->
        conn
        |> put_status(404)
        |> json(%{error: %{message: "model not found", type: "invalid_request_error"}})

      {:error, :model_not_allowed} ->
        conn
        |> put_status(403)
        |> json(%{
          error: %{message: "model not allowed for this api key", type: "permission_error"}
        })

      {:error, {:guardrail_blocked, message}} ->
        conn
        |> put_status(400)
        |> json(%{error: %{message: message, type: "guardrail_blocked"}})

      {:error, {:upstream_error, status, body}} ->
        Logger.warning("upstream responses error status=#{status} body=#{inspect(body)}")

        msg =
          case body do
            %{"error" => %{"message" => m}} when is_binary(m) -> m
            _ -> "upstream provider returned an error"
          end

        conn
        |> put_status(status)
        |> json(%{error: %{message: msg, type: "upstream_error"}})

      {:error, reason} ->
        Logger.warning("responses gateway error: #{inspect(reason)}")

        conn
        |> put_status(502)
        |> json(%{error: %{message: "upstream provider request failed", type: "gateway_error"}})
    end
  end

  defp to_chat_params(params) do
    instructions =
      case params["instructions"] do
        text when is_binary(text) and text != "" -> [%{"role" => "system", "content" => text}]
        _ -> []
      end

    input_messages =
      case params["input"] do
        text when is_binary(text) -> [%{"role" => "user", "content" => text}]
        list when is_list(list) -> list
        _ -> []
      end

    %{
      "model" => params["model"],
      "messages" => instructions ++ input_messages
    }
    |> maybe_put("temperature", params["temperature"])
    |> maybe_put("top_p", params["top_p"])
    |> maybe_put("max_tokens", params["max_output_tokens"])
    |> maybe_put("tools", params["tools"])
    |> maybe_put("tool_choice", params["tool_choice"])
    |> maybe_put("reasoning", params["reasoning"])
    |> maybe_put(
      "reasoning_effort",
      params["reasoning_effort"] || get_in(params, ["reasoning", "effort"])
    )
  end

  defp to_responses_payload(chat_resp) do
    choice = List.first(chat_resp["choices"] || []) || %{}
    msg = choice["message"] || %{}
    text = msg["content"] || ""
    usage = chat_resp["usage"] || %{}

    output_items =
      []
      |> maybe_append_text_item(text)
      |> append_tool_call_items(msg["tool_calls"] || [])

    %{
      "id" => "resp_" <> (chat_resp["id"] || ""),
      "object" => "response",
      "created_at" => chat_resp["created"],
      "status" => "completed",
      "model" => chat_resp["model"],
      "output" => output_items,
      "output_text" => text,
      "usage" => %{
        "input_tokens" => Map.get(usage, "prompt_tokens", 0),
        "output_tokens" => Map.get(usage, "completion_tokens", 0),
        "total_tokens" => Map.get(usage, "total_tokens", 0)
      }
    }
  end

  defp maybe_append_text_item(items, ""), do: items

  defp maybe_append_text_item(items, text) do
    items ++
      [
        %{
          "type" => "message",
          "role" => "assistant",
          "status" => "completed",
          "content" => [%{"type" => "output_text", "text" => text}]
        }
      ]
  end

  defp append_tool_call_items(items, tool_calls) do
    call_items =
      Enum.map(tool_calls, fn tc ->
        fn_obj = tc["function"] || %{}

        %{
          "type" => "function_call",
          "call_id" => tc["id"],
          "name" => fn_obj["name"],
          "arguments" => fn_obj["arguments"] || "{}"
        }
      end)

    items ++ call_items
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)
end
