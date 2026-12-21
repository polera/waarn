defmodule WaarnWeb.ModelsController do
  use Phoenix.Controller, formats: [:json]
  use OpenApiSpex.ControllerSpecs

  alias Waarn.Budget.Pricing
  alias WaarnWeb.Schemas.{ModelInfoResponse, ModelListResponse}

  operation(:index,
    summary: "List configured models",
    responses: [
      ok: {"Model list", "application/json", ModelListResponse}
    ]
  )

  operation(:info,
    summary: "List configured model metadata",
    responses: [
      ok: {"Model info list", "application/json", ModelInfoResponse}
    ]
  )

  def index(conn, _params) do
    models =
      Waarn.Config.list_models()
      |> Enum.map(fn deployment ->
        %{
          id: deployment.model_name,
          object: "model",
          owned_by: to_string(deployment.provider)
        }
      end)

    json(conn, %{object: "list", data: models})
  end

  def info(conn, _params) do
    data =
      Waarn.Config.list_models()
      |> Enum.map(&format_model_info/1)

    json(conn, %{data: data})
  end

  defp format_model_info(deployment) do
    %{
      model_name: deployment.model_name,
      litellm_params: %{
        model: "#{deployment.provider}/#{deployment.model}"
      },
      model_info: build_model_info(deployment)
    }
  end

  defp build_model_info(deployment) do
    configured =
      deployment
      |> Map.get(:model_info, %{})
      |> Waarn.Config.normalize_model_info()

    configured
    |> Map.put_new("id", deployment.model_name)
    |> Map.put_new("mode", "chat")
    |> maybe_put_pricing(deployment.model)
    |> maybe_put_reasoning_defaults()
  end

  defp maybe_put_pricing(info, model) do
    if Map.has_key?(info, "input_cost_per_token") or Map.has_key?(info, "output_cost_per_token") do
      info
    else
      case Pricing.lookup(model) do
        {input, output} when input > 0.0 or output > 0.0 ->
          info
          |> Map.put("input_cost_per_token", input / 1_000_000.0)
          |> Map.put("output_cost_per_token", output / 1_000_000.0)

        _ ->
          info
      end
    end
  end

  defp maybe_put_reasoning_defaults(info) do
    case Map.get(info, "reasoning_effort_levels") do
      [_ | _] ->
        params =
          info
          |> Map.get("supported_openai_params", [])
          |> Kernel.++(["reasoning_effort"])
          |> Enum.uniq()

        info
        |> Map.put_new("supports_reasoning", true)
        |> Map.put("supported_openai_params", params)

      _ ->
        info
    end
  end
end
