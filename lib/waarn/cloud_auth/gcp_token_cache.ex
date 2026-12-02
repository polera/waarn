defmodule Waarn.CloudAuth.GcpTokenCache do
  use GenServer

  @table :waarn_gcp_token_cache
  @refresh_margin_seconds 300
  @max_ttl_seconds 3_300

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  def fetch(key, fetch_fun) when is_function(fetch_fun, 0) do
    now = System.os_time(:second)

    case lookup(key, now) do
      {:ok, token} ->
        {:ok, token}

      :miss ->
        case fetch_fun.() do
          {:ok, %{token: token, expires: expires}}
          when is_binary(token) and is_integer(expires) ->
            valid_until = compute_valid_until(expires, now)
            if valid_until > now, do: store(key, token, valid_until)
            {:ok, token}

          {:ok, %{token: token}} when is_binary(token) ->
            {:ok, token}

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  def clear do
    if :ets.whereis(@table) != :undefined do
      :ets.delete_all_objects(@table)
    end

    :ok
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

  defp lookup(key, now) do
    if :ets.whereis(@table) != :undefined do
      case :ets.lookup(@table, key) do
        [{^key, token, valid_until}] when now < valid_until -> {:ok, token}
        _ -> :miss
      end
    else
      :miss
    end
  end

  defp store(key, token, valid_until) do
    if :ets.whereis(@table) != :undefined do
      :ets.insert(@table, {key, token, valid_until})
    end

    :ok
  end

  defp compute_valid_until(expires, now) do
    capped = min(expires, now + @max_ttl_seconds)

    if capped - @refresh_margin_seconds > now do
      capped - @refresh_margin_seconds
    else
      max(capped - 5, now)
    end
  end
end
