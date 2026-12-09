defmodule Waarn.Sink do
  alias Waarn.{Config, Sink.Supervisor, Sink.Worker}

  @callback init(config :: map()) :: {:ok, state :: term()} | {:error, term()}
  @callback publish_batch(records :: [Waarn.Sink.EncodedRecord.t()], state :: term()) ::
              {:ok, state :: term()} | {:error, term(), state :: term()}
  @callback terminate(reason :: term(), state :: term()) :: :ok

  def enabled_for?(endpoint) do
    Config.sinks()
    |> Enum.any?(fn sink ->
      sink.enabled and endpoint_allowed?(sink, endpoint)
    end)
  end

  def max_capture_bytes(endpoint) do
    Config.sinks()
    |> Enum.filter(fn sink -> sink.enabled and endpoint_allowed?(sink, endpoint) end)
    |> Enum.map(&Map.get(&1, :max_payload_bytes, 262_144))
    |> Enum.max(fn -> 262_144 end)
  end

  def emit(event) when is_map(event) do
    sinks = Config.sinks()

    if sinks != [] do
      Enum.each(sinks, fn sink ->
        if should_emit?(sink, event) do
          Worker.enqueue(sink.name, event)
        end
      end)
    end

    :ok
  end

  def status(name) when is_binary(name), do: Supervisor.worker_status(name)

  def statuses, do: Supervisor.all_statuses()

  def flush_all, do: Supervisor.flush_all()

  def adapter_for(:kafka), do: {:ok, Waarn.Sink.Kafka}

  def adapter_for(mod) when is_atom(mod) do
    if Code.ensure_loaded?(mod) and function_exported?(mod, :publish_batch, 2) do
      {:ok, mod}
    else
      {:error, :unsupported_sink_type}
    end
  end

  def adapter_for(_), do: {:error, :unsupported_sink_type}

  defp should_emit?(sink, event) do
    sink.enabled and
      endpoint_allowed?(sink, Map.get(event, :endpoint)) and
      error_allowed?(sink, Map.get(event, :status)) and
      cache_allowed?(sink, Map.get(event, :cached, false)) and
      sampled?(Map.get(sink, :sample_rate, 1.0))
  end

  defp endpoint_allowed?(%{include_endpoints: endpoints}, endpoint)
       when is_list(endpoints) and endpoints != [] do
    endpoint in endpoints or to_string(endpoint) in endpoints
  end

  defp endpoint_allowed?(_, _), do: true

  defp error_allowed?(%{include_errors: false}, status) when status != :ok, do: false
  defp error_allowed?(_, _), do: true

  defp cache_allowed?(%{include_cache_hits: false}, true), do: false
  defp cache_allowed?(_, _), do: true

  defp sampled?(rate) when rate >= 1.0, do: true
  defp sampled?(rate) when rate <= 0.0, do: false
  defp sampled?(rate), do: :rand.uniform() <= rate
end
