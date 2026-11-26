defmodule Warn.Guardrail.PIIRedaction do
  @behaviour Warn.Guardrail

  @email_regex ~r/[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}/
  @ssn_regex ~r/\b\d{3}-\d{2}-\d{4}\b/
  @cc_regex ~r/\b(?:\d[ -]*?){13,16}\b/

  @impl true
  def pre_call(params, config) do
    if Map.get(config, :redact_input, true) do
      updated =
        case params["messages"] do
          messages when is_list(messages) ->
            Map.put(params, "messages", Enum.map(messages, &redact_message/1))

          _ ->
            params
        end

      {:ok, updated}
    else
      {:ok, params}
    end
  end

  @impl true
  def post_call(response, config) do
    if Map.get(config, :redact_output, true) do
      updated =
        case response["choices"] do
          choices when is_list(choices) ->
            Map.put(response, "choices", Enum.map(choices, &redact_choice/1))

          _ ->
            response
        end

      {:ok, updated}
    else
      {:ok, response}
    end
  end

  def redact_text(text) when is_binary(text) do
    text
    |> String.replace(@email_regex, "[REDACTED_EMAIL]")
    |> String.replace(@ssn_regex, "[REDACTED_SSN]")
    |> String.replace(@cc_regex, "[REDACTED_CC]")
  end

  def redact_text(other), do: other

  defp redact_message(%{"content" => content} = msg) when is_binary(content) do
    Map.put(msg, "content", redact_text(content))
  end

  defp redact_message(%{"content" => parts} = msg) when is_list(parts) do
    redacted =
      Enum.map(parts, fn
        %{"type" => "text", "text" => text} = part -> Map.put(part, "text", redact_text(text))
        part -> part
      end)

    Map.put(msg, "content", redacted)
  end

  defp redact_message(msg), do: msg

  defp redact_choice(%{"message" => %{"content" => content} = msg} = choice)
       when is_binary(content) do
    Map.put(choice, "message", Map.put(msg, "content", redact_text(content)))
  end

  defp redact_choice(choice), do: choice
end
