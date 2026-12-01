defmodule Waarn.Guardrail.MaxTokens do
  @behaviour Waarn.Guardrail

  @impl true
  def pre_call(params, config) do
    limit = Map.get(config, :max_tokens_limit)
    requested = params["max_tokens"] || params["max_completion_tokens"]

    if is_integer(limit) and is_integer(requested) and requested > limit do
      {:error, {:guardrail_blocked, "requested max_tokens #{requested} exceeds limit #{limit}"}}
    else
      {:ok, params}
    end
  end

  @impl true
  def post_call(response, _config), do: {:ok, response}
end
