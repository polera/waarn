defmodule Waarn.Classifier.Jev do
  @default_base_url "https://api.typesafe.ai"
  @default_model "jev-latest"

  def classify(state, route, settings) do
    api_key = Waarn.Credentials.resolve_classifier_api_key(settings)

    if is_nil(api_key) or api_key == "" do
      {:error, {:config_error, "missing TYPESAFE_API_KEY for jev classifier"}}
    else
      url = endpoint_url(settings[:api_base])

      case Waarn.Security.validate_upstream_url(url) do
        :ok ->
          model = resolve_model(settings[:model])
          timeout_ms = settings[:timeout_ms] || 750

          body = %{
            "model" => model,
            "state" => state,
            "questions" => Waarn.Classifier.Questions.build(route)
          }

          req_opts = [
            finch: [name: Waarn.Finch],
            headers: [{"authorization", "Bearer #{api_key}"}],
            json: body,
            receive_timeout: timeout_ms,
            retry: false,
            redirect: false
          ]

          case Waarn.Security.pinned_post(url, req_opts) do
            {:ok, %Req.Response{status: status, body: resp_body}} when status in 200..299 ->
              parse_response(resp_body, route)

            {:ok, %Req.Response{status: status, body: resp_body}} ->
              {:error, {:upstream_error, status, resp_body}}

            {:error, reason} ->
              {:error, {:transport_error, reason}}
          end

        {:error, reason} ->
          {:error, {:config_error, "invalid classifier url: #{reason}"}}
      end
    end
  end

  defp parse_response(%{"answers" => answers} = resp_body, route) when is_map(answers) do
    route_answer = Map.get(answers, "route") || %{}

    nouls =
      route
      |> Map.get(:guardrail_nouls, %{})
      |> Map.new(fn {name, _spec} ->
        key = to_string(name)
        score = get_in(answers, [key, "noul"]) || 0.0
        {key, score * 1.0}
      end)

    {:ok,
     %{
       model: resp_body["model"] || "jev",
       label: route_answer["choice"],
       confidence: (route_answer["confidence"] || 0.0) * 1.0,
       probabilities: route_answer["probabilities"] || %{},
       nouls: nouls,
       usage: resp_body["usage"] || %{}
     }}
  end

  defp parse_response(other, _route), do: {:error, {:invalid_response, other}}

  defp resolve_model(model) when is_binary(model) do
    case String.trim(model) do
      "" -> @default_model
      val -> val
    end
  end

  defp resolve_model(_), do: @default_model

  defp endpoint_url(nil), do: @default_base_url <> "/v1/systemone"
  defp endpoint_url(""), do: @default_base_url <> "/v1/systemone"
  defp endpoint_url(base), do: String.trim_trailing(base, "/") <> "/v1/systemone"
end
