defmodule Waarn.Budget.Pricing do
  @prices %{
    "gpt-6-luna" => {0.10, 0.50},
    "gemini-4-hydrogen" => {1.50, 7.50},
    "claude-sonnet-5-5" => {2.00, 10.00},
    "global.anthropic.claude-sonnet-5-5" => {2.00, 10.00},
    "gpt-4o" => {2.50, 10.00},
    "gpt-4o-mini" => {0.15, 0.60},
    "o3-mini" => {1.10, 4.40},
    "text-embedding-3-small" => {0.02, 0.0},
    "text-embedding-3-large" => {0.13, 0.0},
    "gemini-2.5-flash" => {0.15, 0.60},
    "gemini-2.5-pro" => {1.25, 10.00},
    "text-embedding-004" => {0.025, 0.0},
    "claude-sonnet-4" => {3.00, 15.00},
    "claude-3-5-sonnet" => {3.00, 15.00},
    "claude-3-5-haiku" => {0.80, 4.00},
    "anthropic.claude-3-5-sonnet" => {3.00, 15.00},
    "amazon.titan-embed-text" => {0.02, 0.0},
    "jev" => {0.042, 0.0},
    "gemini-decision" => {0.10, 0.0}
  }

  def calculate_usd(model, prompt_tokens, completion_tokens) do
    {input_per_m, output_per_m} = lookup(model)

    cost =
      prompt_tokens * input_per_m / 1_000_000.0 +
        completion_tokens * output_per_m / 1_000_000.0

    Float.round(cost, 8)
  end

  def lookup(model) when is_binary(model) do
    case lookup_direct(model) do
      {:ok, rates} ->
        rates

      :error ->
        case String.split(model, "/", parts: 2) do
          [_vendor, bare] ->
            case lookup_direct(bare) do
              {:ok, rates} -> rates
              :error -> {0.0, 0.0}
            end

          _ ->
            {0.0, 0.0}
        end
    end
  end

  def lookup(_), do: {0.0, 0.0}

  defp lookup_direct(model) do
    case Map.fetch(@prices, model) do
      {:ok, rates} ->
        {:ok, rates}

      :error ->
        @prices
        |> Enum.sort_by(fn {prefix, _} -> byte_size(prefix) end, :desc)
        |> Enum.find_value(:error, fn {prefix, rates} ->
          if String.starts_with?(model, prefix), do: {:ok, rates}
        end)
    end
  end
end
