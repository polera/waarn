defmodule Waarn.RateLimit do
  use GenServer

  @table :waarn_rate_limit
  @window_seconds 60
  @valkey_ttl_seconds @window_seconds * 2 + 5
  @sweep_interval_ms 60_000
  @login_rpm_limit 10

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    :ets.new(@table, [
      :named_table,
      :public,
      :set,
      read_concurrency: true,
      write_concurrency: true
    ])

    schedule_sweep()
    {:ok, %{}}
  end

  def reset do
    :ets.delete_all_objects(@table)
    :ok
  end

  def check_login_rate(client_ip, now \\ now_seconds())

  def check_login_rate(client_ip, now) when is_binary(client_ip) do
    count = increment_sliding_window("login", client_ip, 1, now)

    if count <= @login_rpm_limit do
      :ok
    else
      {:error, {:rate_limited, :login, retry_after_seconds(now)}}
    end
  end

  def check_login_rate(_, _now), do: :ok

  def check_limits(principal, now \\ now_seconds())
  def check_limits(%{type: :master}, _now), do: :ok
  def check_limits(nil, _now), do: :ok

  def check_limits(principal, now) do
    team_id = principal[:team_id]
    team_rpm = team_limit(team_id, :rpm_limit)
    team_tpm = team_limit(team_id, :tpm_limit)

    with :ok <- check_tpm(principal.id, principal[:tpm_limit], now),
         :ok <- check_tpm(team_subject(team_id), team_tpm, now),
         :ok <- check_rpm(principal.id, principal[:rpm_limit], now),
         :ok <- check_rpm(team_subject(team_id), team_rpm, now) do
      :ok
    end
  end

  def check_rpm(subject_id, limit, now \\ now_seconds())
  def check_rpm(nil, _limit, _now), do: :ok
  def check_rpm(_subject_id, nil, _now), do: :ok
  def check_rpm(_subject_id, limit, _now) when limit <= 0, do: :ok

  def check_rpm(subject_id, limit, now) do
    count = increment_sliding_window("rpm", subject_id, 1, now)

    if count <= limit do
      :ok
    else
      {:error, {:rate_limited, :rpm, retry_after_seconds(now)}}
    end
  end

  def check_tpm(subject_id, limit, now \\ now_seconds())
  def check_tpm(nil, _limit, _now), do: :ok
  def check_tpm(_subject_id, nil, _now), do: :ok
  def check_tpm(_subject_id, limit, _now) when limit <= 0, do: :ok

  def check_tpm(subject_id, limit, now) do
    used = get_sliding_window("tpm", subject_id, now)

    if used < limit do
      :ok
    else
      {:error, {:rate_limited, :tpm, retry_after_seconds(now)}}
    end
  end

  def record_tokens(principal, tokens, now \\ now_seconds())
  def record_tokens(nil, _tokens, _now), do: :ok
  def record_tokens(%{type: :master}, _tokens, _now), do: :ok
  def record_tokens(_principal, tokens, _now) when not is_integer(tokens) or tokens <= 0, do: :ok

  def record_tokens(principal, tokens, now) do
    bucket = bucket_for(now)
    _ = increment_counter("tpm:#{principal.id}:#{bucket}", tokens, bucket)

    if team_id = principal[:team_id] do
      _ = increment_counter("tpm:#{team_subject(team_id)}:#{bucket}", tokens, bucket)
    end

    :ok
  end

  def sweep_expired(now \\ now_seconds()) do
    cutoff = bucket_for(now) - 2
    :ets.select_delete(@table, [{{:_, :_, :"$1"}, [{:<, :"$1", cutoff}], [true]}])
    :ok
  end

  @impl true
  def handle_info(:sweep, state) do
    sweep_expired()
    schedule_sweep()
    {:noreply, state}
  end

  defp schedule_sweep do
    Process.send_after(self(), :sweep, @sweep_interval_ms)
  end

  defp team_subject(nil), do: nil
  defp team_subject(team_id), do: "team:#{team_id}"

  defp team_limit(nil, _field), do: nil

  defp team_limit(team_id, field) do
    case Waarn.Auth.get_team(team_id) do
      nil -> nil
      team -> Map.get(team, field)
    end
  end

  defp increment_sliding_window(prefix, subject, amount, now) do
    bucket = bucket_for(now)
    prev_key = "#{prefix}:#{subject}:#{bucket - 1}"
    curr_key = "#{prefix}:#{subject}:#{bucket}"

    case valkey_conn() do
      nil ->
        ets_increment_sliding_window(prev_key, curr_key, amount, bucket, now)

      conn ->
        commands = [
          ["GET", prev_key],
          ["INCRBY", curr_key, amount],
          ["EXPIRE", curr_key, @valkey_ttl_seconds]
        ]

        case Redix.pipeline(conn, commands) do
          {:ok, [prev_raw, curr, _]} when is_integer(curr) ->
            case parse_counter(prev_raw) do
              {:ok, prev} -> weighted_count(prev, curr, now)
              :error -> ets_increment_sliding_window(prev_key, curr_key, amount, bucket, now)
            end

          _ ->
            ets_increment_sliding_window(prev_key, curr_key, amount, bucket, now)
        end
    end
  end

  defp get_sliding_window(prefix, subject, now) do
    bucket = bucket_for(now)
    prev_key = "#{prefix}:#{subject}:#{bucket - 1}"
    curr_key = "#{prefix}:#{subject}:#{bucket}"

    case valkey_conn() do
      nil ->
        ets_get_sliding_window(prev_key, curr_key, now)

      conn ->
        case Redix.pipeline(conn, [["GET", prev_key], ["GET", curr_key]]) do
          {:ok, [prev_raw, curr_raw]} ->
            with {:ok, prev} <- parse_counter(prev_raw),
                 {:ok, curr} <- parse_counter(curr_raw) do
              weighted_count(prev, curr, now)
            else
              _ -> ets_get_sliding_window(prev_key, curr_key, now)
            end

          _ ->
            ets_get_sliding_window(prev_key, curr_key, now)
        end
    end
  end

  defp increment_counter(key, amount, bucket) do
    case valkey_conn() do
      nil ->
        :ets.update_counter(@table, key, {2, amount}, {key, 0, bucket})

      conn ->
        case Redix.pipeline(conn, [
               ["INCRBY", key, amount],
               ["EXPIRE", key, @valkey_ttl_seconds]
             ]) do
          {:ok, [count, _]} when is_integer(count) -> count
          _ -> :ets.update_counter(@table, key, {2, amount}, {key, 0, bucket})
        end
    end
  end

  defp ets_increment_sliding_window(prev_key, curr_key, amount, bucket, now) do
    curr = :ets.update_counter(@table, curr_key, {2, amount}, {curr_key, 0, bucket})
    prev = get_ets_counter(prev_key)
    weighted_count(prev, curr, now)
  end

  defp ets_get_sliding_window(prev_key, curr_key, now) do
    prev = get_ets_counter(prev_key)
    curr = get_ets_counter(curr_key)
    weighted_count(prev, curr, now)
  end

  defp get_ets_counter(key) do
    case :ets.lookup(@table, key) do
      [{_, count, _}] -> count
      _ -> 0
    end
  end

  defp parse_counter(nil), do: {:ok, 0}
  defp parse_counter(val) when is_integer(val), do: {:ok, val}

  defp parse_counter(val) when is_binary(val) do
    case Integer.parse(val) do
      {int, ""} -> {:ok, int}
      _ -> :error
    end
  end

  defp parse_counter(_), do: :error

  defp weighted_count(prev, curr, now) do
    elapsed = rem(now, @window_seconds)
    remaining = @window_seconds - elapsed
    div(prev * remaining + @window_seconds - 1, @window_seconds) + curr
  end

  defp valkey_conn do
    Process.whereis(Waarn.Valkey)
  end

  defp now_seconds do
    System.system_time(:second)
  end

  defp bucket_for(now) do
    div(now, @window_seconds)
  end

  defp retry_after_seconds(now) do
    @window_seconds - rem(now, @window_seconds)
  end
end
