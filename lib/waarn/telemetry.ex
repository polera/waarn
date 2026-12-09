defmodule Waarn.Telemetry do
  use Supervisor
  import Telemetry.Metrics

  def start_link(arg) do
    Supervisor.start_link(__MODULE__, arg, name: __MODULE__)
  end

  @impl true
  def init(_arg) do
    children = [
      {TelemetryMetricsPrometheus.Core, metrics: metrics(), name: :waarn_prometheus}
    ]

    Supervisor.init(children, strategy: :one_for_one)
  end

  def scrape do
    TelemetryMetricsPrometheus.Core.scrape(:waarn_prometheus)
  end

  def metrics do
    [
      counter("waarn.key_snapshot.fallback.count",
        event_name: [:waarn, :key_snapshot, :fallback],
        measurement: :count,
        tags: [:reason]
      ),
      counter("waarn.key_sync.refresh.count",
        event_name: [:waarn, :key_sync, :refresh],
        measurement: :count,
        tags: [:result]
      ),
      distribution("waarn.key_sync.refresh.duration.milliseconds",
        event_name: [:waarn, :key_sync, :refresh],
        measurement: :duration,
        tags: [:result],
        reporter_options: [buckets: [5, 10, 25, 50, 100, 250, 500, 1000, 5000]]
      ),
      last_value("waarn.key_sync.applied_revision",
        event_name: [:waarn, :key_sync, :refresh],
        measurement: :revision
      ),
      counter("waarn.state_sync.refresh.count",
        event_name: [:waarn, :state_sync, :refresh],
        measurement: :count,
        tags: [:result]
      ),
      distribution("waarn.state_sync.refresh.duration.milliseconds",
        event_name: [:waarn, :state_sync, :refresh],
        measurement: :duration,
        tags: [:result],
        reporter_options: [buckets: [5, 10, 25, 50, 100, 250, 500, 1000, 5000]]
      ),
      last_value("waarn.state_sync.applied_revision",
        event_name: [:waarn, :state_sync, :applied_revision],
        measurement: :revision,
        tags: [:domain]
      ),
      counter("waarn.request.count",
        event_name: [:waarn, :request, :stop],
        measurement: :count,
        tags: [:provider, :model, :endpoint, :status]
      ),
      distribution("waarn.request.duration.milliseconds",
        event_name: [:waarn, :request, :stop],
        measurement: :duration,
        unit: {:native, :millisecond},
        tags: [:provider, :model, :endpoint, :status],
        reporter_options: [buckets: [10, 50, 100, 250, 500, 1000, 2500, 5000, 15000, 60000]]
      ),
      counter("waarn.request.exception.count",
        event_name: [:waarn, :request, :exception],
        measurement: :count,
        tags: [:provider, :model, :endpoint]
      ),
      counter("waarn.cache.access.count",
        event_name: [:waarn, :cache, :access],
        measurement: :count,
        tags: [:endpoint, :result]
      ),
      counter("waarn.guardrail.blocked.count",
        event_name: [:waarn, :guardrail, :blocked],
        measurement: :count,
        tags: [:guardrail, :stage]
      ),
      sum("waarn.tokens.total",
        event_name: [:waarn, :budget, :recorded],
        measurement: :total_tokens,
        tags: [:provider, :model]
      ),
      sum("waarn.spend.microusd.total",
        event_name: [:waarn, :budget, :recorded],
        measurement: :spend_microusd,
        tags: [:provider, :model]
      ),
      counter("waarn.classifier.request.count",
        event_name: [:waarn, :classifier, :stop],
        measurement: :count,
        tags: [:route, :label, :routed_model, :status]
      ),
      distribution("waarn.classifier.duration.milliseconds",
        event_name: [:waarn, :classifier, :stop],
        measurement: :duration,
        unit: {:native, :millisecond},
        tags: [:route, :label, :status],
        reporter_options: [buckets: [25, 50, 100, 200, 350, 500, 750, 1000, 2000]]
      ),
      counter("waarn.sink.enqueued.count",
        event_name: [:waarn, :sink, :enqueued],
        measurement: :count,
        tags: [:sink, :type, :endpoint]
      ),
      counter("waarn.sink.published.count",
        event_name: [:waarn, :sink, :published],
        measurement: :count,
        tags: [:sink, :type]
      ),
      counter("waarn.sink.dropped.count",
        event_name: [:waarn, :sink, :dropped],
        measurement: :count,
        tags: [:sink, :type, :reason]
      ),
      counter("waarn.sink.failed.count",
        event_name: [:waarn, :sink, :failed],
        measurement: :count,
        tags: [:sink, :type, :reason]
      ),
      distribution("waarn.sink.flush.duration.milliseconds",
        event_name: [:waarn, :sink, :flush],
        measurement: :duration,
        unit: {:native, :millisecond},
        tags: [:sink, :type, :result],
        reporter_options: [buckets: [5, 10, 25, 50, 100, 250, 500, 1000, 5000]]
      ),
      last_value("waarn.sink.buffer.events",
        event_name: [:waarn, :sink, :buffer],
        measurement: :events,
        tags: [:sink, :type]
      ),
      last_value("waarn.sink.buffer.bytes",
        event_name: [:waarn, :sink, :buffer],
        measurement: :bytes,
        tags: [:sink, :type]
      )
    ]
  end
end
