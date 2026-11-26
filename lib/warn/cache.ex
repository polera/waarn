defmodule Warn.Cache do
  use GenServer

  @table :warn_response_cache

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
    apply_remote_reset()
    Warn.Cluster.broadcast(:cache_flush)
    :ok
  end

  def apply_remote_reset do
    :ets.delete_all_objects(@table)
    :ok
  end

  def enabled? do
    Map.get(Warn.Config.cache_settings(), :enabled, false)
  end

  def ttl_seconds do
    Map.get(Warn.Config.cache_settings(), :ttl_seconds, 300)
  end

  def cache_key(endpoint, params) do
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
        "response_format"
      ])
      |> canonical_json()

    digest = :crypto.hash(:sha256, "#{endpoint}:" <> canonical) |> Base.encode16(case: :lower)
    "cache:#{endpoint}:#{digest}"
  end

  def get(endpoint, params, opts \\ []) do
    if enabled?() and not Keyword.get(opts, :no_cache, false) do
      key = cache_key(endpoint, params)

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
      key = cache_key(endpoint, params)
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

  defp fetch_raw(key) do
    case Process.whereis(Warn.Valkey) do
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

    case Process.whereis(Warn.Valkey) do
      nil ->
        expires_at = System.monotonic_time(:second) + ttl
        :ets.insert(@table, {key, encoded, expires_at})

      conn ->
        case Redix.command(conn, ["SETEX", key, ttl, encoded]) do
          {:ok, _} ->
            :ok

          _ ->
            expires_at = System.monotonic_time(:second) + ttl
            :ets.insert(@table, {key, encoded, expires_at})
        end
    end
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
      [:warn, :cache, :access],
      %{count: 1},
      %{endpoint: endpoint, result: result}
    )
  end
end
