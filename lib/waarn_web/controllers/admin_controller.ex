defmodule WaarnWeb.AdminController do
  use Phoenix.Controller, formats: [:json]
  use OpenApiSpex.ControllerSpecs

  alias Waarn.{Auth, Budget, Credentials, SpendLogger}

  operation(:generate_key,
    summary: "Generate a virtual API key",
    responses: [ok: {"Generated key", "application/json", %OpenApiSpex.Schema{type: :object}}]
  )

  def generate_key(conn, params) do
    case Auth.generate_key(params) do
      {:ok, key} -> json(conn, serialize_record(key))
      {:error, reason} -> render_error(conn, reason)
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
    case Auth.create_user(params) do
      {:ok, user} -> json(conn, serialize_record(user))
      {:error, reason} -> render_error(conn, reason)
    end
  end

  operation(:list_users,
    summary: "List users",
    responses: [ok: {"Users", "application/json", %OpenApiSpex.Schema{type: :object}}]
  )

  def list_users(conn, _params) do
    users = Enum.map(Auth.list_users(), &serialize_record/1)
    json(conn, %{data: users})
  end

  operation(:update_user,
    summary: "Update a user",
    responses: [ok: {"User", "application/json", %OpenApiSpex.Schema{type: :object}}]
  )

  def update_user(conn, %{"id" => id} = params) when is_binary(id) and id != "" do
    case Auth.update_user(id, params) do
      {:ok, user} -> json(conn, serialize_record(user))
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
    case Auth.delete_user(id) do
      :ok -> json(conn, %{deleted: true})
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

    logs = Enum.map(SpendLogger.list_recent(limit), &serialize_record/1)
    json(conn, %{data: logs})
  end

  operation(:spend_summary,
    summary: "Get spend summary",
    responses: [ok: {"Spend summary", "application/json", %OpenApiSpex.Schema{type: :object}}]
  )

  def spend_summary(conn, _params) do
    json(conn, SpendLogger.summary())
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

  defp render_error(conn, :not_found) do
    conn |> put_status(404) |> json(%{error: %{message: "resource not found", type: "not_found"}})
  end

  defp render_error(conn, :duplicate_email) do
    conn
    |> put_status(409)
    |> json(%{error: %{message: "email already exists", type: "conflict"}})
  end

  defp render_error(conn, :invalid_email), do: bad_request(conn, "valid email is required")
  defp render_error(conn, :invalid_budget), do: bad_request(conn, "budget must be non-negative")

  defp render_error(conn, :invalid_role),
    do: bad_request(conn, "role must be member, org_admin, or global_admin")

  defp render_error(conn, :invalid_limit),
    do: bad_request(conn, "rate limit must be non-negative")

  defp render_error(conn, :invalid_credentials_path),
    do: bad_request(conn, "credentials_file must reside within configured secrets directory")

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
