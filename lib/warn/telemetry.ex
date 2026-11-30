defmodule Warn.Telemetry do
  use Supervisor
  import Telemetry.Metrics

  def start_link(arg) do
    Supervisor.start_link(__MODULE__, arg, name: __MODULE__)
  end

  @impl true
  def init(_arg) do
    children = [
      {TelemetryMetricsPrometheus.Core, metrics: metrics(), name: :warn_prometheus}
    ]

    Supervisor.init(children, strategy: :one_for_one)
  end

  def scrape do
    TelemetryMetricsPrometheus.Core.scrape(:warn_prometheus)
  end

  def metrics do
    [
      counter("warn.key_snapshot.fallback.count",
        event_name: [:warn, :key_snapshot, :fallback],
        measurement: :count,
        tags: [:reason]
      ),
      counter("warn.key_sync.refresh.count",
        event_name: [:warn, :key_sync, :refresh],
        measurement: :count,
        tags: [:result]
      ),
      distribution("warn.key_sync.refresh.duration.milliseconds",
        event_name: [:warn, :key_sync, :refresh],
        measurement: :duration,
        tags: [:result],
        reporter_options: [buckets: [5, 10, 25, 50, 100, 250, 500, 1000, 5000]]
      ),
      last_value("warn.key_sync.applied_revision",
        event_name: [:warn, :key_sync, :refresh],
        measurement: :revision
      ),
      counter("warn.state_sync.refresh.count",
        event_name: [:warn, :state_sync, :refresh],
        measurement: :count,
        tags: [:result]
      ),
      distribution("warn.state_sync.refresh.duration.milliseconds",
        event_name: [:warn, :state_sync, :refresh],
        measurement: :duration,
        tags: [:result],
        reporter_options: [buckets: [5, 10, 25, 50, 100, 250, 500, 1000, 5000]]
      ),
      last_value("warn.state_sync.applied_revision",
        event_name: [:warn, :state_sync, :applied_revision],
        measurement: :revision,
        tags: [:domain]
      ),
      counter("warn.request.count",
        event_name: [:warn, :request, :stop],
        measurement: :count,
        tags: [:provider, :model, :endpoint, :status]
      ),
      distribution("warn.request.duration.milliseconds",
        event_name: [:warn, :request, :stop],
        measurement: :duration,
        unit: {:native, :millisecond},
        tags: [:provider, :model, :endpoint, :status],
        reporter_options: [buckets: [10, 50, 100, 250, 500, 1000, 2500, 5000, 15000, 60000]]
      ),
      counter("warn.request.exception.count",
        event_name: [:warn, :request, :exception],
        measurement: :count,
        tags: [:provider, :model, :endpoint]
      ),
      counter("warn.cache.access.count",
        event_name: [:warn, :cache, :access],
        measurement: :count,
        tags: [:endpoint, :result]
      ),
      counter("warn.guardrail.blocked.count",
        event_name: [:warn, :guardrail, :blocked],
        measurement: :count,
        tags: [:guardrail, :stage]
      ),
      sum("warn.tokens.total",
        event_name: [:warn, :budget, :recorded],
        measurement: :total_tokens,
        tags: [:provider, :model]
      ),
      sum("warn.spend.microusd.total",
        event_name: [:warn, :budget, :recorded],
        measurement: :spend_microusd,
        tags: [:provider, :model]
      ),
      counter("warn.classifier.request.count",
        event_name: [:warn, :classifier, :stop],
        measurement: :count,
        tags: [:route, :label, :routed_model, :status]
      ),
      distribution("warn.classifier.duration.milliseconds",
        event_name: [:warn, :classifier, :stop],
        measurement: :duration,
        unit: {:native, :millisecond},
        tags: [:route, :label, :status],
        reporter_options: [buckets: [25, 50, 100, 200, 350, 500, 750, 1000, 2000]]
      )
    ]
  end
end
