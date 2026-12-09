defmodule WaarnWeb.AdminController do
  use Phoenix.Controller, formats: [:json]
  use OpenApiSpex.ControllerSpecs

  alias OpenApiSpex.Schema
  alias Waarn.{Auth, Budget, Config, Credentials, Sink, SpendLogger}

  operation(:generate_sub_key,
    summary: "Generate a proxy-only API sub-key for a user",
    description:
      "Organization administrators may issue sub-keys only for users in their organization. The shorter of the organization's and team's configured lifetimes applies. The key secret is returned only at issuance.",
    request_body:
      {"Sub-key settings", "application/json",
       %Schema{
         type: :object,
         required: [:user_email, :max_budget_usd, :expires_at],
         properties: %{
           user_email: %Schema{type: :string, format: :email},
           max_budget_usd: %Schema{type: :number, minimum: 0},
           expires_at: %Schema{type: :string, format: :"date-time"},
           allowed_models: %Schema{type: :array, items: %Schema{type: :string}},
           rpm_limit: %Schema{type: :integer, minimum: 0},
           tpm_limit: %Schema{type: :integer, minimum: 0}
         }
       }, required: true},
    responses: [ok: {"Generated sub-key", "application/json", %Schema{type: :object}}]
  )

  def generate_sub_key(conn, params) do
    case Auth.generate_sub_key(params, conn.assigns.waarn_user_scope) do
      {:ok, key} ->
        conn
        |> put_resp_header("cache-control", "no-store")
        |> json(key |> Map.delete(:key_hash) |> serialize_record())

      {:error, reason} ->
        render_error(conn, reason)
    end
  end

  operation(:generate_key,
    summary: "Generate a virtual API key",
    responses: [ok: {"Generated key", "application/json", %OpenApiSpex.Schema{type: :object}}]
  )

  def generate_key(conn, params) do
    case Auth.generate_key(params) do
      {:ok, key} ->
        conn
        |> put_resp_header("cache-control", "no-store")
        |> json(key |> Map.delete(:key_hash) |> serialize_record())

      {:error, reason} ->
        render_error(conn, reason)
    end
  end

  operation(:key_info,
    summary: "Inspect a virtual API key",
    responses: [ok: {"Key info", "application/json", %OpenApiSpex.Schema{type: :object}}]
  )

  def key_info(conn, %{"key" => key_ref}) when is_binary(key_ref) and key_ref != "" do
    case Auth.get_key_info(key_ref) do
      {:ok, record} ->
        spend = Budget.current_spend({:key, record.id})

        json(
          conn,
          record |> Map.delete(:key_hash) |> Map.put(:spend_usd, spend) |> serialize_record()
        )

      {:error, reason} ->
        render_error(conn, reason)
    end
  end

  def key_info(conn, _params) do
    bad_request(conn, "missing key parameter")
  end

  operation(:update_key,
    summary: "Update a virtual API key",
    responses: [ok: {"Updated key", "application/json", %OpenApiSpex.Schema{type: :object}}]
  )

  def update_key(conn, %{"key" => key_ref} = params) when is_binary(key_ref) and key_ref != "" do
    case Auth.update_key(key_ref, params) do
      {:ok, updated} ->
        json(conn, updated |> Map.delete(:key_hash) |> serialize_record())

      {:error, reason} ->
        render_error(conn, reason)
    end
  end

  def update_key(conn, _params) do
    bad_request(conn, "missing key parameter")
  end

  operation(:delete_key,
    summary: "Delete a virtual API key",
    responses: [ok: {"Deleted", "application/json", %OpenApiSpex.Schema{type: :object}}]
  )

  def delete_key(conn, %{"key" => key_ref}) when is_binary(key_ref) and key_ref != "" do
    case Auth.delete_key(key_ref) do
      :ok -> json(conn, %{deleted: true})
      {:error, reason} -> render_error(conn, reason)
    end
  end

  def delete_key(conn, _params) do
    bad_request(conn, "missing key parameter")
  end

  operation(:create_organization,
    summary: "Create an organization",
    description: "Set max_sub_key_ttl_seconds to a positive integer to cap sub-key lifetimes.",
    responses: [ok: {"Organization", "application/json", %OpenApiSpex.Schema{type: :object}}]
  )

  def create_organization(conn, params) do
    case Auth.create_organization(params) do
      {:ok, org} -> json(conn, serialize_record(org))
      {:error, reason} -> render_error(conn, reason)
    end
  end

  operation(:list_organizations,
    summary: "List organizations",
    responses: [ok: {"Organizations", "application/json", %OpenApiSpex.Schema{type: :object}}]
  )

  def list_organizations(conn, _params) do
    orgs = Enum.map(Auth.list_organizations(), &serialize_record/1)
    json(conn, %{data: orgs})
  end

  operation(:update_organization,
    summary: "Update an organization",
    description:
      "Set max_sub_key_ttl_seconds to a positive integer to cap sub-key lifetimes, or null to unset it.",
    responses: [ok: {"Organization", "application/json", %OpenApiSpex.Schema{type: :object}}]
  )

  def update_organization(conn, %{"id" => id} = params) when is_binary(id) and id != "" do
    case Auth.update_organization(id, params) do
      {:ok, org} -> json(conn, serialize_record(org))
      {:error, reason} -> render_error(conn, reason)
    end
  end

  def update_organization(conn, _params) do
    bad_request(conn, "missing id parameter")
  end

  operation(:delete_organization,
    summary: "Delete an organization",
    responses: [ok: {"Deleted", "application/json", %OpenApiSpex.Schema{type: :object}}]
  )

  def delete_organization(conn, %{"id" => id}) when is_binary(id) and id != "" do
    case Auth.delete_organization(id) do
      :ok -> json(conn, %{deleted: true})
      {:error, reason} -> render_error(conn, reason)
    end
  end

  def delete_organization(conn, _params) do
    bad_request(conn, "missing id parameter")
  end

  operation(:create_team,
    summary: "Create a team",
    description: "Set max_sub_key_ttl_seconds to a positive integer to cap sub-key lifetimes.",
    responses: [ok: {"Team", "application/json", %OpenApiSpex.Schema{type: :object}}]
  )

  def create_team(conn, params) do
    case Auth.create_team(params) do
      {:ok, team} -> json(conn, serialize_record(team))
      {:error, reason} -> render_error(conn, reason)
    end
  end

  operation(:list_teams,
    summary: "List teams",
    responses: [ok: {"Teams", "application/json", %OpenApiSpex.Schema{type: :object}}]
  )

  def list_teams(conn, _params) do
    teams = Enum.map(Auth.list_teams(), &serialize_record/1)
    json(conn, %{data: teams})
  end

  operation(:update_team,
    summary: "Update a team",
    description:
      "Set max_sub_key_ttl_seconds to a positive integer to cap sub-key lifetimes, or null to inherit the organization limit.",
    responses: [ok: {"Team", "application/json", %OpenApiSpex.Schema{type: :object}}]
  )

  def update_team(conn, %{"id" => id} = params) when is_binary(id) and id != "" do
    case Auth.update_team(id, params) do
      {:ok, team} -> json(conn, serialize_record(team))
      {:error, reason} -> render_error(conn, reason)
    end
  end

  def update_team(conn, _params) do
    bad_request(conn, "missing id parameter")
  end

  operation(:delete_team,
    summary: "Delete a team",
    responses: [ok: {"Deleted", "application/json", %OpenApiSpex.Schema{type: :object}}]
  )

  def delete_team(conn, %{"id" => id}) when is_binary(id) and id != "" do
    case Auth.delete_team(id) do
      :ok -> json(conn, %{deleted: true})
      {:error, reason} -> render_error(conn, reason)
    end
  end

  def delete_team(conn, _params) do
    bad_request(conn, "missing id parameter")
  end

  operation(:create_user,
    summary: "Create a user",
    responses: [ok: {"User", "application/json", %OpenApiSpex.Schema{type: :object}}]
  )

  def create_user(conn, params) do
    with :ok <- authorize_user_changes(conn.assigns.waarn_user_scope, params, :create),
         {:ok, user} <- Auth.create_user(params) do
      json(conn, serialize_record(user))
    else
      {:error, reason} -> render_error(conn, reason)
    end
  end

  operation(:list_users,
    summary: "List users",
    responses: [ok: {"Users", "application/json", %OpenApiSpex.Schema{type: :object}}]
  )

  def list_users(conn, _params) do
    users =
      Auth.list_users()
      |> Enum.filter(&visible_user?(conn.assigns.waarn_user_scope, &1))
      |> Enum.map(&serialize_record/1)

    json(conn, %{data: users})
  end

  operation(:update_user,
    summary: "Update a user",
    responses: [ok: {"User", "application/json", %OpenApiSpex.Schema{type: :object}}]
  )

  def update_user(conn, %{"id" => id} = params) when is_binary(id) and id != "" do
    with :ok <- authorize_user_target(conn.assigns.waarn_user_scope, id),
         :ok <- authorize_user_changes(conn.assigns.waarn_user_scope, params, :update),
         {:ok, user} <- Auth.update_user(id, params) do
      json(conn, serialize_record(user))
    else
      {:error, reason} -> render_error(conn, reason)
    end
  end

  def update_user(conn, _params) do
    bad_request(conn, "missing id parameter")
  end

  operation(:delete_user,
    summary: "Delete a user",
    responses: [ok: {"Deleted", "application/json", %OpenApiSpex.Schema{type: :object}}]
  )

  def delete_user(conn, %{"id" => id}) when is_binary(id) and id != "" do
    with :ok <- authorize_user_target(conn.assigns.waarn_user_scope, id),
         :ok <- Auth.delete_user(id) do
      json(conn, %{deleted: true})
    else
      {:error, reason} -> render_error(conn, reason)
    end
  end

  def delete_user(conn, _params) do
    bad_request(conn, "missing id parameter")
  end

  operation(:spend_logs,
    summary: "List recent spend logs",
    responses: [ok: {"Spend logs", "application/json", %OpenApiSpex.Schema{type: :object}}]
  )

  def spend_logs(conn, params) do
    limit =
      case Integer.parse(to_string(params["limit"] || "50")) do
        {n, _} when n > 0 -> min(n, 500)
        _ -> 50
      end

    logs =
      conn.assigns.waarn_user_scope |> recent_spend_logs(limit) |> Enum.map(&serialize_record/1)

    json(conn, %{data: logs})
  end

  operation(:spend_summary,
    summary: "Get spend summary",
    responses: [ok: {"Spend summary", "application/json", %OpenApiSpex.Schema{type: :object}}]
  )

  def spend_summary(conn, _params) do
    summary =
      case conn.assigns.waarn_user_scope do
        :all -> SpendLogger.summary()
        {:organization, id} -> SpendLogger.query(scope: {:organization, id}).summary
      end

    json(conn, summary)
  end

  defp recent_spend_logs(:all, limit), do: SpendLogger.list_recent(limit)

  defp recent_spend_logs({:organization, id}, limit) do
    opts = [scope: {:organization, id}, per_page: min(limit, 100)]
    result = SpendLogger.query(opts)
    pages = min(result.total_pages, div(limit + 99, 100))

    if pages > 1 do
      additional =
        Enum.flat_map(2..pages, &SpendLogger.query(Keyword.put(opts, :page, &1)).entries)

      Enum.take(result.entries ++ additional, limit)
    else
      result.entries
    end
  end

  operation(:set_credential,
    summary: "Create or update encrypted provider credentials",
    responses: [
      ok: {"Credential summary", "application/json", %OpenApiSpex.Schema{type: :object}}
    ]
  )

  def set_credential(conn, %{"name" => name, "provider" => provider} = params)
      when is_binary(name) and name != "" do
    secrets = Map.get(params, "secrets") || Map.drop(params, ["name", "provider"])

    case Credentials.put_credential(name, provider, secrets) do
      {:ok, summary} -> json(conn, serialize_record(summary))
      {:error, reason} -> render_error(conn, reason)
    end
  end

  def set_credential(conn, _params) do
    bad_request(conn, "name and provider are required")
  end

  operation(:list_credentials,
    summary: "List stored provider credentials",
    responses: [
      ok: {"Credentials list", "application/json", %OpenApiSpex.Schema{type: :object}}
    ]
  )

  def list_credentials(conn, _params) do
    creds = Enum.map(Credentials.list_credentials(), &serialize_record/1)
    json(conn, %{data: creds})
  end

  operation(:delete_credential,
    summary: "Delete stored provider credentials",
    responses: [ok: {"Deleted", "application/json", %OpenApiSpex.Schema{type: :object}}]
  )

  def delete_credential(conn, %{"name" => name}) when is_binary(name) and name != "" do
    case Credentials.delete_credential(name) do
      :ok -> json(conn, %{deleted: true})
      {:error, reason} -> render_error(conn, reason)
    end
  end

  def delete_credential(conn, _params) do
    bad_request(conn, "missing name parameter")
  end

  operation(:list_sinks,
    summary: "List configured prompt/response sinks and runtime worker status",
    responses: [
      ok: {"Sinks list", "application/json", %OpenApiSpex.Schema{type: :object}}
    ]
  )

  def list_sinks(conn, _params) do
    statuses = Sink.statuses()

    data =
      Config.sinks()
      |> Enum.map(fn sink ->
        sink
        |> Config.public_sink_view()
        |> Map.put(:runtime, Map.get(statuses, sink.name, %{}))
      end)

    json(conn, %{data: data})
  end

  operation(:sink_info,
    summary: "Inspect a configured prompt/response sink",
    parameters: [
      name: [in: :query, description: "Sink name", type: :string, required: true]
    ],
    responses: [
      ok: {"Sink details", "application/json", %OpenApiSpex.Schema{type: :object}}
    ]
  )

  def sink_info(conn, %{"name" => name}) when is_binary(name) and name != "" do
    case Config.get_sink(name) do
      {:ok, sink} ->
        view =
          sink
          |> Config.public_sink_view()
          |> Map.put(:runtime, Sink.status(sink.name))

        json(conn, view)

      {:error, reason} ->
        render_error(conn, reason)
    end
  end

  def sink_info(conn, _params) do
    bad_request(conn, "missing name parameter")
  end

  operation(:set_sink,
    summary: "Create or update a prompt/response sink",
    description:
      "Creates or updates a prompt/response sink by name. Inline SASL passwords are rejected over the API; reference a stored credential via credential_name.",
    request_body:
      {"Sink configuration", "application/json",
       %Schema{
         type: :object,
         required: [:name, :type],
         properties: %{
           name: %Schema{type: :string},
           type: %Schema{type: :string, enum: ["kafka"]},
           enabled: %Schema{type: :boolean},
           format: %Schema{type: :string, enum: ["protobuf", "json"]},
           brokers: %Schema{type: :array, items: %Schema{type: :string}},
           topic: %Schema{type: :string},
           partition_key: %Schema{
             type: :string,
             enum: [
               "organization_id",
               "user_id",
               "api_key_id",
               "model_name",
               "request_id",
               "random"
             ]
           },
           compression: %Schema{type: :string, enum: ["none", "gzip", "snappy", "lz4"]},
           required_acks: %Schema{type: :integer, enum: [-1, 0, 1]},
           credential_name: %Schema{type: :string, nullable: true},
           tls: %Schema{
             type: :object,
             properties: %{
               enabled: %Schema{type: :boolean},
               ca_cert_file: %Schema{type: :string, nullable: true}
             }
           },
           batch_size: %Schema{type: :integer, minimum: 1},
           flush_interval_ms: %Schema{type: :integer, minimum: 50},
           max_buffer_events: %Schema{type: :integer, minimum: 1},
           max_buffer_bytes: %Schema{type: :integer, minimum: 1024},
           max_payload_bytes: %Schema{type: :integer, minimum: 1024},
           drop_policy: %Schema{type: :string, enum: ["oldest", "newest"]},
           strip_media: %Schema{type: :boolean},
           sample_rate: %Schema{type: :number, minimum: 0, maximum: 1},
           include_endpoints: %Schema{type: :array, items: %Schema{type: :string}},
           include_errors: %Schema{type: :boolean},
           include_cache_hits: %Schema{type: :boolean}
         }
       }, required: true},
    responses: [
      ok: {"Saved sink", "application/json", %OpenApiSpex.Schema{type: :object}}
    ]
  )

  def set_sink(conn, params) when is_map(params) do
    case Config.upsert_sink(params) do
      {:ok, sink} ->
        view =
          sink
          |> Config.public_sink_view()
          |> Map.put(:runtime, Sink.status(sink.name))

        json(conn, view)

      {:error, reason} ->
        render_error(conn, reason)
    end
  end

  operation(:delete_sink,
    summary: "Delete a configured prompt/response sink",
    responses: [ok: {"Deleted", "application/json", %OpenApiSpex.Schema{type: :object}}]
  )

  def delete_sink(conn, %{"name" => name}) when is_binary(name) and name != "" do
    case Config.delete_sink(name) do
      :ok -> json(conn, %{deleted: true})
      {:error, reason} -> render_error(conn, reason)
    end
  end

  def delete_sink(conn, _params) do
    bad_request(conn, "missing name parameter")
  end

  defp visible_user?(:all, _user), do: true

  defp visible_user?({:organization, org_id}, user) do
    Auth.user_organization_id(user) == org_id
  end

  defp authorize_user_target(:all, _id), do: :ok

  defp authorize_user_target(scope, id) do
    case Auth.get_user(id) do
      nil -> {:error, :not_found}
      %{role: "global_admin"} -> {:error, :forbidden}
      user -> if visible_user?(scope, user), do: :ok, else: {:error, :forbidden}
    end
  end

  defp authorize_user_changes(:all, _params, _action), do: :ok

  defp authorize_user_changes({:organization, org_id}, params, action) do
    team_id = params["team_id"]

    if params["role"] == "global_admin" or
         (Map.has_key?(params, "organization_id") and params["organization_id"] != org_id) or
         ((action == :create or Map.has_key?(params, "team_id")) and
            not team_in_organization?(team_id, org_id)) do
      {:error, :forbidden}
    else
      :ok
    end
  end

  defp team_in_organization?(team_id, org_id) when is_binary(team_id) do
    case Auth.get_team(String.trim(team_id)) do
      %{organization_id: ^org_id} -> true
      _ -> false
    end
  end

  defp team_in_organization?(_team_id, _org_id), do: false

  defp render_error(conn, :forbidden) do
    conn |> put_status(403) |> json(%{error: %{message: "forbidden", type: "forbidden"}})
  end

  defp render_error(conn, :not_found) do
    conn |> put_status(404) |> json(%{error: %{message: "resource not found", type: "not_found"}})
  end

  defp render_error(conn, :duplicate_email) do
    conn
    |> put_status(409)
    |> json(%{error: %{message: "email already exists", type: "conflict"}})
  end

  defp render_error(conn, :state_sync_unavailable) do
    conn
    |> put_status(503)
    |> json(%{error: %{message: "cluster state is unavailable", type: "service_unavailable"}})
  end

  defp render_error(conn, :invalid_sub_key_user),
    do: bad_request(conn, "user_email must be a non-empty string")

  defp render_error(conn, :sub_key_budget_required),
    do: bad_request(conn, "max_budget_usd is required for sub-keys")

  defp render_error(conn, :invalid_sub_key_expiration),
    do: bad_request(conn, "expires_at must be a future ISO-8601 timestamp")

  defp render_error(conn, :invalid_expires_at),
    do: bad_request(conn, "expires_at must be a valid ISO-8601 timestamp")

  defp render_error(conn, :invalid_datetime),
    do: bad_request(conn, "timestamp must be a valid ISO-8601 datetime")

  defp render_error(conn, :invalid_sub_key_assignment),
    do:
      bad_request(
        conn,
        "sub-key assignment must match the user's organization and team and cannot be changed"
      )

  defp render_error(conn, {:sub_key_lifetime_exceeded, seconds}),
    do: bad_request(conn, "sub-key lifetime exceeds the configured maximum of #{seconds} seconds")

  defp render_error(conn, :invalid_sub_key_ttl),
    do:
      bad_request(
        conn,
        "max_sub_key_ttl_seconds must be a positive whole number of seconds or null"
      )

  defp render_error(conn, :invalid_key_models),
    do: bad_request(conn, "allowed_models must contain only model names")

  defp render_error(conn, :invalid_email), do: bad_request(conn, "valid email is required")
  defp render_error(conn, :invalid_budget), do: bad_request(conn, "budget must be non-negative")

  defp render_error(conn, :global_admin_requires_no_org),
    do: bad_request(conn, "Global admins cannot belong to an organization")

  defp render_error(conn, :invalid_role),
    do: bad_request(conn, "role must be member, org_admin, or global_admin")

  defp render_error(conn, :invalid_limit),
    do: bad_request(conn, "rate limit must be non-negative")

  defp render_error(conn, :invalid_credentials_path),
    do: bad_request(conn, "credentials_file must reside within configured secrets directory")

  defp render_error(conn, :inline_secrets_not_allowed),
    do: bad_request(conn, "inline SASL secrets are not allowed over the API; use credential_name")

  defp render_error(conn, :invalid_sink_name),
    do:
      bad_request(
        conn,
        "sink name must be 1-64 alphanumeric, dot, underscore, or hyphen characters"
      )

  defp render_error(conn, :unsupported_sink_type),
    do: bad_request(conn, "unsupported sink type")

  defp render_error(conn, :unsupported_sink_format),
    do: bad_request(conn, "sink format must be protobuf or json")

  defp render_error(conn, :missing_brokers),
    do: bad_request(conn, "brokers list is required")

  defp render_error(conn, {:invalid_broker, entry}),
    do: bad_request(conn, "invalid broker endpoint #{entry}; expected host:port")

  defp render_error(conn, :missing_topic),
    do: bad_request(conn, "topic is required")

  defp render_error(conn, _reason) do
    conn
    |> put_status(500)
    |> json(%{error: %{message: "internal storage error", type: "server_error"}})
  end

  defp bad_request(conn, message) do
    conn
    |> put_status(400)
    |> json(%{error: %{message: message, type: "invalid_request_error"}})
  end

  defp serialize_record(map) when is_map(map) do
    Map.new(map, fn
      {k, %DateTime{} = dt} -> {k, DateTime.to_iso8601(dt)}
      {k, v} -> {k, v}
    end)
  end
end
