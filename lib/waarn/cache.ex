defmodule Waarn.Cache do
  use GenServer

  @table :waarn_response_cache
  @epoch_valkey_key "waarn:cache:epoch"
  @sweep_interval_ms 60_000
  @max_ets_entries 10_000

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
    bump_valkey_epoch()
    apply_remote_reset()
    Waarn.Cluster.broadcast(:cache_flush)
    :ok
  end

  def apply_remote_reset do
    :ets.delete_all_objects(@table)
    :ok
  end

  def enabled? do
    Map.get(Waarn.Config.cache_settings(), :enabled, false)
  end

  def ttl_seconds do
    Map.get(Waarn.Config.cache_settings(), :ttl_seconds, 300)
  end

  def cache_key(endpoint, params, opts \\ []) do
    canonical =
      params
      |> Map.take([
        "model",
        "messages",
        "input",
        "temperature",
        "top_p",
        "max_tokens",
        "max_completion_tokens",
        "stop",
        "tools",
        "tool_choice",
        "response_format",
        "reasoning_effort",
        "reasoning",
        "thinking"
      ])
      |> canonical_json()

    scope = principal_scope(Keyword.get(opts, :principal))
    guardrail_fp = guardrails_fingerprint()
    epoch = cache_epoch()

    digest =
      :crypto.hash(:sha256, "#{epoch}:#{endpoint}:#{scope}:#{guardrail_fp}:" <> canonical)
      |> Base.encode16(case: :lower)

    "cache:#{endpoint}:#{digest}"
  end

  def get(endpoint, params, opts \\ []) do
    if enabled?() and not Keyword.get(opts, :no_cache, false) do
      key = cache_key(endpoint, params, opts)

      case fetch_raw(key) do
        {:ok, value} ->
          emit_telemetry(endpoint, :hit)
          {:hit, value}

        :miss ->
          emit_telemetry(endpoint, :miss)
          :miss
      end
    else
      :bypass
    end
  end

  def put(endpoint, params, response, opts \\ []) do
    if enabled?() and not Keyword.get(opts, :no_store, false) do
      key = cache_key(endpoint, params, opts)
      ttl = ttl_seconds()
      store_raw(key, response, ttl)
    end

    :ok
  end

  def get_raw(key) when is_binary(key) do
    fetch_raw(key)
  end

  def put_raw(key, value, ttl) when is_binary(key) and is_integer(ttl) and ttl > 0 do
    store_raw(key, value, ttl)
    :ok
  end

  def sweep_expired do
    now = System.monotonic_time(:second)
    :ets.select_delete(@table, [{{:_, :_, :"$1"}, [{:"=<", :"$1", now}], [true]}])
    :ok
  end

  defp cache_epoch do
    case Process.whereis(Waarn.Valkey) do
      nil ->
        "0"

      conn ->
        case Redix.command(conn, ["GET", @epoch_valkey_key]) do
          {:ok, nil} -> "0"
          {:ok, val} when is_binary(val) -> val
          {:ok, val} when is_integer(val) -> Integer.to_string(val)
          _ -> "0"
        end
    end
  end

  defp bump_valkey_epoch do
    case Process.whereis(Waarn.Valkey) do
      nil -> :ok
      conn -> _ = Redix.command(conn, ["INCR", @epoch_valkey_key])
    end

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

  defp principal_scope(nil), do: "anon"
  defp principal_scope(%{type: :master}), do: "master"

  defp principal_scope(%{type: :virtual_key} = principal) do
    org = principal[:organization_id] || ""
    team = principal[:team_id] || ""
    user = principal[:user_id] || ""
    "org:#{org}:team:#{team}:user:#{user}:key:#{principal.id}"
  end

  defp principal_scope(_), do: "anon"

  defp guardrails_fingerprint do
    Waarn.Config.guardrails()
    |> :erlang.term_to_binary()
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
    |> binary_part(0, 12)
  end

  defp fetch_raw(key) do
    case Process.whereis(Waarn.Valkey) do
      nil ->
        fetch_ets(key)

      conn ->
        case Redix.command(conn, ["GET", key]) do
          {:ok, nil} -> :miss
          {:ok, raw} -> decode_cached(raw)
          _ -> fetch_ets(key)
        end
    end
  end

  defp store_raw(key, value, ttl) do
    encoded = Jason.encode!(value)

    case Process.whereis(Waarn.Valkey) do
      nil ->
        insert_ets(key, encoded, ttl)

      conn ->
        case Redix.command(conn, ["SETEX", key, ttl, encoded]) do
          {:ok, _} -> :ok
          _ -> insert_ets(key, encoded, ttl)
        end
    end
  end

  defp insert_ets(key, encoded, ttl) do
    if :ets.info(@table, :size) >= @max_ets_entries do
      sweep_expired()

      if :ets.info(@table, :size) >= @max_ets_entries do
        case :ets.first(@table) do
          :"$end_of_table" -> :ok
          oldest -> :ets.delete(@table, oldest)
        end
      end
    end

    expires_at = System.monotonic_time(:second) + ttl
    :ets.insert(@table, {key, encoded, expires_at})
  end

  defp fetch_ets(key) do
    now = System.monotonic_time(:second)

    case :ets.lookup(@table, key) do
      [{^key, encoded, expires_at}] when expires_at > now ->
        decode_cached(encoded)

      [{^key, _encoded, _expired}] ->
        :ets.delete(@table, key)
        :miss

      [] ->
        :miss
    end
  end

  defp decode_cached(raw) do
    case Jason.decode(raw) do
      {:ok, decoded} -> {:ok, decoded}
      _ -> :miss
    end
  end

  defp canonical_json(term) when is_map(term) do
    entries =
      term
      |> Enum.sort_by(fn {k, _} -> to_string(k) end)
      |> Enum.map_join(",", fn {k, v} ->
        Jason.encode!(to_string(k)) <> ":" <> canonical_json(v)
      end)

    "{" <> entries <> "}"
  end

  defp canonical_json(term) when is_list(term) do
    "[" <> Enum.map_join(term, ",", &canonical_json/1) <> "]"
  end

  defp canonical_json(term), do: Jason.encode!(term)

  defp emit_telemetry(endpoint, result) do
    :telemetry.execute(
      [:waarn, :cache, :access],
      %{count: 1},
      %{endpoint: endpoint, result: result}
    )
  end
end
