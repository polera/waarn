defmodule Waarn.Auth do
  use GenServer

  require Logger

  alias Waarn.Audit
  alias Waarn.Queries.Auth, as: AuthQueries

  @table :waarn_auth_store
  @user_roles ~w(member org_admin global_admin)
  @sub_key_assignment_fields [:user_id, :team_id, :organization_id]
  @sub_key_prefix "sk-waarn-sub-"
  @key_prefix "sk-waarn-"
  @secret_bytes 24
  @encoded_secret_bytes 32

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

    {:ok, %{}, {:continue, :hydrate}}
  end

  @impl true
  def handle_continue(:hydrate, state) do
    hydrate_from_repo()
    {:noreply, state}
  end

  def reset do
    :ets.delete_all_objects(@table)
    :ok
  end

  def master_key do
    Application.get_env(:waarn, :master_key)
  end

  def put_master_key(key) do
    Application.put_env(:waarn, :master_key, key)
  end

  def allow_open_dev_mode? do
    Application.get_env(:waarn, :allow_open_dev_mode, false)
  end

  def auth_required? do
    case master_key() do
      key when is_binary(key) and key != "" -> true
      _ -> not allow_open_dev_mode?()
    end
  end

  def master_key_fingerprint do
    case master_key() do
      key when is_binary(key) and key != "" ->
        :crypto.hash(:sha256, "master_fp:" <> key) |> Base.encode16(case: :lower)

      _ ->
        nil
    end
  end

  def authenticate(token) when is_binary(token) and token != "" do
    mk = master_key()

    cond do
      is_binary(mk) and mk != "" and constant_time_equal?(token, mk) ->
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

        result =
          if Waarn.KeySync.enabled?(),
            do: Waarn.KeySync.lookup(hash),
            else: fetch_key_by_hash(hash)

        case result do
          {:ok, key_record} -> validate_key(key_record)
          :error -> {:error, :invalid_api_key}
          {:error, _} = error -> error
        end
    end
  end

  def authenticate(_), do: {:error, :missing_api_key}

  def authenticate_admin(token) do
    if auth_required?() do
      case authenticate(token) do
        {:ok, %{type: :master} = principal} ->
          {:ok, principal}

        {:ok, principal} ->
          cond do
            not Waarn.StateSync.ready?() -> {:error, :state_sync_unavailable}
            global_admin?(principal) -> {:ok, principal}
            true -> {:error, :forbidden}
          end

        error ->
          error
      end
    else
      {:ok, %{type: :master, id: "master"}}
    end
  end

  def authorize_model(nil, _model), do: :ok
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
    attrs = %{
      organization_id: blank_to_nil(params["organization_id"]),
      team_id: blank_to_nil(params["team_id"]),
      user_id: blank_to_nil(params["user_id"]),
      is_sub_key: false
    }

    create_key(params, attrs, nil)
  end

  def generate_sub_key(params, scope) do
    with true <- Waarn.StateSync.ready?(),
         {:ok, user_id} <- find_sub_key_user_id(params["user_email"]),
         {:ok, assignment, max_ttl} <- sub_key_context(user_id),
         :ok <- authorize_sub_key_target(scope, assignment),
         :ok <- check_sub_key_placement(params, assignment) do
      create_key(params, Map.put(assignment, :is_sub_key, true), max_ttl)
    else
      false -> {:error, :state_sync_unavailable}
      {:error, _} = error -> error
    end
  end

  defp create_key(params, attrs, max_ttl) do
    now = DateTime.utc_now()
    allowed_models = List.wrap(params["allowed_models"] || [])

    with {:ok, expires_at} <- parse_datetime(params["expires_at"], :invalid_expires_at),
         {:ok, max_budget_usd} <- parse_non_neg_float(params["max_budget_usd"]),
         {:ok, rpm_limit} <- parse_non_neg_int(params["rpm_limit"]),
         {:ok, tpm_limit} <- parse_non_neg_int(params["tpm_limit"]),
         :ok <-
           validate_key_creation(
             attrs.is_sub_key,
             max_budget_usd,
             expires_at,
             allowed_models,
             now,
             max_ttl
           ) do
      prefix = if attrs.is_sub_key, do: @sub_key_prefix, else: @key_prefix

      raw_key =
        prefix <> Base.url_encode64(:crypto.strong_rand_bytes(@secret_bytes), padding: false)

      key_prefix = binary_part(raw_key, 0, byte_size(prefix) + 3)
      key_hash = hash_key(raw_key)
      id = Ecto.UUID.generate()

      record =
        Map.merge(attrs, %{
          id: id,
          type: :virtual_key,
          key_prefix: key_prefix,
          key_hash: key_hash,
          allowed_models: allowed_models,
          max_budget_usd: max_budget_usd,
          rpm_limit: rpm_limit,
          tpm_limit: tpm_limit,
          expires_at: expires_at,
          inserted_at: now,
          updated_at: now
        })

      with :ok <-
             persist_sync(fn ->
               AuthQueries.insert_api_key(dump_uuids(Map.delete(record, :type)))
             end) do
        :ets.insert(@table, {{:key, key_hash}, record})
        :ets.insert(@table, {{:key_id, id}, key_hash})
        Waarn.Cluster.broadcast({:key_upsert, record})

        Audit.log("key.create", %{
          key_id: id,
          prefix: key_prefix,
          user_id: record.user_id,
          sub_key: record.is_sub_key
        })

        {:ok, Map.put(record, :key, raw_key)}
      end
    end
  end

  defp find_sub_key_user_id(value) do
    case blank_to_nil(value) do
      email when is_binary(email) ->
        normalized = String.downcase(email)

        case Enum.filter(list_users(), &(String.downcase(&1.email) == normalized)) do
          [%{id: id}] -> {:ok, id}
          _ -> {:error, :not_found}
        end

      _ ->
        {:error, :invalid_sub_key_user}
    end
  end

  defp authorize_sub_key_target(:all, _assignment), do: :ok

  defp authorize_sub_key_target({:organization, id}, %{organization_id: id}) when is_binary(id),
    do: :ok

  defp authorize_sub_key_target(_scope, _assignment), do: {:error, :forbidden}

  defp check_sub_key_placement(params, assignment) do
    if Enum.all?([:organization_id, :team_id], fn field ->
         key = Atom.to_string(field)
         not Map.has_key?(params, key) or blank_to_nil(params[key]) == assignment[field]
       end) do
      :ok
    else
      {:error, :invalid_sub_key_assignment}
    end
  end

  defp sub_key_context(user_id) do
    with %{team_id: team_id} <- get_user(user_id),
         {:ok, team} <- sub_key_scope_record(team_id, &get_team/1),
         org_id = team[:organization_id],
         {:ok, org} <- sub_key_scope_record(org_id, &get_organization/1) do
      max_ttl =
        Enum.min(
          Enum.reject([team[:max_sub_key_ttl_seconds], org[:max_sub_key_ttl_seconds]], &is_nil/1),
          fn -> nil end
        )

      {:ok, %{user_id: user_id, team_id: team_id, organization_id: org_id}, max_ttl}
    else
      nil -> {:error, :not_found}
      {:error, _} = error -> error
    end
  end

  defp sub_key_scope_record(nil, _lookup), do: {:ok, %{}}

  defp sub_key_scope_record(id, lookup) do
    case lookup.(id) do
      nil -> {:error, :invalid_sub_key_assignment}
      record -> {:ok, record}
    end
  end

  defp validate_key_creation(false, _budget, _expires_at, _models, _now, _max_ttl), do: :ok

  defp validate_key_creation(true, budget, expires_at, models, now, max_ttl) do
    with :ok <- validate_sub_key_budget(budget),
         :ok <- validate_sub_key_models(models) do
      validate_sub_key_expiration(expires_at, now, now, max_ttl)
    end
  end

  defp validate_sub_key_budget(nil), do: {:error, :sub_key_budget_required}
  defp validate_sub_key_budget(_budget), do: :ok

  defp validate_sub_key_models(models) do
    if Enum.all?(models, &is_binary/1), do: :ok, else: {:error, :invalid_key_models}
  end

  defp validate_sub_key_expiration(nil, _now, _issued_at, _max_ttl),
    do: {:error, :invalid_sub_key_expiration}

  defp validate_sub_key_expiration(expires_at, now, issued_at, max_ttl) do
    cond do
      DateTime.compare(expires_at, now) != :gt ->
        {:error, :invalid_sub_key_expiration}

      max_ttl && DateTime.compare(expires_at, DateTime.add(issued_at, max_ttl, :second)) == :gt ->
        {:error, {:sub_key_lifetime_exceeded, max_ttl}}

      true ->
        :ok
    end
  end

  def get_key_info(raw_key_or_id) when is_binary(raw_key_or_id) do
    if Waarn.KeySync.enabled?() do
      case Waarn.KeySync.lookup(hash_key(raw_key_or_id)) do
        {:ok, _} = found ->
          found

        _ ->
          case Waarn.KeySync.lookup_id(raw_key_or_id) do
            {:ok, _} = found -> found
            _ -> {:error, :not_found}
          end
      end
    else
      get_local_key_info(raw_key_or_id)
    end
  end

  defp get_local_key_info(raw_key_or_id) do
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
    with {:ok, record} <- get_key_info(raw_key_or_id),
         {:ok, max_budget_usd} <-
           maybe_parse_non_neg_float(params, "max_budget_usd", record.max_budget_usd),
         {:ok, rpm_limit} <- maybe_parse_non_neg_int(params, "rpm_limit", record.rpm_limit),
         {:ok, tpm_limit} <- maybe_parse_non_neg_int(params, "tpm_limit", record.tpm_limit),
         {:ok, expires_at} <-
           maybe_parse_datetime(params, "expires_at", record.expires_at, :invalid_expires_at) do
      updated =
        record
        |> maybe_update(:organization_id, params, "organization_id", &blank_to_nil/1)
        |> maybe_update(:team_id, params, "team_id", &blank_to_nil/1)
        |> maybe_update(:user_id, params, "user_id", &blank_to_nil/1)
        |> maybe_update(:allowed_models, params, "allowed_models", &List.wrap/1)
        |> Map.put(:max_budget_usd, max_budget_usd)
        |> Map.put(:rpm_limit, rpm_limit)
        |> Map.put(:tpm_limit, tpm_limit)
        |> Map.put(:expires_at, expires_at)
        |> Map.put(:updated_at, DateTime.utc_now())

      with :ok <- validate_key_update(record, updated),
           :ok <-
             persist_sync(fn ->
               AuthQueries.update_api_key(dump_uuids(Map.delete(updated, :type)))
             end) do
        :ets.insert(@table, {{:key, record.key_hash}, updated})
        Waarn.Cluster.broadcast({:key_upsert, updated})
        Audit.log("key.update", %{key_id: record.id, prefix: record.key_prefix})
        {:ok, updated}
      end
    end
  end

  defp validate_key_update(%{is_sub_key: true} = record, updated) do
    with :ok <- check_unchanged_assignment(record, updated),
         {:ok, max_ttl} <- sub_key_lifetime(record),
         :ok <- validate_sub_key_budget(updated.max_budget_usd),
         :ok <- validate_sub_key_models(updated.allowed_models) do
      if updated.expires_at == record.expires_at do
        :ok
      else
        validate_sub_key_expiration(
          updated.expires_at,
          updated.updated_at,
          record.inserted_at,
          max_ttl
        )
      end
    end
  end

  defp validate_key_update(_record, _updated), do: :ok

  defp check_unchanged_assignment(record, updated) do
    if Map.take(record, @sub_key_assignment_fields) ==
         Map.take(updated, @sub_key_assignment_fields),
       do: :ok,
       else: {:error, :invalid_sub_key_assignment}
  end

  defp sub_key_lifetime(record) do
    assignment = Map.take(record, @sub_key_assignment_fields)

    case sub_key_context(record.user_id) do
      {:ok, ^assignment, max_ttl} -> {:ok, max_ttl}
      _ -> {:error, :invalid_sub_key_assignment}
    end
  end

  def delete_key(raw_key_or_id) do
    with {:ok, record} <- get_key_info(raw_key_or_id),
         :ok <-
           persist_sync(fn -> AuthQueries.delete_api_key_by_hash(key_hash: record.key_hash) end) do
      apply_remote_key_delete(record.key_hash, record.id)
      Waarn.Cluster.broadcast({:key_delete, record.key_hash, record.id})
      Audit.log("key.delete", %{key_id: record.id, prefix: record.key_prefix})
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
      unless Waarn.StateSync.enabled?() do
        hydrate_orgs()
        hydrate_teams()
        hydrate_users()
      end

      unless Waarn.KeySync.enabled?(), do: hydrate_keys()
    end

    :ok
  end

  def identities_snapshot do
    with {:ok, orgs} <- AuthQueries.list_organizations([]),
         {:ok, teams} <- AuthQueries.list_teams([]),
         {:ok, users} <- AuthQueries.list_users([]) do
      {:ok, %{org: by_id(orgs), team: by_id(teams), user: by_id(users)}}
    end
  end

  defp by_id(rows) do
    Map.new(rows, fn row ->
      record = normalize_db_row(row)
      {record.id, record}
    end)
  end

  defp identity_records(type) do
    case Waarn.StateSync.get(:identities, fn -> nil end) do
      nil -> Enum.map(:ets.match_object(@table, {{type, :_}, :_}), &elem(&1, 1))
      identities -> identities |> Map.fetch!(type) |> Map.values()
    end
    |> Enum.sort_by(& &1.inserted_at, {:desc, DateTime})
  end

  defp identity(type, id) do
    case Waarn.StateSync.get(:identities, fn -> nil end) do
      nil ->
        case :ets.lookup(@table, {type, id}) do
          [{_, record}] -> record
          [] -> nil
        end

      identities ->
        identities |> Map.fetch!(type) |> Map.get(id)
    end
  end

  defp hydrate_orgs do
    case AuthQueries.list_organizations([]) do
      {:ok, rows} ->
        Enum.each(rows, fn row ->
          org = normalize_db_row(row)
          :ets.insert(@table, {{:org, org.id}, org})
        end)

      {:error, reason} ->
        Logger.error("org hydration failed: #{inspect(reason)}")
    end
  end

  defp hydrate_teams do
    case AuthQueries.list_teams([]) do
      {:ok, rows} ->
        Enum.each(rows, fn row ->
          team = normalize_db_row(row)
          :ets.insert(@table, {{:team, team.id}, team})
        end)

      {:error, reason} ->
        Logger.error("team hydration failed: #{inspect(reason)}")
    end
  end

  defp hydrate_users do
    case AuthQueries.list_users([]) do
      {:ok, rows} ->
        Enum.each(rows, fn row ->
          user = normalize_db_row(row)
          :ets.insert(@table, {{:user, user.id}, user})
        end)

      {:error, reason} ->
        Logger.error("user hydration failed: #{inspect(reason)}")
    end
  end

  def key_changes(revision) do
    with {:ok, rows} <- AuthQueries.list_key_changes(revision: revision) do
      {:ok,
       Enum.map(rows, fn row ->
         record =
           if row.id do
             row
             |> Map.drop([:revision, :key_id])
             |> normalize_db_row()
             |> Map.put(:type, :virtual_key)
           end

         {row.revision, Ecto.UUID.load!(row.key_id), record}
       end)}
    end
  end

  def key_snapshot do
    with {:ok, rows} <- AuthQueries.list_api_keys([]) do
      {:ok, Enum.map(rows, &(&1 |> normalize_db_row() |> Map.put(:type, :virtual_key)))}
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

      {:error, reason} ->
        Logger.error("api_key hydration failed: #{inspect(reason)}")
    end
  end

  defp normalize_db_row(row) do
    row
    |> Map.new(fn
      {k, %Decimal{} = d} ->
        {k, Decimal.to_float(d)}

      {k, <<_::128>> = bin} when k in [:id, :organization_id, :team_id, :user_id] ->
        {k, Ecto.UUID.load!(bin)}

      {k, %NaiveDateTime{} = ndt} ->
        {k, DateTime.from_naive!(ndt, "Etc/UTC")}

      {k, v} ->
        {k, v}
    end)
  end

  def list_keys do
    if Waarn.KeySync.enabled?() do
      Waarn.KeySync.records()
    else
      Enum.map(:ets.match_object(@table, {{:key, :_}, :_}), &elem(&1, 1))
    end
    |> Enum.sort_by(& &1.inserted_at, {:desc, DateTime})
  end

  def create_organization(params) do
    with {:ok, max_budget_usd} <- parse_non_neg_float(params["max_budget_usd"]),
         {:ok, max_sub_key_ttl_seconds} <- parse_sub_key_ttl(params),
         {:ok, budget_reset_at} <- parse_datetime(params["budget_reset_at"], :invalid_datetime) do
      now = DateTime.utc_now()

      org = %{
        id: Ecto.UUID.generate(),
        name: non_empty_string(params["name"], "default"),
        max_budget_usd: max_budget_usd,
        max_sub_key_ttl_seconds: max_sub_key_ttl_seconds,
        budget_reset_at: budget_reset_at,
        inserted_at: now,
        updated_at: now
      }

      with :ok <- persist_sync(fn -> AuthQueries.insert_organization(dump_uuids(org)) end) do
        apply_remote_org_upsert(org)
        Waarn.Cluster.broadcast({:org_upsert, org})
        Audit.log("org.create", %{org_id: org.id, name: org.name})
        {:ok, org}
      end
    end
  end

  def update_organization(id, params) when is_binary(id) do
    case get_organization(id) do
      nil ->
        {:error, :not_found}

      org ->
        with {:ok, max_budget_usd} <-
               maybe_parse_non_neg_float(params, "max_budget_usd", org.max_budget_usd),
             {:ok, max_sub_key_ttl_seconds} <-
               parse_sub_key_ttl(params, org[:max_sub_key_ttl_seconds]),
             {:ok, budget_reset_at} <-
               maybe_parse_datetime(
                 params,
                 "budget_reset_at",
                 org[:budget_reset_at],
                 :invalid_datetime
               ) do
          updated =
            org
            |> maybe_update(:name, params, "name", &non_empty_string(&1, org.name))
            |> Map.put(:max_budget_usd, max_budget_usd)
            |> Map.put(:max_sub_key_ttl_seconds, max_sub_key_ttl_seconds)
            |> Map.put(:budget_reset_at, budget_reset_at)
            |> Map.put(:updated_at, DateTime.utc_now())

          with :ok <- persist_sync(fn -> AuthQueries.update_organization(dump_uuids(updated)) end) do
            apply_remote_org_upsert(updated)
            Waarn.Cluster.broadcast({:org_upsert, updated})
            Audit.log("org.update", %{org_id: updated.id, name: updated.name})
            {:ok, updated}
          end
        end
    end
  end

  def delete_organization(id) when is_binary(id) do
    case get_organization(id) do
      nil ->
        {:error, :not_found}

      org ->
        with :ok <- persist_sync(fn -> AuthQueries.delete_organization(dump_uuids(%{id: id})) end) do
          apply_remote_org_delete(id)
          Waarn.Cluster.broadcast({:org_delete, id})
          Audit.log("org.delete", %{org_id: id, name: org.name})
          :ok
        end
    end
  end

  def apply_remote_org_upsert(org) do
    :ets.insert(@table, {{:org, org.id}, org})
    :ok
  end

  def apply_remote_org_delete(id) do
    :ets.delete(@table, {:org, id})

    list_teams()
    |> Enum.filter(&(&1.organization_id == id))
    |> Enum.each(fn team -> apply_remote_team_delete(team.id) end)

    unless Waarn.KeySync.enabled?() do
      list_keys()
      |> Enum.filter(&(&1.organization_id == id))
      |> Enum.each(fn key ->
        updated = %{key | organization_id: nil}
        :ets.insert(@table, {{:key, key.key_hash}, updated})
      end)
    end

    :ok
  end

  def list_organizations, do: identity_records(:org)

  def get_organization(nil), do: nil
  def get_organization(id), do: identity(:org, id)

  def create_team(params) do
    with {:ok, max_budget_usd} <- parse_non_neg_float(params["max_budget_usd"]),
         {:ok, rpm_limit} <- parse_non_neg_int(params["rpm_limit"]),
         {:ok, tpm_limit} <- parse_non_neg_int(params["tpm_limit"]),
         {:ok, max_sub_key_ttl_seconds} <- parse_sub_key_ttl(params) do
      now = DateTime.utc_now()

      team = %{
        id: Ecto.UUID.generate(),
        organization_id: blank_to_nil(params["organization_id"]),
        name: non_empty_string(params["name"], "default"),
        max_budget_usd: max_budget_usd,
        max_sub_key_ttl_seconds: max_sub_key_ttl_seconds,
        rpm_limit: rpm_limit,
        tpm_limit: tpm_limit,
        inserted_at: now,
        updated_at: now
      }

      with :ok <- persist_sync(fn -> AuthQueries.insert_team(dump_uuids(team)) end) do
        apply_remote_team_upsert(team)
        Waarn.Cluster.broadcast({:team_upsert, team})
        Audit.log("team.create", %{team_id: team.id, name: team.name})
        {:ok, team}
      end
    end
  end

  def update_team(id, params) when is_binary(id) do
    case get_team(id) do
      nil ->
        {:error, :not_found}

      team ->
        organization_id = blank_to_nil(Map.get(params, "organization_id", team.organization_id))

        with :ok <- validate_team_organization(team.id, organization_id),
             {:ok, max_budget_usd} <-
               maybe_parse_non_neg_float(params, "max_budget_usd", team.max_budget_usd),
             {:ok, rpm_limit} <- maybe_parse_non_neg_int(params, "rpm_limit", team.rpm_limit),
             {:ok, tpm_limit} <- maybe_parse_non_neg_int(params, "tpm_limit", team.tpm_limit),
             {:ok, max_sub_key_ttl_seconds} <-
               parse_sub_key_ttl(params, team[:max_sub_key_ttl_seconds]) do
          updated =
            team
            |> maybe_update(:organization_id, params, "organization_id", &blank_to_nil/1)
            |> maybe_update(:name, params, "name", &non_empty_string(&1, team.name))
            |> Map.put(:max_budget_usd, max_budget_usd)
            |> Map.put(:max_sub_key_ttl_seconds, max_sub_key_ttl_seconds)
            |> Map.put(:rpm_limit, rpm_limit)
            |> Map.put(:tpm_limit, tpm_limit)
            |> Map.put(:updated_at, DateTime.utc_now())

          with :ok <- persist_sync(fn -> AuthQueries.update_team(dump_uuids(updated)) end) do
            apply_remote_team_upsert(updated)
            Waarn.Cluster.broadcast({:team_upsert, updated})
            Audit.log("team.update", %{team_id: updated.id, name: updated.name})
            {:ok, updated}
          end
        end
    end
  end

  def delete_team(id) when is_binary(id) do
    case get_team(id) do
      nil ->
        {:error, :not_found}

      team ->
        with :ok <- persist_sync(fn -> AuthQueries.delete_team(dump_uuids(%{id: id})) end) do
          apply_remote_team_delete(id)
          Waarn.Cluster.broadcast({:team_delete, id})
          Audit.log("team.delete", %{team_id: id, name: team.name})
          :ok
        end
    end
  end

  def apply_remote_team_upsert(team) do
    :ets.insert(@table, {{:team, team.id}, team})
    :ok
  end

  def apply_remote_team_delete(id) do
    :ets.delete(@table, {:team, id})

    list_users()
    |> Enum.filter(&(&1.team_id == id))
    |> Enum.each(fn user ->
      :ets.insert(@table, {{:user, user.id}, %{user | team_id: nil}})
    end)

    unless Waarn.KeySync.enabled?() do
      list_keys()
      |> Enum.filter(&(&1.team_id == id))
      |> Enum.each(fn key ->
        :ets.insert(@table, {{:key, key.key_hash}, %{key | team_id: nil}})
      end)
    end

    :ok
  end

  def list_teams, do: identity_records(:team)

  def get_team(nil), do: nil
  def get_team(id), do: identity(:team, id)

  def create_user(params) do
    email = String.trim(to_string(params["email"] || ""))

    team_id = blank_to_nil(params["team_id"])

    with :ok <- validate_unique_email(email, nil),
         {:ok, role} <- parse_user_role(params, "member"),
         :ok <- validate_role_placement(role, team_id),
         {:ok, max_budget_usd} <- parse_non_neg_float(params["max_budget_usd"]) do
      now = DateTime.utc_now()

      user = %{
        id: Ecto.UUID.generate(),
        team_id: blank_to_nil(params["team_id"]),
        email: email,
        role: role,
        max_budget_usd: max_budget_usd,
        inserted_at: now,
        updated_at: now
      }

      with :ok <- persist_sync(fn -> AuthQueries.insert_user(dump_uuids(user)) end) do
        apply_remote_user_upsert(user)
        Waarn.Cluster.broadcast({:user_upsert, user})
        Audit.log("user.create", %{user_id: user.id, email: user.email})
        {:ok, user}
      end
    end
  end

  def update_user(id, params) when is_binary(id) do
    case get_user(id) do
      nil ->
        {:error, :not_found}

      user ->
        next_email =
          if Map.has_key?(params, "email"),
            do: non_empty_string(params["email"], user.email),
            else: user.email

        team_id = blank_to_nil(Map.get(params, "team_id", user.team_id))

        with :ok <- validate_unique_email(next_email, id),
             {:ok, role} <- parse_user_role(params, user.role),
             :ok <- validate_role_placement(role, team_id),
             {:ok, max_budget_usd} <-
               maybe_parse_non_neg_float(params, "max_budget_usd", user.max_budget_usd) do
          updated =
            user
            |> maybe_update(:team_id, params, "team_id", &blank_to_nil/1)
            |> Map.put(:email, next_email)
            |> Map.put(:role, role)
            |> Map.put(:max_budget_usd, max_budget_usd)
            |> Map.put(:updated_at, DateTime.utc_now())

          with :ok <- persist_sync(fn -> AuthQueries.update_user(dump_uuids(updated)) end) do
            apply_remote_user_upsert(updated)
            Waarn.Cluster.broadcast({:user_upsert, updated})
            Audit.log("user.update", %{user_id: updated.id, email: updated.email})
            {:ok, updated}
          end
        end
    end
  end

  def delete_user(id) when is_binary(id) do
    case get_user(id) do
      nil ->
        {:error, :not_found}

      user ->
        with :ok <- persist_sync(fn -> AuthQueries.delete_user(dump_uuids(%{id: id})) end) do
          apply_remote_user_delete(id)
          Waarn.Cluster.broadcast({:user_delete, id})
          Audit.log("user.delete", %{user_id: id, email: user.email})
          :ok
        end
    end
  end

  def apply_remote_user_upsert(user) do
    :ets.insert(@table, {{:user, user.id}, user})
    :ok
  end

  def apply_remote_user_delete(id) do
    :ets.delete(@table, {:user, id})

    unless Waarn.KeySync.enabled?() do
      list_keys()
      |> Enum.filter(&(&1.user_id == id))
      |> Enum.each(fn key ->
        :ets.insert(@table, {{:key, key.key_hash}, %{key | user_id: nil}})
      end)
    end

    :ok
  end

  def list_users, do: identity_records(:user)

  def get_user(nil), do: nil
  def get_user(id), do: identity(:user, id)

  def global_admin?(%{is_sub_key: true}), do: false

  def global_admin?(%{type: :virtual_key, user_id: user_id}) when is_binary(user_id) do
    case get_user(user_id) do
      %{role: "global_admin", team_id: nil} ->
        true

      %{role: "global_admin", team_id: team_id} ->
        match?(%{organization_id: nil}, get_team(team_id))

      _ ->
        false
    end
  end

  def global_admin?(_principal), do: false

  def organization_admin_id(%{is_sub_key: true}), do: nil

  def organization_admin_id(%{type: :virtual_key, user_id: user_id}) do
    with %{role: "org_admin"} = user <- get_user(user_id),
         org_id when is_binary(org_id) <- user_organization_id(user),
         %{} <- get_organization(org_id) do
      org_id
    else
      _ -> nil
    end
  end

  def organization_admin_id(_principal), do: nil

  def user_organization_id(%{team_id: team_id}) do
    case get_team(team_id) do
      %{organization_id: id} -> id
      _ -> nil
    end
  end

  defp validate_role_placement("global_admin", team_id) do
    if user_organization_id(%{team_id: team_id}),
      do: {:error, :global_admin_requires_no_org},
      else: :ok
  end

  defp validate_role_placement(_role, _team_id), do: :ok

  defp validate_team_organization(_team_id, nil), do: :ok

  defp validate_team_organization(team_id, _organization_id) do
    if Enum.any?(list_users(), &(&1.team_id == team_id and &1.role == "global_admin")),
      do: {:error, :global_admin_requires_no_org},
      else: :ok
  end

  def hash_key(<<@sub_key_prefix, _::binary-size(@encoded_secret_bytes)>> = raw_key),
    do: "sub-key:" <> key_digest(raw_key)

  def hash_key(raw_key), do: key_digest(raw_key)

  defp key_digest(value), do: Base.encode16(:crypto.hash(:sha256, value), case: :lower)

  defp constant_time_equal?(a, b) when is_binary(a) and is_binary(b) do
    Plug.Crypto.secure_compare(:crypto.hash(:sha256, a), :crypto.hash(:sha256, b))
  end

  defp validate_unique_email("", _exclude_id), do: {:error, :invalid_email}

  defp validate_unique_email(email, exclude_id) do
    lower = String.downcase(email)

    duplicate? =
      list_users()
      |> Enum.any?(fn u -> u.id != exclude_id and String.downcase(u.email) == lower end)

    if duplicate?, do: {:error, :duplicate_email}, else: :ok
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
              :ets.insert(@table, {{:key_id, record.id}, hash})
              {:ok, record}

            _ ->
              :error
          end
        else
          :error
        end
    end
  end

  defp validate_key(%{is_sub_key: true} = record) do
    case sub_key_lifetime(record) do
      {:ok, _max_ttl} -> validate_key_expiry(record)
      {:error, _reason} -> {:error, :invalid_api_key}
    end
  end

  defp validate_key(record), do: validate_key_expiry(record)

  defp validate_key_expiry(%{expires_at: %DateTime{} = expires_at} = record) do
    if DateTime.compare(expires_at, DateTime.utc_now()) == :gt do
      {:ok, record}
    else
      {:error, :api_key_expired}
    end
  end

  defp validate_key_expiry(%{is_sub_key: true}), do: {:error, :invalid_api_key}
  defp validate_key_expiry(record), do: {:ok, record}

  defp persist_sync(fun) do
    if repo_started?() do
      try do
        case fun.() do
          {:ok, _} ->
            :ok

          :ok ->
            :ok

          {:error, reason} ->
            Logger.error("auth persistence failed: #{inspect(reason)}")
            {:error, :persistence_failed}
        end
      rescue
        err ->
          Logger.error("auth persistence exception: #{Exception.message(err)}")
          {:error, :persistence_failed}
      end
    else
      :ok
    end
  end

  defp repo_started? do
    Process.whereis(Waarn.Repo) != nil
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

  defp blank_to_nil(nil), do: nil
  defp blank_to_nil(""), do: nil

  defp blank_to_nil(val) when is_binary(val) do
    case String.trim(val) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp blank_to_nil(val), do: val

  defp non_empty_string(val, fallback) when is_binary(val) do
    case String.trim(val) do
      "" -> fallback
      trimmed -> trimmed
    end
  end

  defp non_empty_string(_, fallback), do: fallback

  defp maybe_update(record, field, params, key, transform) do
    if Map.has_key?(params, key) do
      Map.put(record, field, transform.(Map.get(params, key)))
    else
      record
    end
  end

  defp parse_user_role(params, current) do
    case Map.fetch(params, "role") do
      :error -> {:ok, current}
      {:ok, role} when role in @user_roles -> {:ok, role}
      {:ok, _} -> {:error, :invalid_role}
    end
  end

  defp maybe_parse_non_neg_float(params, key, current) do
    if Map.has_key?(params, key) do
      parse_non_neg_float(Map.get(params, key))
    else
      {:ok, current}
    end
  end

  defp maybe_parse_non_neg_int(params, key, current) do
    if Map.has_key?(params, key) do
      parse_non_neg_int(Map.get(params, key))
    else
      {:ok, current}
    end
  end

  defp parse_sub_key_ttl(params, current \\ nil) do
    case parse_non_neg_int(blank_to_nil(Map.get(params, "max_sub_key_ttl_seconds", current))) do
      {:ok, nil} -> {:ok, nil}
      {:ok, seconds} when seconds in 1..2_147_483_647 -> {:ok, seconds}
      _ -> {:error, :invalid_sub_key_ttl}
    end
  end

  defp parse_non_neg_int(nil), do: {:ok, nil}
  defp parse_non_neg_int(""), do: {:ok, nil}
  defp parse_non_neg_int(val) when is_integer(val) and val >= 0, do: {:ok, val}
  defp parse_non_neg_int(val) when is_integer(val), do: {:error, :invalid_limit}

  defp parse_non_neg_int(val) when is_binary(val) do
    case Integer.parse(String.trim(val)) do
      {n, ""} when n >= 0 -> {:ok, n}
      _ -> {:error, :invalid_limit}
    end
  end

  defp parse_non_neg_int(_), do: {:error, :invalid_limit}

  defp parse_non_neg_float(nil), do: {:ok, nil}
  defp parse_non_neg_float(""), do: {:ok, nil}
  defp parse_non_neg_float(val) when is_float(val) and val >= 0.0, do: {:ok, val}
  defp parse_non_neg_float(val) when is_integer(val) and val >= 0, do: {:ok, val * 1.0}
  defp parse_non_neg_float(val) when is_number(val), do: {:error, :invalid_budget}

  defp parse_non_neg_float(val) when is_binary(val) do
    case Float.parse(String.trim(val)) do
      {n, ""} when n >= 0.0 -> {:ok, n}
      _ -> {:error, :invalid_budget}
    end
  end

  defp parse_non_neg_float(_), do: {:error, :invalid_budget}

  defp maybe_parse_datetime(params, key, fallback, error_reason) do
    if Map.has_key?(params, key) do
      parse_datetime(Map.get(params, key), error_reason)
    else
      {:ok, fallback}
    end
  end

  defp parse_datetime(nil, _error_reason), do: {:ok, nil}
  defp parse_datetime("", _error_reason), do: {:ok, nil}
  defp parse_datetime(%DateTime{} = dt, _error_reason), do: {:ok, dt}

  defp parse_datetime(str, error_reason) when is_binary(str) do
    trimmed = String.trim(str)

    if trimmed == "" do
      {:ok, nil}
    else
      case DateTime.from_iso8601(trimmed) do
        {:ok, dt, _} -> {:ok, dt}
        _ -> {:error, error_reason}
      end
    end
  end

  defp parse_datetime(_, error_reason), do: {:error, error_reason}
end
