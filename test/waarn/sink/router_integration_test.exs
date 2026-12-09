defmodule Waarn.Sink.RouterIntegrationTest do
  use ExUnit.Case, async: false

  alias Waarn.{Cache, Config, Router}
  alias Waarn.Sink.V1.PromptResponseEvent

  defmodule CaptureAdapter do
    @behaviour Waarn.Sink

    @impl true
    def init(config), do: {:ok, %{test_pid: config.test_pid}}

    @impl true
    def publish_batch(records, state) do
      Enum.each(records, &send(state.test_pid, {:sink_record, &1}))
      {:ok, state}
    end

    @impl true
    def terminate(_reason, _state), do: :ok
  end

  setup do
    bypass = Bypass.open()
    prev_models = Config.list_models()
    Waarn.Security.put_allow_private_upstreams(true)
    Cache.reset()
    Config.put_cache_settings(%{enabled: true, ttl_seconds: 60})
    Config.put_guardrails([])

    Config.put_models([
      %{
        id: "sink-m1",
        model_name: "sink-test-model",
        provider: :openai,
        model: "gpt-4o-mini",
        api_base: "http://localhost:#{bypass.port}/v1",
        api_key: "sk-test",
        weight: 1
      }
    ])

    Config.put_sinks([
      %{
        name: "capture",
        type: CaptureAdapter,
        enabled: true,
        format: :protobuf,
        brokers: ["localhost:9092"],
        topic: "waarn.test",
        partition_key: :organization_id,
        batch_size: 1,
        flush_interval_ms: 50,
        include_endpoints: [:chat_completions, :chat_completions_stream],
        include_errors: true,
        include_cache_hits: true,
        test_pid: self()
      }
    ])

    on_exit(fn ->
      Config.put_sinks([])
      Config.put_guardrails([])
      Config.put_cache_settings(%{enabled: false, ttl_seconds: 60})
      Cache.reset()
      Config.put_models(prev_models)
    end)

    {:ok, bypass: bypass}
  end

  test "emits Protobuf event for non-streaming chat completion and cache hit", %{bypass: bypass} do
    org_id = Ecto.UUID.generate()

    Bypass.expect_once(bypass, "POST", "/v1/chat/completions", fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(
        200,
        Jason.encode!(%{
          "id" => "chatcmpl-sink-1",
          "choices" => [%{"message" => %{"role" => "assistant", "content" => "hello from model"}}],
          "usage" => %{"prompt_tokens" => 11, "completion_tokens" => 7, "total_tokens" => 18}
        })
      )
    end)

    params = %{
      "model" => "sink-test-model",
      "messages" => [%{"role" => "user", "content" => "say hi"}]
    }

    opts = [
      principal: %{
        type: :virtual_key,
        id: Ecto.UUID.generate(),
        organization_id: org_id,
        allowed_models: []
      },
      request_id: "req-sink-chat",
      api_surface: :openai_chat
    ]

    assert {:ok, _resp, %{cache_status: "MISS"}} = Router.chat_completion_with_meta(params, opts)

    assert_receive {:sink_record, rec1}, 1_000
    ev1 = Protobuf.decode(rec1.value, PromptResponseEvent)
    assert ev1.request_id == "req-sink-chat"
    assert ev1.endpoint == :ENDPOINT_CHAT_COMPLETIONS
    assert ev1.api_surface == :API_SURFACE_OPENAI_CHAT
    assert ev1.status == :STATUS_OK
    assert ev1.cached == false
    assert ev1.usage.total_tokens == 18
    assert {:ok, ^org_id} = Ecto.UUID.load(ev1.attribution.organization_id)
    assert Jason.decode!(ev1.response_json)["id"] == "chatcmpl-sink-1"

    assert {:ok, _resp, %{cache_status: "HIT"}} = Router.chat_completion_with_meta(params, opts)

    assert_receive {:sink_record, rec2}, 1_000
    ev2 = Protobuf.decode(rec2.value, PromptResponseEvent)
    assert ev2.cached == true
    assert ev2.status == :STATUS_OK
  end

  test "reassembles streaming response after PII redaction before emitting to sink", %{
    bypass: bypass
  } do
    Config.put_guardrails([%{type: :pii_redaction, redact_input: true, redact_output: true}])

    Bypass.expect_once(bypass, "POST", "/v1/chat/completions", fn conn ->
      sse =
        "data: {\"id\":\"chatcmpl-stream-1\",\"model\":\"gpt-4o-mini\",\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"Reach me at alice@example.com\"}}]}\n\n" <>
          "data: {\"id\":\"chatcmpl-stream-1\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":5,\"completion_tokens\":9,\"total_tokens\":14}}\n\n" <>
          "data: [DONE]\n\n"

      conn
      |> Plug.Conn.put_resp_content_type("text/event-stream")
      |> Plug.Conn.resp(200, sse)
    end)

    params = %{
      "model" => "sink-test-model",
      "stream" => true,
      "messages" => [%{"role" => "user", "content" => "Email bob@example.com"}]
    }

    assert {:ok, _chunks, _meta} =
             Router.chat_completion_stream_with_meta(
               params,
               [],
               fn chunk, acc -> {:ok, [chunk | acc]} end,
               request_id: "req-sink-stream",
               api_surface: :openai_chat
             )

    assert_receive {:sink_record, rec}, 1_000
    ev = Protobuf.decode(rec.value, PromptResponseEvent)
    assert ev.request_id == "req-sink-stream"
    assert ev.endpoint == :ENDPOINT_CHAT_COMPLETIONS_STREAM
    assert ev.stream == true
    assert ev.status == :STATUS_OK
    assert ev.usage.total_tokens == 14

    req_json = ev.request_json
    resp_json = ev.response_json
    refute req_json =~ "bob@example.com"
    refute resp_json =~ "alice@example.com"
    assert resp_json =~ "[REDACTED_EMAIL]"
  end

  test "emits guardrail_blocked event when pre-guardrail rejects request" do
    Config.put_guardrails([%{type: :max_tokens, max_tokens_limit: 10}])

    params = %{
      "model" => "sink-test-model",
      "max_tokens" => 500,
      "messages" => [%{"role" => "user", "content" => "too many tokens"}]
    }

    assert {:error, {:guardrail_blocked, _}} =
             Router.chat_completion_with_meta(params, request_id: "req-blocked")

    assert_receive {:sink_record, rec}, 1_000
    ev = Protobuf.decode(rec.value, PromptResponseEvent)
    assert ev.request_id == "req-blocked"
    assert ev.status == :STATUS_GUARDRAIL_BLOCKED
    assert ev.error_detail != ""
  end
end
