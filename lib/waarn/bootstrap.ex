defmodule Waarn.Bootstrap do
  require Logger

  alias Waarn.{Audit, Auth, Repo}
  alias Waarn.Queries.Auth, as: AuthQueries
  alias Waarn.Queries.Bootstrap, as: BootstrapQueries

  @app :waarn
  @bootstrap_lock_id 6_279_482_104_531_912_197
  @top_level_fields ~w(organization team user virtual_key)
  @organization_fields ~w(id name max_budget_usd max_sub_key_ttl_seconds budget_reset_at)
  @team_fields ~w(id name max_budget_usd rpm_limit tpm_limit max_sub_key_ttl_seconds)
  @user_fields ~w(id email role max_budget_usd)
  @virtual_key_fields ~w(key allowed_models max_budget_usd rpm_limit tpm_limit expires_at)
  @user_roles ~w(member org_admin global_admin)
  @sub_key_prefix "sk-waarn-sub-"
  @key_prefix "sk-waarn-"
  @min_key_bytes 16

  def run(opts \\ []) do
    path = Keyword.get(opts, :path) || System.get_env("WAARN_BOOTSTRAP_PATH")

    case apply_file(path, opts) do
      {:ok, summary} ->
        {:ok, summary}

      {:error, reason} ->
        message = "bootstrap failed: #{format_error(reason)}"
        Logger.error(message)
        raise message
    end
  end

  def apply_file(path, opts \\ [])

  def apply_file(path, opts) when is_binary(path) do
    case String.trim(path) do
      "" ->
        {:error, :missing_bootstrap_path}

      trimmed ->
        with {:ok, content} <- read_file(trimmed),
             {:ok, raw_config} <- decode_config(trimmed, content) do
          apply_config(raw_config, opts)
        end
    end
  end

  def apply_file(_, _opts), do: {:error, :missing_bootstrap_path}

  def apply_config(raw_config, opts \\ []) do
    repo = Keyword.get(opts, :repo, Repo)

    with {:ok, plan} <- validate_config(raw_config),
         :ok <- load_app(),
         :ok <- ensure_repo_configured(repo),
         {:ok, summary} <- run_with_repo(repo, plan) do
      log_summary(summary)
      {:ok, summary}
    end
  end

  defp read_file(path) do
    case File.read(path) do
      {:ok, content} -> {:ok, content}
      {:error, reason} -> {:error, {:read_failed, reason}}
    end
  end

  defp decode_config(path, content) do
    case path |> Path.extname() |> String.downcase() do
      ext when ext in [".yaml", ".yml"] -> decode_yaml(content)
      _ -> decode_json(content)
    end
  end

  defp decode_json(content) do
    case Jason.decode(content) do
      {:ok, map} when is_map(map) -> {:ok, map}
      {:ok, _} -> {:error, :invalid_config_root}
      {:error, _} -> {:error, :invalid_json}
    end
  end

  defp decode_yaml(content) do
    with {:ok, _} <- Application.ensure_all_started(:yaml_elixir),
         {:ok, map} when is_map(map) <- YamlElixir.read_from_string(content) do
      {:ok, map}
    else
      {:ok, _} -> {:error, :invalid_config_root}
      {:error, _} -> {:error, :invalid_yaml}
    end
  rescue
    _ -> {:error, :invalid_yaml}
  end

  defp validate_config(raw) when not is_map(raw), do: {:error, :invalid_config_root}

  defp validate_config(raw) do
    with :ok <- validate_allowed_keys(raw, @top_level_fields, :root),
         :ok <- ensure_non_empty_config(raw),
         {:ok, org} <- validate_organization(Map.get(raw, "organization")),
         {:ok, team} <- validate_team(Map.get(raw, "team")),
         {:ok, user} <- validate_user(Map.get(raw, "user")),
         {:ok, virtual_key} <- validate_virtual_key(Map.get(raw, "virtual_key")),
         :ok <- validate_role_placement(user, team, org) do
      {:ok, %{organization: org, team: team, user: user, virtual_key: virtual_key}}
    end
  end

  defp ensure_non_empty_config(raw) do
    if Enum.any?(@top_level_fields, &(not is_nil(Map.get(raw, &1)))) do
      :ok
    else
      {:error, :empty_bootstrap_config}
    end
  end

  defp validate_organization(nil), do: {:ok, nil}

  defp validate_organization(params) when is_map(params) do
    with :ok <- validate_allowed_keys(params, @organization_fields, :organization),
         {:ok, id} <- parse_optional_uuid(Map.get(params, "id")),
         {:ok, name} <-
           require_non_empty_string(Map.get(params, "name"), :invalid_organization_name),
         {:ok, max_budget_usd} <- parse_non_neg_float(Map.get(params, "max_budget_usd")),
         {:ok, max_sub_key_ttl_seconds} <-
           parse_sub_key_ttl(Map.get(params, "max_sub_key_ttl_seconds")),
         {:ok, budget_reset_at} <-
           parse_optional_datetime(Map.get(params, "budget_reset_at"), :invalid_budget_reset_at) do
      {:ok,
       %{
         id: id,
         name: name,
         max_budget_usd: max_budget_usd,
         max_sub_key_ttl_seconds: max_sub_key_ttl_seconds,
         budget_reset_at: budget_reset_at
       }}
    end
  end

  defp validate_organization(_), do: {:error, :invalid_organization}

  defp validate_team(nil), do: {:ok, nil}

  defp validate_team(params) when is_map(params) do
    with :ok <- validate_allowed_keys(params, @team_fields, :team),
         {:ok, id} <- parse_optional_uuid(Map.get(params, "id")),
         {:ok, name} <- require_non_empty_string(Map.get(params, "name"), :invalid_team_name),
         {:ok, max_budget_usd} <- parse_non_neg_float(Map.get(params, "max_budget_usd")),
         {:ok, rpm_limit} <- parse_non_neg_int(Map.get(params, "rpm_limit")),
         {:ok, tpm_limit} <- parse_non_neg_int(Map.get(params, "tpm_limit")),
         {:ok, max_sub_key_ttl_seconds} <-
           parse_sub_key_ttl(Map.get(params, "max_sub_key_ttl_seconds")) do
      {:ok,
       %{
         id: id,
         name: name,
         max_budget_usd: max_budget_usd,
         rpm_limit: rpm_limit,
         tpm_limit: tpm_limit,
         max_sub_key_ttl_seconds: max_sub_key_ttl_seconds
       }}
    end
  end

  defp validate_team(_), do: {:error, :invalid_team}

  defp validate_user(nil), do: {:ok, nil}

  defp validate_user(params) when is_map(params) do
    with :ok <- validate_allowed_keys(params, @user_fields, :user),
         {:ok, id} <- parse_optional_uuid(Map.get(params, "id")),
         {:ok, email} <- require_non_empty_string(Map.get(params, "email"), :invalid_email),
         {:ok, role} <- parse_user_role(Map.get(params, "role", "member")),
         {:ok, max_budget_usd} <- parse_non_neg_float(Map.get(params, "max_budget_usd")) do
      {:ok,
       %{
         id: id,
         email: email,
         role: role,
         max_budget_usd: max_budget_usd
       }}
    end
  end

  defp validate_user(_), do: {:error, :invalid_user}

  defp validate_virtual_key(nil), do: {:ok, nil}

  defp validate_virtual_key(params) when is_map(params) do
    with :ok <- validate_allowed_keys(params, @virtual_key_fields, :virtual_key),
         {:ok, raw_key} <- validate_raw_key(Map.get(params, "key")),
         {:ok, allowed_models} <- parse_allowed_models(Map.get(params, "allowed_models", [])),
         {:ok, max_budget_usd} <- parse_non_neg_float(Map.get(params, "max_budget_usd")),
         {:ok, rpm_limit} <- parse_non_neg_int(Map.get(params, "rpm_limit")),
         {:ok, tpm_limit} <- parse_non_neg_int(Map.get(params, "tpm_limit")),
         {:ok, expires_at} <-
           parse_optional_datetime(Map.get(params, "expires_at"), :invalid_expires_at) do
      {:ok,
       %{
         raw_key: raw_key,
         key_prefix: compute_key_prefix(raw_key),
         key_hash: Auth.hash_key(raw_key),
         allowed_models: allowed_models,
         max_budget_usd: max_budget_usd,
         rpm_limit: rpm_limit,
         tpm_limit: tpm_limit,
         expires_at: expires_at
       }}
    end
  end

  defp validate_virtual_key(_), do: {:error, :invalid_virtual_key}

  defp validate_raw_key(nil), do: {:error, :missing_virtual_key}

  defp validate_raw_key(key) when is_binary(key) do
    cond do
      key == "" or String.trim(key) != key -> {:error, :invalid_virtual_key}
      String.starts_with?(key, @sub_key_prefix) -> {:error, :sub_key_prefix_not_allowed}
      byte_size(key) < @min_key_bytes -> {:error, :virtual_key_too_short}
      true -> {:ok, key}
    end
  end

  defp validate_raw_key(_), do: {:error, :invalid_virtual_key}

  defp compute_key_prefix(raw_key) do
    if String.starts_with?(raw_key, @key_prefix) do
      binary_part(raw_key, 0, byte_size(@key_prefix) + 3)
    else
      binary_part(raw_key, 0, min(8, div(byte_size(raw_key), 3)))
    end
  end

  defp validate_role_placement(%{role: "global_admin"}, team, org)
       when not is_nil(team) and not is_nil(org),
       do: {:error, :global_admin_requires_no_org}

  defp validate_role_placement(_user, _team, _org), do: :ok

  defp load_app do
    case Application.load(@app) do
      :ok -> :ok
      {:error, {:already_loaded, @app}} -> :ok
      {:error, reason} -> {:error, {:app_load_failed, reason}}
    end
  end

  defp ensure_repo_configured(repo) do
    config = repo.config()

    if Process.whereis(repo) != nil or
         Enum.any?([:url, :database, :hostname], &(not is_nil(Keyword.get(config, &1)))) do
      :ok
    else
      {:error, :database_not_configured}
    end
  end

  defp run_with_repo(repo, plan) do
    case Ecto.Migrator.with_repo(repo, fn active_repo -> execute_plan(active_repo, plan) end) do
      {:ok, {:ok, summary}, _apps} -> {:ok, summary}
      {:ok, {:error, reason}, _apps} -> {:error, reason}
      {:error, reason} -> {:error, {:repo_unavailable, reason}}
    end
  rescue
    err -> {:error, {:database_error, err.__struct__}}
  end

  defp execute_plan(repo, plan) do
    case repo.transaction(fn ->
           with {:ok, _} <- BootstrapQueries.acquire_bootstrap_lock(lock_id: @bootstrap_lock_id),
                {:ok, marker_rows} <- BootstrapQueries.read_bootstrap_marker([]) do
             case marker_rows do
               [marker | _] ->
                 %{
                   status: :already_bootstrapped,
                   organization_id: load_uuid(marker.organization_id),
                   team_id: load_uuid(marker.team_id),
                   user_id: load_uuid(marker.user_id),
                   key_id: load_uuid(marker.key_id)
                 }

               [] ->
                 apply_initial_bootstrap(repo, plan)
             end
           else
             {:error, _} -> repo.rollback(:persistence_failed)
           end
         end) do
      {:ok, summary} -> {:ok, summary}
      {:error, reason} -> {:error, reason}
    end
  end

  defp apply_initial_bootstrap(repo, plan) do
    now = DateTime.utc_now()

    with {:ok, identities} <- Auth.identities_snapshot(),
         {:ok, org_summary} <- ensure_organization(plan.organization, identities.org, now),
         org_id = org_summary && org_summary.id,
         {:ok, team_summary} <- ensure_team(plan.team, org_id, identities.team, now),
         team_id = team_summary && team_summary.id,
         team_org_id = team_summary && team_summary.organization_id,
         {:ok, user_summary} <-
           ensure_user(plan.user, team_id, team_org_id, identities.user, now),
         user_id = user_summary && user_summary.id,
         effective_org_id = org_id || team_org_id,
         {:ok, key_summary} <-
           ensure_virtual_key(plan.virtual_key, effective_org_id, team_id, user_id, now),
         key_id = key_summary && key_summary.id,
         :ok <- record_bootstrap_marker(effective_org_id, team_id, user_id, key_id, now) do
      %{
        status: :bootstrapped,
        organization: org_summary,
        team: team_summary,
        user: user_summary,
        virtual_key: key_summary
      }
    else
      {:error, reason} -> repo.rollback(reason)
    end
  end

  defp record_bootstrap_marker(org_id, team_id, user_id, key_id, now) do
    marker = %{
      organization_id: org_id,
      team_id: team_id,
      user_id: user_id,
      key_id: key_id,
      bootstrapped_at: now
    }

    case BootstrapQueries.insert_bootstrap_marker(dump_uuids(marker)) do
      {:ok, _} -> :ok
      {:error, _} -> {:error, :persistence_failed}
    end
  end

  defp ensure_organization(nil, _orgs_by_id, _now), do: {:ok, nil}

  defp ensure_organization(%{id: id} = spec, orgs_by_id, now) when is_binary(id) do
    case Map.get(orgs_by_id, id) do
      nil ->
        insert_organization(spec, id, now)

      existing ->
        {:ok, %{status: :existing, id: existing.id, name: existing.name}}
    end
  end

  defp ensure_organization(spec, orgs_by_id, now) do
    matches =
      orgs_by_id
      |> Map.values()
      |> Enum.filter(&(String.trim(&1.name) == spec.name))

    case matches do
      [] ->
        insert_organization(spec, Ecto.UUID.generate(), now)

      [existing] ->
        {:ok, %{status: :existing, id: existing.id, name: existing.name}}

      [_ | _] ->
        {:error, {:ambiguous_organization, spec.name}}
    end
  end

  defp insert_organization(spec, id, now) do
    org = %{
      id: id,
      name: spec.name,
      max_budget_usd: spec.max_budget_usd,
      max_sub_key_ttl_seconds: spec.max_sub_key_ttl_seconds,
      budget_reset_at: spec.budget_reset_at,
      inserted_at: now,
      updated_at: now
    }

    case AuthQueries.insert_organization(dump_uuids(org)) do
      {:ok, _} ->
        Audit.log("org.create", %{org_id: org.id, name: org.name})
        {:ok, %{status: :created, id: org.id, name: org.name}}

      {:error, _} ->
        {:error, :persistence_failed}
    end
  end

  defp ensure_team(nil, _org_id, _teams_by_id, _now), do: {:ok, nil}

  defp ensure_team(%{id: id} = spec, org_id, teams_by_id, now) when is_binary(id) do
    case Map.get(teams_by_id, id) do
      nil ->
        insert_team(spec, id, org_id, now)

      existing ->
        if not is_nil(org_id) and existing.organization_id != org_id do
          {:error, :team_organization_mismatch}
        else
          {:ok,
           %{
             status: :existing,
             id: existing.id,
             name: existing.name,
             organization_id: existing.organization_id
           }}
        end
    end
  end

  defp ensure_team(spec, org_id, teams_by_id, now) do
    matches =
      teams_by_id
      |> Map.values()
      |> Enum.filter(&(String.trim(&1.name) == spec.name and &1.organization_id == org_id))

    case matches do
      [] ->
        insert_team(spec, Ecto.UUID.generate(), org_id, now)

      [existing] ->
        {:ok,
         %{
           status: :existing,
           id: existing.id,
           name: existing.name,
           organization_id: existing.organization_id
         }}

      [_ | _] ->
        {:error, {:ambiguous_team, spec.name}}
    end
  end

  defp insert_team(spec, id, org_id, now) do
    team = %{
      id: id,
      organization_id: org_id,
      name: spec.name,
      max_budget_usd: spec.max_budget_usd,
      max_sub_key_ttl_seconds: spec.max_sub_key_ttl_seconds,
      rpm_limit: spec.rpm_limit,
      tpm_limit: spec.tpm_limit,
      inserted_at: now,
      updated_at: now
    }

    case AuthQueries.insert_team(dump_uuids(team)) do
      {:ok, _} ->
        Audit.log("team.create", %{team_id: team.id, name: team.name})

        {:ok,
         %{
           status: :created,
           id: team.id,
           name: team.name,
           organization_id: team.organization_id
         }}

      {:error, _} ->
        {:error, :persistence_failed}
    end
  end

  defp ensure_user(nil, _team_id, _team_org_id, _users_by_id, _now), do: {:ok, nil}

  defp ensure_user(%{id: id} = spec, team_id, team_org_id, users_by_id, now) when is_binary(id) do
    case Map.get(users_by_id, id) do
      nil ->
        with [] <- find_users_by_email(users_by_id, spec.email),
             :ok <- validate_runtime_role_placement(spec.role, team_org_id) do
          insert_user(spec, id, team_id, now)
        else
          [_ | _] -> {:error, :user_id_email_conflict}
          {:error, _} = error -> error
        end

      existing ->
        {:ok,
         %{
           status: :existing,
           id: existing.id,
           email: existing.email,
           role: existing.role,
           team_id: existing.team_id
         }}
    end
  end

  defp ensure_user(spec, team_id, team_org_id, users_by_id, now) do
    case find_users_by_email(users_by_id, spec.email) do
      [] ->
        with :ok <- validate_runtime_role_placement(spec.role, team_org_id) do
          insert_user(spec, Ecto.UUID.generate(), team_id, now)
        end

      [existing] ->
        {:ok,
         %{
           status: :existing,
           id: existing.id,
           email: existing.email,
           role: existing.role,
           team_id: existing.team_id
         }}

      [_ | _] ->
        {:error, {:ambiguous_user, spec.email}}
    end
  end

  defp validate_runtime_role_placement("global_admin", team_org_id) when not is_nil(team_org_id),
    do: {:error, :global_admin_requires_no_org}

  defp validate_runtime_role_placement(_role, _team_org_id), do: :ok

  defp find_users_by_email(users_by_id, email) do
    lower = String.downcase(email)

    users_by_id
    |> Map.values()
    |> Enum.filter(&(String.downcase(&1.email) == lower))
  end

  defp insert_user(spec, id, team_id, now) do
    user = %{
      id: id,
      team_id: team_id,
      email: spec.email,
      role: spec.role,
      max_budget_usd: spec.max_budget_usd,
      inserted_at: now,
      updated_at: now
    }

    case AuthQueries.insert_user(dump_uuids(user)) do
      {:ok, _} ->
        Audit.log("user.create", %{user_id: user.id, email: user.email})

        {:ok,
         %{
           status: :created,
           id: user.id,
           email: user.email,
           role: user.role,
           team_id: user.team_id
         }}

      {:error, _} ->
        {:error, :persistence_failed}
    end
  end

  defp ensure_virtual_key(nil, _org_id, _team_id, _user_id, _now), do: {:ok, nil}

  defp ensure_virtual_key(spec, org_id, team_id, user_id, now) do
    case AuthQueries.find_api_key_by_hash(key_hash: spec.key_hash) do
      {:ok, [existing | _]} ->
        {:ok,
         %{
           status: :existing,
           id: load_uuid(existing.id),
           key_prefix: existing.key_prefix
         }}

      {:ok, []} ->
        record = %{
          id: Ecto.UUID.generate(),
          key_prefix: spec.key_prefix,
          key_hash: spec.key_hash,
          organization_id: org_id,
          team_id: team_id,
          user_id: user_id,
          is_sub_key: false,
          allowed_models: spec.allowed_models,
          max_budget_usd: spec.max_budget_usd,
          rpm_limit: spec.rpm_limit,
          tpm_limit: spec.tpm_limit,
          expires_at: spec.expires_at,
          inserted_at: now,
          updated_at: now
        }

        case AuthQueries.insert_api_key(dump_uuids(record)) do
          {:ok, _} ->
            Audit.log("key.create", %{
              key_id: record.id,
              prefix: record.key_prefix,
              user_id: record.user_id,
              sub_key: false
            })

            {:ok,
             %{
               status: :created,
               id: record.id,
               key_prefix: record.key_prefix
             }}

          {:error, _} ->
            {:error, :persistence_failed}
        end

      {:error, _} ->
        {:error, :persistence_failed}
    end
  end

  defp log_summary(%{status: :already_bootstrapped}) do
    Audit.log("bootstrap.skip", %{status: :already_bootstrapped})
  end

  defp log_summary(summary) do
    metadata =
      summary
      |> Map.take([:organization, :team, :user, :virtual_key])
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)
      |> Map.new(fn {k, v} -> {k, v.status} end)

    Audit.log("bootstrap.complete", metadata)
  end

  defp validate_allowed_keys(map, allowed, scope) do
    unknown =
      map
      |> Map.keys()
      |> Enum.reject(&(&1 in allowed))
      |> Enum.sort()

    case unknown do
      [] -> :ok
      keys when scope == :root -> {:error, {:unknown_fields, keys}}
      keys -> {:error, {:unknown_fields, scope, keys}}
    end
  end

  defp require_non_empty_string(val, error) when is_binary(val) do
    case String.trim(val) do
      "" -> {:error, error}
      trimmed -> {:ok, trimmed}
    end
  end

  defp require_non_empty_string(_, error), do: {:error, error}

  defp parse_optional_uuid(nil), do: {:ok, nil}
  defp parse_optional_uuid(""), do: {:ok, nil}

  defp parse_optional_uuid(val) when is_binary(val) do
    case Ecto.UUID.cast(String.trim(val)) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, :invalid_uuid}
    end
  end

  defp parse_optional_uuid(_), do: {:error, :invalid_uuid}

  defp parse_user_role(nil), do: {:ok, "member"}
  defp parse_user_role(role) when role in @user_roles, do: {:ok, role}
  defp parse_user_role(_), do: {:error, :invalid_role}

  defp parse_allowed_models(nil), do: {:ok, []}

  defp parse_allowed_models(models) when is_list(models) do
    if Enum.all?(models, &(is_binary(&1) and String.trim(&1) != "")) do
      {:ok, Enum.map(models, &String.trim/1)}
    else
      {:error, :invalid_allowed_models}
    end
  end

  defp parse_allowed_models(_), do: {:error, :invalid_allowed_models}

  defp parse_sub_key_ttl(nil), do: {:ok, nil}
  defp parse_sub_key_ttl(""), do: {:ok, nil}

  defp parse_sub_key_ttl(val) do
    case parse_non_neg_int(val) do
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

  defp parse_optional_datetime(nil, _error), do: {:ok, nil}
  defp parse_optional_datetime("", _error), do: {:ok, nil}
  defp parse_optional_datetime(%DateTime{} = dt, _error), do: {:ok, dt}

  defp parse_optional_datetime(str, error) when is_binary(str) do
    case DateTime.from_iso8601(String.trim(str)) do
      {:ok, dt, _} -> {:ok, dt}
      _ -> {:error, error}
    end
  end

  defp parse_optional_datetime(_, error), do: {:error, error}

  defp dump_uuids(map) do
    Enum.reduce([:id, :organization_id, :team_id, :user_id, :key_id], map, fn field, acc ->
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

  defp load_uuid(<<_::128>> = bin), do: Ecto.UUID.load!(bin)
  defp load_uuid(val), do: val

  defp format_error(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp format_error({:read_failed, reason}), do: "read_failed (#{reason})"

  defp format_error({:unknown_fields, _}), do: "unknown_fields"
  defp format_error({:unknown_fields, _, _}), do: "unknown_fields"
  defp format_error({:ambiguous_organization, _}), do: "ambiguous_organization"
  defp format_error({:ambiguous_team, _}), do: "ambiguous_team"
  defp format_error({:ambiguous_user, _}), do: "ambiguous_user"
  defp format_error({:database_error, mod}), do: "database_error (#{inspect(mod)})"
  defp format_error({:repo_unavailable, _}), do: "repo_unavailable"
  defp format_error({:app_load_failed, _}), do: "app_load_failed"
  defp format_error(_), do: "unexpected_error"
end
