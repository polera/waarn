defmodule WarnWeb.MessagesController do
  use Phoenix.Controller, formats: [:json]
  use OpenApiSpex.ControllerSpecs

  require Logger

  alias WarnWeb.Schemas.{AnthropicMessageRequest, AnthropicMessageResponse, ErrorResponse}

  operation(:create,
    summary: "Create message (Anthropic Messages API compatibility)",
    request_body: {"Anthropic message request", "application/json", AnthropicMessageRequest},
    responses: [
      ok: {"Anthropic message response", "application/json", AnthropicMessageResponse},
      not_found: {"Model not found", "application/json", ErrorResponse}
    ]
  )

  def create(conn, params) do
    chat_params = to_chat_params(params)

    opts = [
      principal: conn.assigns[:warn_principal],
      request_id: List.first(get_resp_header(conn, "x-request-id"))
    ]

    case Warn.Router.chat_completion(chat_params, opts) do
      {:ok, chat_resp} ->
        json(conn, to_anthropic_payload(chat_resp))

      {:error, :model_not_found} ->
        conn
        |> put_status(404)
        |> json(%{type: "error", error: %{type: "not_found_error", message: "model not found"}})

      {:error, :model_not_allowed} ->
        conn
        |> put_status(403)
        |> json(%{
          type: "error",
          error: %{type: "permission_error", message: "model not allowed for this api key"}
        })

      {:error, {:guardrail_blocked, message}} ->
        conn
        |> put_status(400)
        |> json(%{type: "error", error: %{type: "invalid_request_error", message: message}})

      {:error, {:upstream_error, status, body}} ->
        Logger.warning("upstream messages error status=#{status} body=#{inspect(body)}")

        msg =
          case body do
            %{"error" => %{"message" => m}} when is_binary(m) -> m
            _ -> "upstream provider returned an error"
          end

        conn
        |> put_status(status)
        |> json(%{type: "error", error: %{type: "api_error", message: msg}})

      {:error, reason} ->
        Logger.warning("messages gateway error: #{inspect(reason)}")

        conn
        |> put_status(502)
        |> json(%{
          type: "error",
          error: %{type: "api_error", message: "upstream provider request failed"}
        })
    end
  end

  defp to_chat_params(params) do
    system_msgs =
      case params["system"] do
        text when is_binary(text) and text != "" -> [%{"role" => "system", "content" => text}]
        _ -> []
      end

    messages =
      params
      |> Map.get("messages", [])
      |> Enum.map(&translate_anthropic_message/1)

    %{
      "model" => params["model"],
      "messages" => system_msgs ++ messages
    }
    |> maybe_put("max_tokens", params["max_tokens"])
    |> maybe_put("temperature", params["temperature"])
    |> maybe_put("top_p", params["top_p"])
    |> maybe_put("stop", params["stop_sequences"])
    |> maybe_put("tools", translate_anthropic_tools(params["tools"]))
  end

  defp translate_anthropic_message(%{"role" => role, "content" => content})
       when is_binary(content) do
    %{"role" => role, "content" => content}
  end

  defp translate_anthropic_message(%{"role" => role, "content" => blocks}) when is_list(blocks) do
    text =
      blocks
      |> Enum.filter(&(&1["type"] == "text"))
      |> Enum.map_join("", & &1["text"])

    %{"role" => role, "content" => text}
  end

  defp translate_anthropic_message(msg), do: msg

  defp translate_anthropic_tools(nil), do: nil

  defp translate_anthropic_tools(tools) when is_list(tools) do
    Enum.map(tools, fn tool ->
      %{
        "type" => "function",
        "function" => %{
          "name" => tool["name"],
          "description" => tool["description"] || "",
          "parameters" => tool["input_schema"] || %{"type" => "object"}
        }
      }
    end)
  end

  defp to_anthropic_payload(chat_resp) do
    choice = List.first(chat_resp["choices"] || []) || %{}
    msg = choice["message"] || %{}
    usage = chat_resp["usage"] || %{}

    text_blocks =
      case msg["content"] do
        text when is_binary(text) and text != "" -> [%{"type" => "text", "text" => text}]
        _ -> []
      end

    tool_blocks =
      msg
      |> Map.get("tool_calls", [])
      |> Enum.map(fn tc ->
        fn_obj = tc["function"] || %{}

        input =
          case Jason.decode(fn_obj["arguments"] || "{}") do
            {:ok, map} when is_map(map) -> map
            _ -> %{}
          end

        %{
          "type" => "tool_use",
          "id" => tc["id"],
          "name" => fn_obj["name"],
          "input" => input
        }
      end)

    %{
      "id" => "msg_" <> (chat_resp["id"] || ""),
      "type" => "message",
      "role" => "assistant",
      "model" => chat_resp["model"],
      "content" => text_blocks ++ tool_blocks,
      "stop_reason" => map_finish_reason(choice["finish_reason"]),
      "usage" => %{
        "input_tokens" => Map.get(usage, "prompt_tokens", 0),
        "output_tokens" => Map.get(usage, "completion_tokens", 0)
      }
    }
  end

  defp map_finish_reason("stop"), do: "end_turn"
  defp map_finish_reason("length"), do: "max_tokens"
  defp map_finish_reason("tool_calls"), do: "tool_use"
  defp map_finish_reason(_), do: "end_turn"

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)
end
