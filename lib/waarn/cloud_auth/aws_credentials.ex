defmodule Waarn.CloudAuth.AwsCredentials do
  use GenServer

  require Logger

  @table :waarn_aws_credentials
  @alert_before_expiry_ms 300_000
  @initial_retry_ms 30_000
  @max_retry_ms 1_800_000

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  def get_credentials do
    if :ets.whereis(@table) != :undefined do
      case :ets.lookup(@table, :current) do
        [{:current, creds}] -> creds
        [] -> :undefined
      end
    else
      :undefined
    end
  end

  def force_refresh(timeout \\ 15_000) do
    GenServer.call(__MODULE__, :force_refresh, timeout)
  end

  def next_retry_delay_ms(attempt) when is_integer(attempt) and attempt >= 0 do
    min(@initial_retry_ms * Integer.pow(2, min(attempt, 10)), @max_retry_ms)
  end

  @impl true
  def init(opts) do
    :aws_credentials_httpc.start()

    :ets.new(@table, [
      :named_table,
      :public,
      :set,
      read_concurrency: true
    ])

    fetcher = Keyword.get(opts, :fetcher, &default_fetch/0)
    state = %{fetcher: fetcher, retry_attempt: 0, timer_ref: nil}

    {:ok, state, {:continue, :refresh}}
  end

  @impl true
  def handle_continue(:refresh, state) do
    {:noreply, refresh_credentials(state)}
  end

  @impl true
  def handle_call(:force_refresh, _from, state) do
    next_state = refresh_credentials(state)
    {:reply, get_credentials(), next_state}
  end

  @impl true
  def handle_info(:refresh_credentials, state) do
    {:noreply, refresh_credentials(%{state | timer_ref: nil})}
  end

  defp refresh_credentials(state) do
    cancel_timer(state.timer_ref)

    case safe_fetch(state.fetcher) do
      {:ok, creds, expiration} ->
        :ets.insert(@table, {:current, creds})
        timer_ref = schedule_after(refresh_delay_ms(expiration))
        %{state | retry_attempt: 0, timer_ref: timer_ref}

      {:error, reason} ->
        delay_ms = next_retry_delay_ms(state.retry_attempt)

        Logger.warning(
          "aws iam credentials unavailable (#{inspect(reason)}); retrying in #{div(delay_ms, 1000)}s"
        )

        timer_ref = schedule_after(delay_ms)
        %{state | retry_attempt: state.retry_attempt + 1, timer_ref: timer_ref}
    end
  end

  defp safe_fetch(fetcher) do
    fetcher.()
  rescue
    e -> {:error, e}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  defp default_fetch do
    options = Application.get_env(:aws_credentials, :provider_options, %{})
    :aws_credentials_provider.fetch(options)
  end

  defp refresh_delay_ms(:infinity), do: :infinity

  defp refresh_delay_ms(seconds) when is_integer(seconds) do
    max(seconds * 1_000 - @alert_before_expiry_ms, @initial_retry_ms)
  end

  defp refresh_delay_ms(timestamp) when is_binary(timestamp) do
    case DateTime.from_iso8601(timestamp) do
      {:ok, dt, _offset} ->
        remaining_ms = DateTime.to_unix(dt, :millisecond) - System.system_time(:millisecond)
        max(remaining_ms - @alert_before_expiry_ms, @initial_retry_ms)

      _ ->
        @initial_retry_ms
    end
  end

  defp refresh_delay_ms(_), do: @initial_retry_ms

  defp schedule_after(:infinity), do: nil

  defp schedule_after(delay_ms) when is_integer(delay_ms) and delay_ms > 0 do
    Process.send_after(self(), :refresh_credentials, delay_ms)
  end

  defp cancel_timer(nil), do: :ok

  defp cancel_timer(ref) when is_reference(ref) do
    Process.cancel_timer(ref)
    :ok
  end
end
