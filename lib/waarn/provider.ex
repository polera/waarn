defmodule Waarn.Provider do
  @type deployment :: %{
          required(:model_name) => String.t(),
          required(:provider) => atom(),
          required(:model) => String.t(),
          optional(:api_base) => String.t() | nil,
          optional(:api_key) => String.t() | nil,
          optional(:project_id) => String.t() | nil,
          optional(:location) => String.t() | nil,
          optional(:credentials_file) => String.t() | nil,
          optional(:access_token) => String.t() | nil,
          optional(:headers) => map()
        }

  @type error ::
          {:upstream_error, pos_integer(), term()}
          | {:transport_error, term()}
          | {:config_error, String.t()}

  @callback chat_completion(deployment(), map()) :: {:ok, map()} | {:error, error()}
  @callback chat_completion_stream(
              deployment(),
              map(),
              acc,
              (binary(), acc -> {:ok, acc} | {:error, term()})
            ) ::
              {:ok, acc} | {:error, error()}
            when acc: term()
  @callback embeddings(deployment(), map()) :: {:ok, map()} | {:error, error()}
  @callback image_generation(deployment(), map()) :: {:ok, map()} | {:error, error()}
  @callback audio_speech(deployment(), map()) :: {:ok, binary(), String.t()} | {:error, error()}
  @callback audio_transcription(deployment(), map()) :: {:ok, map()} | {:error, error()}
  @callback rerank(deployment(), map()) :: {:ok, map()} | {:error, error()}

  @optional_callbacks image_generation: 2, audio_speech: 2, audio_transcription: 2, rerank: 2
end
