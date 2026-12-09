defmodule Waarn.Sink.V1.Endpoint do
  use Protobuf, enum: true, syntax: :proto3

  field :ENDPOINT_UNSPECIFIED, 0
  field :ENDPOINT_CHAT_COMPLETIONS, 1
  field :ENDPOINT_CHAT_COMPLETIONS_STREAM, 2
  field :ENDPOINT_EMBEDDINGS, 3
  field :ENDPOINT_RERANK, 4
  field :ENDPOINT_AUDIO_TRANSCRIPTION, 5
end

defmodule Waarn.Sink.V1.ApiSurface do
  use Protobuf, enum: true, syntax: :proto3

  field :API_SURFACE_UNSPECIFIED, 0
  field :API_SURFACE_OPENAI_CHAT, 1
  field :API_SURFACE_ANTHROPIC_MESSAGES, 2
  field :API_SURFACE_OPENAI_RESPONSES, 3
  field :API_SURFACE_OPENAI_EMBEDDINGS, 4
end

defmodule Waarn.Sink.V1.Status do
  use Protobuf, enum: true, syntax: :proto3

  field :STATUS_UNSPECIFIED, 0
  field :STATUS_OK, 1
  field :STATUS_ERROR, 2
  field :STATUS_GUARDRAIL_BLOCKED, 3
end

defmodule Waarn.Sink.V1.Attribution do
  use Protobuf, syntax: :proto3

  field :organization_id, 1, type: :bytes
  field :team_id, 2, type: :bytes
  field :user_id, 3, type: :bytes
  field :api_key_id, 4, type: :bytes
  field :agent_harness, 5, type: :string
  field :agent_version, 6, type: :string
end

defmodule Waarn.Sink.V1.ClassifierMeta do
  use Protobuf, syntax: :proto3

  field :label, 1, type: :string
  field :confidence, 2, type: :float
  field :routed_model, 3, type: :string
end

defmodule Waarn.Sink.V1.Routing do
  use Protobuf, syntax: :proto3

  field :requested_model, 1, type: :string
  field :model_name, 2, type: :string
  field :provider, 3, type: :string
  field :provider_model, 4, type: :string
  field :classifier, 5, type: Waarn.Sink.V1.ClassifierMeta
end

defmodule Waarn.Sink.V1.Usage do
  use Protobuf, syntax: :proto3

  field :prompt_tokens, 1, type: :uint32
  field :completion_tokens, 2, type: :uint32
  field :total_tokens, 3, type: :uint32
  field :spend_microusd, 4, type: :uint64
end

defmodule Waarn.Sink.V1.PromptResponseEvent do
  use Protobuf, syntax: :proto3

  field :schema_version, 1, type: :uint32
  field :event_id, 2, type: :bytes
  field :request_id, 3, type: :string
  field :timestamp_us, 4, type: :int64
  field :endpoint, 5, type: Waarn.Sink.V1.Endpoint, enum: true
  field :api_surface, 6, type: Waarn.Sink.V1.ApiSurface, enum: true
  field :stream, 7, type: :bool
  field :status, 8, type: Waarn.Sink.V1.Status, enum: true
  field :cached, 9, type: :bool
  field :latency_ms, 10, type: :uint32
  field :attribution, 11, type: Waarn.Sink.V1.Attribution
  field :routing, 12, type: Waarn.Sink.V1.Routing
  field :usage, 13, type: Waarn.Sink.V1.Usage
  field :request_json, 14, type: :bytes
  field :response_json, 15, type: :bytes
  field :error_detail, 16, type: :string
  field :truncated, 17, type: :bool
end
