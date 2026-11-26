defmodule Warn.Auth do
  use GenServer

  alias Warn.Queries.Auth, as: AuthQueries

  @table :warn_auth_store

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

  def master_key do
    Application.get_env(:warn, :master_key)
  end

  def put_master_key(key) do
    Application.put_env(:warn, :master_key, key)
  end

  def auth_required? do
    case master_key() do
      key when is_binary(key) and key != "" -> true
      _ -> false
    end
  end

  def authenticate(token) when is_binary(token) and token != "" do
    cond do
      is_binary(master_key()) and master_key() != "" and
          Plug.Crypto.secure_compare(token, master_key()) ->
        {:ok,
         %{
           type: :master,
           id: "master",
           allowed_models: [],
           max_budget_usd: nil,
           rpm_limit: nil,
           tpm_limit: nil
         }}

      true ->
        hash = hash_key(token)

        case fetch_key_by_hash(hash) do
          {:ok, key_record} -> validate_key(key_record)
          :error -> {:error, :invalid_api_key}
        end
    end
  end

  def authenticate(_), do: {:error, :missing_api_key}

  def authenticate_admin(token) do
    if auth_required?() do
      case authenticate(token) do
        {:ok, %{type: :master} = principal} -> {:ok, principal}
        {:ok, _} -> {:error, :forbidden}
        error -> error
      end
    else
      {:ok, %{type: :master, id: "master"}}
    end
  end

  def authorize_model(%{type: :master}, _model), do: :ok
  def authorize_model(%{allowed_models: []}, _model), do: :ok
  def authorize_model(%{allowed_models: nil}, _model), do: :ok

  def authorize_model(%{allowed_models: allowed}, model) do
    if model in allowed do
      :ok
    else
      {:error, :model_not_allowed}
    end
  end

  def generate_key(params \\ %{}) do
    raw_key = "sk-warn-" <> (:crypto.strong_rand_bytes(24) |> Base.url_encode64(padding: false))
    key_prefix = String.slice(raw_key, 0, 12)
    key_hash = hash_key(raw_key)
    now = DateTime.utc_now()
    id = Ecto.UUID.generate()

    record = %{
      id: id,
      type: :virtual_key,
      key_prefix: key_prefix,
      key_hash: key_hash,
      organization_id: params["organization_id"],
      team_id: params["team_id"],
      user_id: params["user_id"],
      allowed_models: List.wrap(params["allowed_models"] || []),
      max_budget_usd: parse_float(params["max_budget_usd"]),
      rpm_limit: parse_int(params["rpm_limit"]),
      tpm_limit: parse_int(params["tpm_limit"]),
      expires_at: parse_datetime(params["expires_at"]),
      inserted_at: now,
      updated_at: now
    }

    :ets.insert(@table, {{:key, key_hash}, record})
    :ets.insert(@table, {{:key_id, id}, key_hash})
    Warn.Cluster.broadcast({:key_upsert, record})
    persist_async(fn -> AuthQueries.insert_api_key(dump_uuids(Map.delete(record, :type))) end)

    {:ok, Map.put(record, :key, raw_key)}
  end

  def get_key_info(raw_key_or_id) when is_binary(raw_key_or_id) do
    case fetch_key_by_hash(hash_key(raw_key_or_id)) do
      {:ok, record} ->
        {:ok, record}

      :error ->
        case :ets.lookup(@table, {:key_id, raw_key_or_id}) do
          [{_, hash}] -> fetch_key_by_hash(hash)
          [] -> {:error, :not_found}
        end
    end
  end

  def update_key(raw_key_or_id, params) do
    with {:ok, record} <- get_key_info(raw_key_or_id) do
      updated =
        record
        |> maybe_update(:allowed_models, params, "allowed_models", &List.wrap/1)
        |> maybe_update(:max_budget_usd, params, "max_budget_usd", &parse_float/1)
        |> maybe_update(:rpm_limit, params, "rpm_limit", &parse_int/1)
        |> maybe_update(:tpm_limit, params, "tpm_limit", &parse_int/1)
        |> maybe_update(:expires_at, params, "expires_at", &parse_datetime/1)
        |> Map.put(:updated_at, DateTime.utc_now())

      :ets.insert(@table, {{:key, record.key_hash}, updated})
      Warn.Cluster.broadcast({:key_upsert, updated})
      {:ok, updated}
    end
  end

  def delete_key(raw_key_or_id) do
    with {:ok, record} <- get_key_info(raw_key_or_id) do
      apply_remote_key_delete(record.key_hash, record.id)
      Warn.Cluster.broadcast({:key_delete, record.key_hash, record.id})
      persist_async(fn -> AuthQueries.delete_api_key_by_hash(key_hash: record.key_hash) end)
      :ok
    end
  end

  def apply_remote_key_upsert(record) do
    :ets.insert(@table, {{:key, record.key_hash}, record})
    :ets.insert(@table, {{:key_id, record.id}, record.key_hash})
    :ok
  end

  def apply_remote_key_delete(key_hash, id) do
    :ets.delete(@table, {:key, key_hash})
    :ets.delete(@table, {:key_id, id})
    :ok
  end

  def hydrate_from_repo do
    if repo_started?() do
      hydrate_orgs()
      hydrate_teams()
      hydrate_users()
      hydrate_keys()
    end

    :ok
  end

  defp hydrate_orgs do
    case AuthQueries.list_organizations([]) do
      {:ok, rows} ->
        Enum.each(rows, fn row ->
          org = normalize_db_row(row)
          :ets.insert(@table, {{:org, org.id}, org})
        end)

      _ ->
        :ok
    end
  end

  defp hydrate_teams do
    case AuthQueries.list_teams([]) do
      {:ok, rows} ->
        Enum.each(rows, fn row ->
          team = normalize_db_row(row)
          :ets.insert(@table, {{:team, team.id}, team})
        end)

      _ ->
        :ok
    end
  end

  defp hydrate_users do
    case AuthQueries.list_users([]) do
      {:ok, rows} ->
        Enum.each(rows, fn row ->
          user = normalize_db_row(row)
          :ets.insert(@table, {{:user, user.id}, user})
        end)

      _ ->
        :ok
    end
  end

  defp hydrate_keys do
    case AuthQueries.list_api_keys([]) do
      {:ok, rows} ->
        Enum.each(rows, fn row ->
          record = row |> normalize_db_row() |> Map.put(:type, :virtual_key)
          :ets.insert(@table, {{:key, record.key_hash}, record})
          :ets.insert(@table, {{:key_id, record.id}, record.key_hash})
        end)

      _ ->
        :ok
    end
  end

  defp normalize_db_row(row) do
    row
    |> Map.new(fn
      {k, %Decimal{} = d} ->
        {k, Decimal.to_float(d)}

      {k, <<_::128>> = bin} when k in [:id, :organization_id, :team_id, :user_id] ->
        {k, Ecto.UUID.load!(bin)}

      {k, v} ->
        {k, v}
    end)
  end

  def list_keys do
    :ets.match_object(@table, {{:key, :_}, :_})
    |> Enum.map(fn {_, record} -> record end)
    |> Enum.sort_by(& &1.inserted_at, {:desc, DateTime})
  end

  def create_organization(params) do
    now = DateTime.utc_now()

    org = %{
      id: Ecto.UUID.generate(),
      name: params["name"] || "default",
      max_budget_usd: parse_float(params["max_budget_usd"]),
      budget_reset_at: parse_datetime(params["budget_reset_at"]),
      inserted_at: now,
      updated_at: now
    }

    :ets.insert(@table, {{:org, org.id}, org})
    persist_async(fn -> AuthQueries.insert_organization(dump_uuids(org)) end)
    {:ok, org}
  end

  def list_organizations do
    :ets.match_object(@table, {{:org, :_}, :_})
    |> Enum.map(fn {_, org} -> org end)
  end

  def get_organization(nil), do: nil

  def get_organization(id) do
    case :ets.lookup(@table, {:org, id}) do
      [{_, org}] -> org
      [] -> nil
    end
  end

  def create_team(params) do
    now = DateTime.utc_now()

    team = %{
      id: Ecto.UUID.generate(),
      organization_id: params["organization_id"],
      name: params["name"] || "default",
      max_budget_usd: parse_float(params["max_budget_usd"]),
      rpm_limit: parse_int(params["rpm_limit"]),
      tpm_limit: parse_int(params["tpm_limit"]),
      inserted_at: now,
      updated_at: now
    }

    :ets.insert(@table, {{:team, team.id}, team})
    persist_async(fn -> AuthQueries.insert_team(dump_uuids(team)) end)
    {:ok, team}
  end

  def list_teams do
    :ets.match_object(@table, {{:team, :_}, :_})
    |> Enum.map(fn {_, team} -> team end)
  end

  def get_team(nil), do: nil

  def get_team(id) do
    case :ets.lookup(@table, {:team, id}) do
      [{_, team}] -> team
      [] -> nil
    end
  end

  def create_user(params) do
    now = DateTime.utc_now()

    user = %{
      id: Ecto.UUID.generate(),
      team_id: params["team_id"],
      email: params["email"] || "",
      role: params["role"] || "member",
      max_budget_usd: parse_float(params["max_budget_usd"]),
      inserted_at: now,
      updated_at: now
    }

    :ets.insert(@table, {{:user, user.id}, user})
    persist_async(fn -> AuthQueries.insert_user(dump_uuids(user)) end)
    {:ok, user}
  end

  def list_users do
    :ets.match_object(@table, {{:user, :_}, :_})
    |> Enum.map(fn {_, user} -> user end)
  end

  def hash_key(raw_key) do
    :crypto.hash(:sha256, raw_key)
    |> Base.encode16(case: :lower)
  end

  defp fetch_key_by_hash(hash) do
    case :ets.lookup(@table, {:key, hash}) do
      [{_, record}] ->
        {:ok, record}

      [] ->
        if repo_started?() do
          case AuthQueries.find_api_key_by_hash(key_hash: hash) do
            {:ok, [row | _]} ->
              record = row |> normalize_db_row() |> Map.put(:type, :virtual_key)
              :ets.insert(@table, {{:key, hash}, record})
              {:ok, record}

            _ ->
              :error
          end
        else
          :error
        end
    end
  end

  defp validate_key(%{expires_at: %DateTime{} = expires_at} = record) do
    if DateTime.compare(DateTime.utc_now(), expires_at) == :gt do
      {:error, :api_key_expired}
    else
      {:ok, record}
    end
  end

  defp validate_key(record), do: {:ok, record}

  defp persist_async(fun) do
    if repo_started?() do
      Task.start(fn ->
        try do
          fun.()
        rescue
          _ -> :ok
        end
      end)
    end
  end

  defp repo_started? do
    Process.whereis(Warn.Repo) != nil
  end

  defp dump_uuids(map) do
    Enum.reduce([:id, :organization_id, :team_id, :user_id], map, fn field, acc ->
      case Map.get(acc, field) do
        val when is_binary(val) ->
          case Ecto.UUID.dump(val) do
            {:ok, bin} -> Map.put(acc, field, bin)
            :error -> acc
          end

        _ ->
          acc
      end
    end)
  end

  defp maybe_update(record, field, params, key, transform) do
    if Map.has_key?(params, key) do
      Map.put(record, field, transform.(Map.get(params, key)))
    else
      record
    end
  end

  defp parse_int(nil), do: nil
  defp parse_int(val) when is_integer(val), do: val

  defp parse_int(val) when is_binary(val) do
    case Integer.parse(val) do
      {n, ""} -> n
      _ -> nil
    end
  end

  defp parse_int(_), do: nil

  defp parse_float(nil), do: nil
  defp parse_float(val) when is_float(val), do: val
  defp parse_float(val) when is_integer(val), do: val * 1.0

  defp parse_float(val) when is_binary(val) do
    case Float.parse(val) do
      {n, ""} -> n
      _ -> nil
    end
  end

  defp parse_float(_), do: nil

  defp parse_datetime(nil), do: nil
  defp parse_datetime(%DateTime{} = dt), do: dt

  defp parse_datetime(str) when is_binary(str) do
    case DateTime.from_iso8601(str) do
      {:ok, dt, _} -> dt
      _ -> nil
    end
  end

  defp parse_datetime(_), do: nil
end
