defmodule Waarn.Provider.OpenRouter do
  @behaviour Waarn.Provider

  alias Waarn.Provider.OpenAI

  @default_base_url "https://openrouter.ai/api/v1"

  @impl true
  def chat_completion(deployment, params) do
    OpenAI.chat_completion(prepare_deployment(deployment), prepare_params(params))
  end

  @impl true
  def chat_completion_stream(deployment, params, acc, on_chunk) when is_function(on_chunk, 2) do
    OpenAI.chat_completion_stream(
      prepare_deployment(deployment),
      prepare_params(params),
      acc,
      on_chunk
    )
  end

  @impl true
  def embeddings(deployment, params) do
    OpenAI.embeddings(prepare_deployment(deployment), params)
  end

  @impl true
  def image_generation(deployment, params) do
    OpenAI.image_generation(prepare_deployment(deployment), params)
  end

  @impl true
  def audio_speech(deployment, params) do
    OpenAI.audio_speech(prepare_deployment(deployment), params)
  end

  @impl true
  def audio_transcription(deployment, params) do
    OpenAI.audio_transcription(prepare_deployment(deployment), params)
  end

  @impl true
  def rerank(deployment, params) do
    OpenAI.rerank(prepare_deployment(deployment), params)
  end

  def default_base_url, do: @default_base_url

  defp prepare_params(params) do
    Map.put_new(params, "usage", %{"include" => true})
  end

  defp prepare_deployment(deployment) do
    api_base =
      case deployment[:api_base] do
        val when is_binary(val) and val != "" -> val
        _ -> @default_base_url
      end

    api_key =
      case deployment[:api_key] do
        val when is_binary(val) and val != "" -> val
        _ -> System.get_env("OPENROUTER_API_KEY")
      end

    headers =
      deployment
      |> Map.get(:headers, %{})
      |> maybe_put_header("http-referer", System.get_env("OPENROUTER_SITE_URL"))
      |> maybe_put_header("x-title", System.get_env("OPENROUTER_APP_NAME"))

    deployment
    |> Map.put(:api_base, api_base)
    |> Map.put(:api_key, api_key)
    |> Map.put(:headers, headers)
  end

  defp maybe_put_header(headers, _key, nil), do: headers
  defp maybe_put_header(headers, _key, ""), do: headers

  defp maybe_put_header(headers, key, value) do
    already_set? =
      Enum.any?(headers, fn {k, _} -> String.downcase(to_string(k)) == key end)

    if already_set?, do: headers, else: Map.put(headers, key, value)
  end
end
