defmodule Waarn.Sink.Worker do
  use GenServer, restart: :transient

  require Logger

  alias Waarn.Sink
  alias Waarn.Sink.Event

  @base_backoff_ms 500
  @max_backoff_ms 30_000

  def start_link(config) when is_map(config) do
    GenServer.start_link(__MODULE__, config, name: via(config.name))
  end

  def via(name) when is_binary(name) do
    {:via, Registry, {Waarn.Sink.Registry, name}}
  end

  def enqueue(name, event) when is_binary(name) and is_map(event) do
    case Registry.lookup(Waarn.Sink.Registry, name) do
      [{pid, _}] -> GenServer.cast(pid, {:enqueue, event})
      [] -> :ok
    end
  end

  def flush_now(name, timeout \\ 5_000) when is_binary(name) do
    case Registry.lookup(Waarn.Sink.Registry, name) do
      [{pid, _}] -> GenServer.call(pid, :flush_now, timeout)
      [] -> :ok
    end
  catch
    :exit, _ -> :ok
  end

  def status(name) when is_binary(name) do
    case Registry.lookup(Waarn.Sink.Registry, name) do
      [{pid, _}] ->
        GenServer.call(pid, :status, 2_000)

      [] ->
        %{
          status: :stopped,
          buffer_events: 0,
          buffer_bytes: 0,
          published_count: 0,
          dropped_count: 0,
          failed_count: 0,
          last_error: nil
        }
    end
  catch
    :exit, _ ->
      %{
        status: :stopped,
        buffer_events: 0,
        buffer_bytes: 0,
        published_count: 0,
        dropped_count: 0,
        failed_count: 0,
        last_error: nil
      }
  end

  def current_config(pid) when is_pid(pid) do
    GenServer.call(pid, :current_config, 2_000)
  catch
    :exit, _ -> nil
  end

  @impl true
  def init(config) do
    Process.flag(:trap_exit, true)

    case Sink.adapter_for(config.type) do
      {:ok, adapter} ->
        state = %{
          config: config,
          adapter: adapter,
          adapter_state: nil,
          initialized: false,
          queue: :queue.new(),
          event_count: 0,
          buffer_bytes: 0,
          published_count: 0,
          dropped_count: 0,
          failed_count: 0,
          retry_attempts: 0,
          backoff_until_ms: nil,
          status: :starting,
          last_error: nil
        }

        {:ok, state, {:continue, :init_adapter}}

      {:error, reason} ->
        {:stop, reason}
    end
  end

  @impl true
  def handle_continue(:init_adapter, state) do
    next_state = ensure_adapter_initialized(state)
    schedule_flush(next_state)
    {:noreply, next_state}
  end

  @impl true
  def handle_cast({:enqueue, event}, state) do
    case Event.encode(event, state.config) do
      {:ok, record} ->
        :telemetry.execute(
          [:waarn, :sink, :enqueued],
          %{count: 1},
          %{
            sink: state.config.name,
            type: state.config.type,
            endpoint: Map.get(event, :endpoint, :unspecified)
          }
        )

        next_state = push_record(state, record)
        emit_buffer_metrics(next_state)

        if next_state.event_count >= next_state.config.batch_size and not in_backoff?(next_state) do
          {:noreply, do_flush(next_state)}
        else
          {:noreply, next_state}
        end

      {:error, reason} ->
        Logger.warning("sink #{state.config.name} encode failed: #{inspect(reason)}")
        emit_drop(state.config, :encode_error)
        {:noreply, %{state | dropped_count: state.dropped_count + 1}}
    end
  end

  @impl true
  def handle_call(:flush_now, _from, state) do
    next_state = do_flush(%{state | backoff_until_ms: nil})
    {:reply, :ok, next_state}
  end

  def handle_call(:status, _from, state) do
    reply = %{
      status: state.status,
      buffer_events: state.event_count,
      buffer_bytes: state.buffer_bytes,
      published_count: state.published_count,
      dropped_count: state.dropped_count,
      failed_count: state.failed_count,
      last_error: state.last_error
    }

    {:reply, reply, state}
  end

  def handle_call(:current_config, _from, state) do
    {:reply, state.config, state}
  end

  @impl true
  def handle_info(:flush, state) do
    next_state =
      if state.event_count > 0 and not in_backoff?(state) do
        do_flush(state)
      else
        if not state.initialized and not in_backoff?(state) do
          ensure_adapter_initialized(state)
        else
          state
        end
      end

    schedule_flush(next_state)
    {:noreply, next_state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def terminate(reason, state) do
    final_state =
      if state.event_count > 0 do
        do_flush(%{state | backoff_until_ms: nil})
      else
        state
      end

    if final_state.initialized do
      try do
        final_state.adapter.terminate(reason, final_state.adapter_state)
      rescue
        _ -> :ok
      end
    end

    :ok
  end

  defp ensure_adapter_initialized(%{initialized: true} = state), do: state

  defp ensure_adapter_initialized(state) do
    case state.adapter.init(state.config) do
      {:ok, adapter_state} ->
        %{
          state
          | adapter_state: adapter_state,
            initialized: true,
            status: :connected,
            retry_attempts: 0,
            backoff_until_ms: nil,
            last_error: nil
        }

      {:error, reason} ->
        Logger.warning("sink #{state.config.name} init failed: #{inspect(reason)}")
        emit_failure(state.config, :init_failed)
        apply_backoff(state, reason)
    end
  rescue
    err ->
      reason = Exception.message(err)
      Logger.warning("sink #{state.config.name} init exception: #{reason}")
      emit_failure(state.config, :init_exception)
      apply_backoff(state, reason)
  end

  defp do_flush(%{event_count: 0} = state), do: state

  defp do_flush(state) do
    state = ensure_adapter_initialized(state)

    if not state.initialized do
      state
    else
      {batch, batch_bytes, remaining_queue, remaining_count, remaining_bytes} =
        pop_batch(state.queue, state.event_count, state.buffer_bytes, state.config.batch_size)

      started = System.monotonic_time()

      result =
        try do
          state.adapter.publish_batch(batch, state.adapter_state)
        rescue
          err -> {:error, Exception.message(err), state.adapter_state}
        end

      duration = System.monotonic_time() - started

      case result do
        {:ok, next_adapter_state} ->
          batch_len = length(batch)

          :telemetry.execute(
            [:waarn, :sink, :published],
            %{count: batch_len},
            %{sink: state.config.name, type: state.config.type}
          )

          :telemetry.execute(
            [:waarn, :sink, :flush],
            %{duration: duration},
            %{sink: state.config.name, type: state.config.type, result: :ok}
          )

          next_state = %{
            state
            | adapter_state: next_adapter_state,
              queue: remaining_queue,
              event_count: remaining_count,
              buffer_bytes: remaining_bytes,
              published_count: state.published_count + batch_len,
              retry_attempts: 0,
              backoff_until_ms: nil,
              status: :connected,
              last_error: nil
          }

          emit_buffer_metrics(next_state)
          next_state

        {:error, reason, next_adapter_state} ->
          Logger.warning("sink #{state.config.name} publish failed: #{inspect(reason)}")
          emit_failure(state.config, :publish_failed)

          :telemetry.execute(
            [:waarn, :sink, :flush],
            %{duration: duration},
            %{sink: state.config.name, type: state.config.type, result: :error}
          )

          requeued_state =
            %{
              state
              | adapter_state: next_adapter_state,
                queue: remaining_queue,
                event_count: remaining_count,
                buffer_bytes: remaining_bytes,
                failed_count: state.failed_count + 1
            }
            |> requeue_front(batch, batch_bytes)
            |> apply_backoff(reason)

          emit_buffer_metrics(requeued_state)
          requeued_state
      end
    end
  end

  defp push_record(state, record) do
    max_events = state.config.max_buffer_events
    max_bytes = state.config.max_buffer_bytes
    drop_policy = Map.get(state.config, :drop_policy, :oldest)

    if record.byte_size > max_bytes do
      emit_drop(state.config, :payload_too_large)
      %{state | dropped_count: state.dropped_count + 1}
    else
      if fits?(
           state.event_count + 1,
           state.buffer_bytes + record.byte_size,
           max_events,
           max_bytes
         ) do
        %{
          state
          | queue: :queue.in(record, state.queue),
            event_count: state.event_count + 1,
            buffer_bytes: state.buffer_bytes + record.byte_size
        }
      else
        case drop_policy do
          :newest ->
            emit_drop(state.config, :buffer_full)
            %{state | dropped_count: state.dropped_count + 1}

          :oldest ->
            evict_until_fits(state, record, max_events, max_bytes)
        end
      end
    end
  end

  defp evict_until_fits(state, record, max_events, max_bytes) do
    if fits?(state.event_count + 1, state.buffer_bytes + record.byte_size, max_events, max_bytes) do
      %{
        state
        | queue: :queue.in(record, state.queue),
          event_count: state.event_count + 1,
          buffer_bytes: state.buffer_bytes + record.byte_size
      }
    else
      case :queue.out(state.queue) do
        {{:value, dropped}, rest} ->
          emit_drop(state.config, :buffer_full)

          next_state = %{
            state
            | queue: rest,
              event_count: max(state.event_count - 1, 0),
              buffer_bytes: max(state.buffer_bytes - dropped.byte_size, 0),
              dropped_count: state.dropped_count + 1
          }

          evict_until_fits(next_state, record, max_events, max_bytes)

        {:empty, _} ->
          emit_drop(state.config, :buffer_full)
          %{state | dropped_count: state.dropped_count + 1}
      end
    end
  end

  defp requeue_front(state, batch, _batch_bytes) do
    max_events = state.config.max_buffer_events
    max_bytes = state.config.max_buffer_bytes

    batch
    |> Enum.reverse()
    |> Enum.reduce(state, fn record, acc ->
      if fits?(acc.event_count + 1, acc.buffer_bytes + record.byte_size, max_events, max_bytes) do
        %{
          acc
          | queue: :queue.in_r(record, acc.queue),
            event_count: acc.event_count + 1,
            buffer_bytes: acc.buffer_bytes + record.byte_size
        }
      else
        emit_drop(acc.config, :buffer_full)
        %{acc | dropped_count: acc.dropped_count + 1}
      end
    end)
  end

  defp fits?(count, bytes, max_events, max_bytes) do
    count <= max_events and bytes <= max_bytes
  end

  defp pop_batch(queue, total_count, total_bytes, batch_size) do
    do_pop_batch(queue, min(total_count, batch_size), [], 0, total_count, total_bytes)
  end

  defp do_pop_batch(queue, 0, acc, acc_bytes, remaining_count, remaining_bytes) do
    {Enum.reverse(acc), acc_bytes, queue, remaining_count, remaining_bytes}
  end

  defp do_pop_batch(queue, n, acc, acc_bytes, remaining_count, remaining_bytes) do
    case :queue.out(queue) do
      {{:value, item}, rest} ->
        do_pop_batch(
          rest,
          n - 1,
          [item | acc],
          acc_bytes + item.byte_size,
          max(remaining_count - 1, 0),
          max(remaining_bytes - item.byte_size, 0)
        )

      {:empty, rest} ->
        {Enum.reverse(acc), acc_bytes, rest, 0, 0}
    end
  end

  defp apply_backoff(state, reason) do
    attempts = state.retry_attempts + 1
    cap = min(@base_backoff_ms * trunc(:math.pow(2, min(attempts - 1, 6))), @max_backoff_ms)
    delay_ms = div(cap, 2) + :rand.uniform(max(div(cap, 2), 1))

    %{
      state
      | retry_attempts: attempts,
        backoff_until_ms: System.monotonic_time(:millisecond) + delay_ms,
        status: :retrying,
        last_error: format_error(reason)
    }
  end

  defp in_backoff?(%{backoff_until_ms: nil}), do: false

  defp in_backoff?(%{backoff_until_ms: until_ms}) do
    System.monotonic_time(:millisecond) < until_ms
  end

  defp schedule_flush(state) do
    interval = max(Map.get(state.config, :flush_interval_ms, 1_000), 50)
    Process.send_after(self(), :flush, interval)
  end

  defp emit_drop(config, reason) do
    :telemetry.execute(
      [:waarn, :sink, :dropped],
      %{count: 1},
      %{sink: config.name, type: config.type, reason: reason}
    )
  end

  defp emit_failure(config, reason) do
    :telemetry.execute(
      [:waarn, :sink, :failed],
      %{count: 1},
      %{sink: config.name, type: config.type, reason: reason}
    )
  end

  defp emit_buffer_metrics(state) do
    :telemetry.execute(
      [:waarn, :sink, :buffer],
      %{events: state.event_count, bytes: state.buffer_bytes},
      %{sink: state.config.name, type: state.config.type}
    )
  end

  defp format_error(reason) when is_binary(reason), do: String.slice(reason, 0, 256)
  defp format_error(reason), do: reason |> inspect() |> String.slice(0, 256)
end
