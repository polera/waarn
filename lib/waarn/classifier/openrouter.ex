defmodule Waarn.Classifier.OpenRouter do
  alias Waarn.Classifier.Questions

  @default_base_url "https://openrouter.ai/api/v1"
  @default_model "google/gemini-decision-2"

  def classify(state, route, settings) do
    api_key = Waarn.Credentials.resolve_classifier_api_key(settings)

    if is_nil(api_key) or api_key == "" do
      {:error, {:config_error, "missing OPENROUTER_API_KEY for openrouter classifier"}}
    else
      url = endpoint_url(settings[:api_base])
      model = resolve_model(settings[:model])

      case Waarn.Security.validate_upstream_url(url) do
        :ok ->
          req_opts = [
            finch: [name: Waarn.Finch],
            headers: build_headers(api_key),
            json: %{
              "model" => model,
              "state" => state,
              "questions" => Questions.build(route)
            },
            receive_timeout: settings[:timeout_ms] || 750,
            retry: false,
            redirect: false
          ]

          case Waarn.Security.pinned_post(url, req_opts) do
            {:ok, %Req.Response{status: status, body: body}} when status in 200..299 ->
              parse_response(body, route, model)

            {:ok, %Req.Response{status: status, body: body}} ->
              {:error, {:upstream_error, status, body}}

            {:error, reason} ->
              {:error, {:transport_error, reason}}
          end

        {:error, reason} ->
          {:error, {:config_error, "invalid classifier url: #{reason}"}}
      end
    end
  end

  defp build_headers(api_key) do
    [{"authorization", "Bearer #{api_key}"}]
    |> maybe_put_header("http-referer", System.get_env("OPENROUTER_SITE_URL"))
    |> maybe_put_header("x-title", System.get_env("OPENROUTER_APP_NAME"))
  end

  defp maybe_put_header(headers, _name, nil), do: headers
  defp maybe_put_header(headers, _name, ""), do: headers
  defp maybe_put_header(headers, name, value), do: headers ++ [{name, value}]

  defp parse_response(%{"answers" => answers} = body, route, model) when is_map(answers) do
    with %{"type" => "choice", "choice" => label} = route_answer <- answers["route"],
         true <- is_binary(label) and Map.has_key?(route.criteria || %{}, label),
         {:ok, confidence} <- extract_confidence(route_answer, label),
         {:ok, nouls} <- parse_nouls(answers, route) do
      usage = body["usage"] || %{}

      usage_map = %{
        "input_tokens" => token_count(usage, "input_tokens"),
        "output_tokens" => token_count(usage, "output_tokens")
      }

      usage_map =
        case usage["cost"] do
          cost when is_number(cost) and cost >= 0 -> Map.put(usage_map, "cost", cost * 1.0)
          _ -> usage_map
        end

      {:ok,
       %{
         model: body["model"] || model,
         label: label,
         confidence: confidence * 1.0,
         probabilities: route_answer["probabilities"] || %{},
         nouls: nouls,
         usage: usage_map
       }}
    else
      _ -> {:error, {:invalid_response, body}}
    end
  end

  defp parse_response(body, _route, _model), do: {:error, {:invalid_response, body}}

  defp extract_confidence(%{"confidence" => confidence}, _label) do
    if probability?(confidence), do: {:ok, confidence}, else: :error
  end

  defp extract_confidence(%{"probabilities" => probs}, label) when is_map(probs) do
    case Map.get(probs, label) do
      confidence -> if probability?(confidence), do: {:ok, confidence}, else: :error
    end
  end

  defp extract_confidence(_, _), do: :error

  defp parse_nouls(answers, route) do
    route
    |> Map.get(:guardrail_nouls, %{})
    |> Enum.reduce_while({:ok, %{}}, fn {name, _}, {:ok, nouls} ->
      key = to_string(name)

      case answers[key] do
        %{"type" => "noul", "noul" => score} ->
          if probability?(score) do
            {:cont, {:ok, Map.put(nouls, key, score * 1.0)}}
          else
            {:halt, :error}
          end

        _ ->
          {:halt, :error}
      end
    end)
  end

  defp probability?(value), do: is_number(value) and value >= 0 and value <= 1

  defp token_count(usage, key) when is_map(usage) do
    case usage[key] do
      count when is_integer(count) and count >= 0 -> count
      _ -> 0
    end
  end

  defp token_count(_, _), do: 0

  defp resolve_model(model) when is_binary(model) do
    case String.trim(model) do
      "" -> @default_model
      val -> val
    end
  end

  defp resolve_model(_), do: @default_model

  defp endpoint_url(base) when base in [nil, ""], do: @default_base_url <> "/decisions"
  defp endpoint_url(base), do: String.trim_trailing(base, "/") <> "/decisions"
end
