defmodule Warn.Budget.Pricing do
  @prices %{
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
    "jev" => {0.042, 0.0}
  }

  def calculate_usd(model, prompt_tokens, completion_tokens) do
    {input_per_m, output_per_m} = lookup(model)

    cost =
      prompt_tokens * input_per_m / 1_000_000.0 +
        completion_tokens * output_per_m / 1_000_000.0

    Float.round(cost, 8)
  end

  def lookup(model) when is_binary(model) do
    case Map.fetch(@prices, model) do
      {:ok, rates} ->
        rates

      :error ->
        Enum.find_value(@prices, {0.0, 0.0}, fn {prefix, rates} ->
          if String.starts_with?(model, prefix), do: rates
        end)
    end
  end

  def lookup(_), do: {0.0, 0.0}
end
