defmodule Waarn.Sink.EventTest do
  use ExUnit.Case, async: true

  alias Waarn.Sink.Event
  alias Waarn.Sink.V1.PromptResponseEvent

  test "encodes and round-trips Protobuf payload with 16-byte UUIDs and headers" do
    org_id = Ecto.UUID.generate()
    team_id = Ecto.UUID.generate()
    user_id = Ecto.UUID.generate()
    key_id = Ecto.UUID.generate()
    event_id = Ecto.UUID.generate()

    event = %{
      event_id: event_id,
      request_id: "req-proto-1",
      timestamp: ~U[2026-12-08 12:00:00.123456Z],
      endpoint: :chat_completions,
      api_surface: :openai_chat,
      stream: false,
      status: :ok,
      cached: false,
      latency_ms: 145,
      attribution: %{
        organization_id: org_id,
        team_id: team_id,
        user_id: user_id,
        api_key_id: key_id,
        agent_harness: "OpenCode",
        agent_version: "1.2.0"
      },
      routing: %{
        requested_model: "auto",
        model_name: "gpt-4o-mini",
        provider: :openai,
        provider_model: "gpt-4o-mini",
        classifier: %{label: "code", confidence: 0.92, routed_model: "gpt-4o-mini"}
      },
      usage: %{
        prompt_tokens: 120,
        completion_tokens: 45,
        total_tokens: 165,
        spend_microusd: 425
      },
      request: %{
        "model" => "auto",
        "api_key" => "sk-should-be-stripped",
        "messages" => [%{"role" => "user", "content" => "hello"}]
      },
      response: %{
        "id" => "chatcmpl-1",
        "choices" => [%{"message" => %{"role" => "assistant", "content" => "world"}}]
      }
    }

    sink_config = %{
      format: :protobuf,
      partition_key: :organization_id,
      max_payload_bytes: 262_144,
      strip_media: true
    }

    assert {:ok, record} = Event.encode(event, sink_config)
    assert record.key == org_id
    assert record.byte_size == byte_size(record.value)

    headers = Map.new(record.headers)
    assert headers["content-type"] == "application/x-protobuf"
    assert headers["x-waarn-proto-type"] == "waarn.sink.v1.PromptResponseEvent"
    assert headers["x-waarn-schema-version"] == "1"
    assert headers["x-request-id"] == "req-proto-1"
    assert headers["x-waarn-organization-id"] == org_id

    decoded = Protobuf.decode(record.value, PromptResponseEvent)
    assert decoded.schema_version == 1
    assert byte_size(decoded.event_id) == 16
    assert {:ok, ^event_id} = Ecto.UUID.load(decoded.event_id)
    assert decoded.request_id == "req-proto-1"
    assert decoded.endpoint == :ENDPOINT_CHAT_COMPLETIONS
    assert decoded.api_surface == :API_SURFACE_OPENAI_CHAT
    assert decoded.status == :STATUS_OK
    assert decoded.latency_ms == 145
    assert decoded.truncated == false

    assert {:ok, ^org_id} = Ecto.UUID.load(decoded.attribution.organization_id)
    assert {:ok, ^team_id} = Ecto.UUID.load(decoded.attribution.team_id)
    assert {:ok, ^user_id} = Ecto.UUID.load(decoded.attribution.user_id)
    assert {:ok, ^key_id} = Ecto.UUID.load(decoded.attribution.api_key_id)
    assert decoded.attribution.agent_harness == "OpenCode"

    assert decoded.routing.requested_model == "auto"
    assert decoded.routing.model_name == "gpt-4o-mini"
    assert decoded.routing.provider == "openai"
    assert decoded.routing.classifier.label == "code"
    assert_in_delta decoded.routing.classifier.confidence, 0.92, 0.001

    assert decoded.usage.prompt_tokens == 120
    assert decoded.usage.completion_tokens == 45
    assert decoded.usage.total_tokens == 165
    assert decoded.usage.spend_microusd == 425

    decoded_req = Jason.decode!(decoded.request_json)
    refute Map.has_key?(decoded_req, "api_key")
    assert decoded_req["model"] == "auto"
  end

  test "encodes JSON format and strips base64 data URIs when strip_media is true" do
    image_data = "data:image/png;base64," <> String.duplicate("A", 100)

    event = %{
      request_id: "req-json-1",
      endpoint: :chat_completions,
      api_surface: :openai_chat,
      status: :ok,
      attribution: %{user_id: "user-42"},
      routing: %{model_name: "gpt-4o"},
      request: %{
        "messages" => [
          %{
            "role" => "user",
            "content" => [%{"type" => "image_url", "image_url" => %{"url" => image_data}}]
          }
        ]
      },
      response: %{"id" => "chatcmpl-2"}
    }

    assert {:ok, record} =
             Event.encode(event, %{format: :json, partition_key: :user_id, strip_media: true})

    assert record.key == "user-42"
    headers = Map.new(record.headers)
    assert headers["content-type"] == "application/json"
    refute Map.has_key?(headers, "x-waarn-proto-type")

    decoded = Jason.decode!(record.value)
    assert decoded["request_id"] == "req-json-1"
    [msg] = decoded["request"]["messages"]
    [part] = msg["content"]
    assert part["image_url"]["url"] == "[stripped-media:image/png:100B]"
  end

  test "truncates oversized UTF-8 payloads cleanly without splitting multibyte characters" do
    long_text = String.duplicate("é", 200)

    event = %{
      request_id: "req-trunc-1",
      endpoint: :chat_completions,
      status: :ok,
      request: %{"prompt" => long_text},
      response: %{"ok" => true}
    }

    assert {:ok, record} =
             Event.encode(event, %{
               format: :protobuf,
               max_payload_bytes: 64,
               partition_key: :random
             })

    assert record.key == nil
    decoded = Protobuf.decode(record.value, PromptResponseEvent)
    assert decoded.truncated == true
    assert byte_size(decoded.request_json) <= 64
    assert String.valid?(decoded.request_json)
  end
end
