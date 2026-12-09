defmodule Waarn.Sink.WorkerTest do
  use ExUnit.Case, async: false

  alias Waarn.{Config, Sink}
  alias Waarn.Sink.V1.PromptResponseEvent

  defmodule TestAdapter do
    @behaviour Waarn.Sink

    @impl true
    def init(config) do
      {:ok, %{test_pid: config.test_pid, fail_remaining: Map.get(config, :fail_count, 0)}}
    end

    @impl true
    def publish_batch(records, %{fail_remaining: n} = state) when n > 0 do
      send(state.test_pid, {:sink_publish_failed, length(records)})
      {:error, :simulated_broker_down, %{state | fail_remaining: n - 1}}
    end

    def publish_batch(records, state) do
      send(state.test_pid, {:sink_batch, records})
      {:ok, state}
    end

    @impl true
    def terminate(_reason, _state), do: :ok
  end

  setup do
    Config.put_sinks([])

    on_exit(fn ->
      Config.put_sinks([])
    end)

    :ok
  end

  defp base_sink(overrides) do
    Map.merge(
      %{
        name: "test-sink",
        type: TestAdapter,
        enabled: true,
        format: :protobuf,
        brokers: ["localhost:9092"],
        topic: "waarn.events",
        partition_key: :organization_id,
        compression: :lz4,
        required_acks: 1,
        credential_name: nil,
        tls: %{enabled: false, ca_cert_file: nil},
        batch_size: 2,
        flush_interval_ms: 50,
        max_buffer_events: 10,
        max_buffer_bytes: 1_048_576,
        max_payload_bytes: 262_144,
        drop_policy: :oldest,
        strip_media: true,
        sample_rate: 1.0,
        include_endpoints: [:chat_completions, :chat_completions_stream],
        include_errors: true,
        include_cache_hits: false,
        test_pid: self()
      },
      overrides
    )
  end

  test "batches and publishes encoded events and filters by endpoint, errors, and cache" do
    Config.put_sinks([base_sink(%{batch_size: 2})])

    Sink.emit(%{
      request_id: "r1",
      endpoint: :chat_completions,
      status: :ok,
      cached: false,
      request: %{"model" => "m1"},
      response: %{"id" => "c1"}
    })

    Sink.emit(%{
      request_id: "r-cached",
      endpoint: :chat_completions,
      status: :ok,
      cached: true
    })

    Sink.emit(%{
      request_id: "r-embed",
      endpoint: :embeddings,
      status: :ok
    })

    Sink.emit(%{
      request_id: "r2",
      endpoint: :chat_completions,
      status: :ok,
      request: %{"model" => "m1"},
      response: %{"id" => "c2"}
    })

    assert_receive {:sink_batch, [rec1, rec2]}, 1_000
    assert Protobuf.decode(rec1.value, PromptResponseEvent).request_id == "r1"
    assert Protobuf.decode(rec2.value, PromptResponseEvent).request_id == "r2"

    status = Sink.status("test-sink")
    assert status.status == :connected
    assert status.published_count == 2
    assert status.dropped_count == 0
  end

  test "enforces oldest and newest drop policies when buffer is full" do
    Config.put_sinks([
      base_sink(%{
        name: "drop-oldest",
        batch_size: 10,
        flush_interval_ms: 60_000,
        max_buffer_events: 2,
        drop_policy: :oldest
      })
    ])

    for id <- ["e1", "e2", "e3"] do
      Sink.emit(%{request_id: id, endpoint: :chat_completions, status: :ok})
    end

    Sink.flush_all()
    assert_receive {:sink_batch, [r1, r2]}, 1_000

    assert Enum.map([r1, r2], &Protobuf.decode(&1.value, PromptResponseEvent).request_id) == [
             "e2",
             "e3"
           ]

    assert Sink.status("drop-oldest").dropped_count == 1

    Config.put_sinks([
      base_sink(%{
        name: "drop-newest",
        batch_size: 10,
        flush_interval_ms: 60_000,
        max_buffer_events: 2,
        drop_policy: :newest
      })
    ])

    for id <- ["n1", "n2", "n3"] do
      Sink.emit(%{request_id: id, endpoint: :chat_completions, status: :ok})
    end

    Sink.flush_all()
    assert_receive {:sink_batch, [r3, r4]}, 1_000

    assert Enum.map([r3, r4], &Protobuf.decode(&1.value, PromptResponseEvent).request_id) == [
             "n1",
             "n2"
           ]

    assert Sink.status("drop-newest").dropped_count == 1
  end

  test "requeues failed batch and succeeds on retry flush" do
    Config.put_sinks([
      base_sink(%{
        name: "retry-sink",
        batch_size: 1,
        flush_interval_ms: 60_000,
        fail_count: 1
      })
    ])

    Sink.emit(%{request_id: "retry-1", endpoint: :chat_completions, status: :ok})

    assert_receive {:sink_publish_failed, 1}, 1_000
    status_after_fail = Sink.status("retry-sink")
    assert status_after_fail.status == :retrying
    assert status_after_fail.failed_count == 1
    assert status_after_fail.buffer_events == 1

    Sink.flush_all()
    assert_receive {:sink_batch, [rec]}, 1_000
    assert Protobuf.decode(rec.value, PromptResponseEvent).request_id == "retry-1"
    assert Sink.status("retry-sink").status == :connected
  end

  test "reconciles workers dynamically when sinks are disabled or removed" do
    Config.put_sinks([base_sink(%{name: "dynamic-1"})])
    assert Sink.status("dynamic-1").status in [:starting, :connected]

    Config.put_sinks([base_sink(%{name: "dynamic-1", enabled: false})])
    assert Sink.status("dynamic-1").status == :stopped
  end
end
