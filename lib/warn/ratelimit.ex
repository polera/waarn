defmodule Warn.RateLimit do
  use GenServer

  @table :warn_rate_limit
  @window_seconds 60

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

    {:ok, %{}}
  end

  def reset do
    :ets.delete_all_objects(@table)
    :ok
  end

  def check_limits(%{type: :master}), do: :ok
  def check_limits(nil), do: :ok

  def check_limits(principal) do
    with :ok <- check_rpm(principal.id, effective_rpm_limit(principal)),
         :ok <- check_tpm(principal.id, effective_tpm_limit(principal)) do
      :ok
    end
  end

  def check_rpm(_subject_id, nil), do: :ok
  def check_rpm(_subject_id, limit) when limit <= 0, do: :ok

  def check_rpm(subject_id, limit) do
    bucket = current_bucket()
    key = "rpm:#{subject_id}:#{bucket}"

    count = increment_counter(key, 1)

    if count <= limit do
      :ok
    else
      {:error, {:rate_limited, :rpm, retry_after_seconds()}}
    end
  end

  def check_tpm(_subject_id, nil), do: :ok
  def check_tpm(_subject_id, limit) when limit <= 0, do: :ok

  def check_tpm(subject_id, limit) do
    bucket = current_bucket()
    key = "tpm:#{subject_id}:#{bucket}"

    used = get_counter(key)

    if used < limit do
      :ok
    else
      {:error, {:rate_limited, :tpm, retry_after_seconds()}}
    end
  end

  def record_tokens(nil, _tokens), do: :ok
  def record_tokens(%{type: :master}, _tokens), do: :ok
  def record_tokens(_principal, tokens) when not is_integer(tokens) or tokens <= 0, do: :ok

  def record_tokens(principal, tokens) do
    bucket = current_bucket()
    key = "tpm:#{principal.id}:#{bucket}"
    _ = increment_counter(key, tokens)
    :ok
  end

  defp effective_rpm_limit(principal) do
    principal[:rpm_limit] || team_limit(principal[:team_id], :rpm_limit)
  end

  defp effective_tpm_limit(principal) do
    principal[:tpm_limit] || team_limit(principal[:team_id], :tpm_limit)
  end

  defp team_limit(nil, _field), do: nil

  defp team_limit(team_id, field) do
    case Warn.Auth.get_team(team_id) do
      nil -> nil
      team -> Map.get(team, field)
    end
  end

  defp increment_counter(key, amount) do
    case valkey_conn() do
      nil ->
        :ets.update_counter(@table, key, {2, amount}, {key, 0})

      conn ->
        case Redix.pipeline(conn, [["INCRBY", key, amount], ["EXPIRE", key, @window_seconds + 5]]) do
          {:ok, [count, _]} when is_integer(count) -> count
          _ -> :ets.update_counter(@table, key, {2, amount}, {key, 0})
        end
    end
  end

  defp get_counter(key) do
    case valkey_conn() do
      nil ->
        case :ets.lookup(@table, key) do
          [{_, count}] -> count
          [] -> 0
        end

      conn ->
        case Redix.command(conn, ["GET", key]) do
          {:ok, nil} -> 0
          {:ok, val} -> String.to_integer(val)
          _ -> 0
        end
    end
  end

  defp valkey_conn do
    Process.whereis(Warn.Valkey)
  end

  defp current_bucket do
    div(System.system_time(:second), @window_seconds)
  end

  defp retry_after_seconds do
    @window_seconds - rem(System.system_time(:second), @window_seconds)
  end
end
