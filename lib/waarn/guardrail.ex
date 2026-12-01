defmodule Waarn.Guardrail do
  @callback pre_call(params :: map(), config :: map()) ::
              {:ok, map()} | {:error, {:guardrail_blocked, String.t()}}
  @callback post_call(response :: map(), config :: map()) ::
              {:ok, map()} | {:error, {:guardrail_blocked, String.t()}}

  def run_pre(params) do
    Waarn.Config.guardrails()
    |> Enum.reduce_while({:ok, params}, fn spec, {:ok, acc_params} ->
      case resolve_module(spec.type) do
        nil ->
          {:cont, {:ok, acc_params}}

        mod ->
          case mod.pre_call(acc_params, spec) do
            {:ok, next_params} ->
              {:cont, {:ok, next_params}}

            {:error, {:guardrail_blocked, _} = err} ->
              emit_blocked(spec.type, :pre_call)
              {:halt, {:error, err}}
          end
      end
    end)
  end

  def run_post(response) do
    Waarn.Config.guardrails()
    |> Enum.reduce_while({:ok, response}, fn spec, {:ok, acc_resp} ->
      case resolve_module(spec.type) do
        nil ->
          {:cont, {:ok, acc_resp}}

        mod ->
          case mod.post_call(acc_resp, spec) do
            {:ok, next_resp} ->
              {:cont, {:ok, next_resp}}

            {:error, {:guardrail_blocked, _} = err} ->
              emit_blocked(spec.type, :post_call)
              {:halt, {:error, err}}
          end
      end
    end)
  end

  defp resolve_module(:max_tokens), do: Waarn.Guardrail.MaxTokens
  defp resolve_module(:pii_redaction), do: Waarn.Guardrail.PIIRedaction
  defp resolve_module(mod) when is_atom(mod), do: if(Code.ensure_loaded?(mod), do: mod, else: nil)
  defp resolve_module(_), do: nil

  defp emit_blocked(guardrail, stage) do
    :telemetry.execute(
      [:waarn, :guardrail, :blocked],
      %{count: 1},
      %{guardrail: guardrail, stage: stage}
    )
  end
end
