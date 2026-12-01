defmodule Waarn.Guardrail.PIIRedaction do
  @behaviour Waarn.Guardrail

  @email_regex ~r/[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}/
  @ssn_regex ~r/\b\d{3}-\d{2}-\d{4}\b/
  @cc_regex ~r/\b\d{4}(?:[ -]?\d{4}){2,3}\b/

  @impl true
  def pre_call(params, config) do
    if Map.get(config, :redact_input, true) do
      updated =
        params
        |> maybe_redact_messages()
        |> maybe_redact_input()
        |> maybe_redact_prompt()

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
    |> redact_credit_cards()
  end

  def redact_text(other), do: other

  def redact_sse_chunk("data: " <> rest = chunk) do
    trimmed = String.trim(rest)

    if trimmed == "[DONE]" do
      chunk
    else
      case Jason.decode(trimmed) do
        {:ok, %{"choices" => choices} = payload} when is_list(choices) ->
          redacted_choices = Enum.map(choices, &redact_stream_choice/1)
          "data: " <> Jason.encode!(Map.put(payload, "choices", redacted_choices)) <> "\n\n"

        _ ->
          chunk
      end
    end
  end

  def redact_sse_chunk(chunk), do: chunk

  defp redact_credit_cards(text) do
    Regex.replace(@cc_regex, text, fn match ->
      digits = String.replace(match, ~r/[^0-9]/, "")

      if byte_size(digits) in 13..16 and valid_luhn?(digits) do
        "[REDACTED_CC]"
      else
        match
      end
    end)
  end

  defp valid_luhn?(digits) do
    sum =
      digits
      |> String.graphemes()
      |> Enum.reverse()
      |> Enum.with_index()
      |> Enum.reduce(0, fn {ch, idx}, acc ->
        d = String.to_integer(ch)

        val =
          if rem(idx, 2) == 1 do
            doubled = d * 2
            if doubled > 9, do: doubled - 9, else: doubled
          else
            d
          end

        acc + val
      end)

    rem(sum, 10) == 0
  end

  defp maybe_redact_messages(%{"messages" => messages} = params) when is_list(messages) do
    Map.put(params, "messages", Enum.map(messages, &redact_message/1))
  end

  defp maybe_redact_messages(params), do: params

  defp maybe_redact_input(%{"input" => input} = params) when is_binary(input) do
    Map.put(params, "input", redact_text(input))
  end

  defp maybe_redact_input(%{"input" => inputs} = params) when is_list(inputs) do
    redacted =
      Enum.map(inputs, fn
        item when is_binary(item) -> redact_text(item)
        item when is_map(item) -> redact_message(item)
        item -> item
      end)

    Map.put(params, "input", redacted)
  end

  defp maybe_redact_input(params), do: params

  defp maybe_redact_prompt(%{"prompt" => prompt} = params) when is_binary(prompt) do
    Map.put(params, "prompt", redact_text(prompt))
  end

  defp maybe_redact_prompt(params), do: params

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

  defp redact_choice(%{"message" => msg} = choice) when is_map(msg) do
    msg =
      case msg["content"] do
        content when is_binary(content) -> Map.put(msg, "content", redact_text(content))
        _ -> msg
      end

    msg =
      case msg["tool_calls"] do
        calls when is_list(calls) ->
          Map.put(msg, "tool_calls", Enum.map(calls, &redact_tool_call/1))

        _ ->
          msg
      end

    Map.put(choice, "message", msg)
  end

  defp redact_choice(choice), do: choice

  defp redact_stream_choice(%{"delta" => delta} = choice) when is_map(delta) do
    delta =
      case delta["content"] do
        content when is_binary(content) -> Map.put(delta, "content", redact_text(content))
        _ -> delta
      end

    delta =
      case delta["tool_calls"] do
        calls when is_list(calls) ->
          Map.put(delta, "tool_calls", Enum.map(calls, &redact_tool_call/1))

        _ ->
          delta
      end

    Map.put(choice, "delta", delta)
  end

  defp redact_stream_choice(choice), do: choice

  defp redact_tool_call(%{"function" => %{"arguments" => args} = func} = call)
       when is_binary(args) do
    Map.put(call, "function", Map.put(func, "arguments", redact_text(args)))
  end

  defp redact_tool_call(call), do: call
end
