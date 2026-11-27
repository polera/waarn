defmodule WarnWeb.AdminController do
  use Phoenix.Controller, formats: [:json]
  use OpenApiSpex.ControllerSpecs

  alias Warn.{Auth, Budget, Credentials, SpendLogger}

  operation(:generate_key,
    summary: "Generate a virtual API key",
    responses: [ok: {"Generated key", "application/json", %OpenApiSpex.Schema{type: :object}}]
  )

  def generate_key(conn, params) do
    {:ok, key} = Auth.generate_key(params)
    json(conn, serialize_record(key))
  end

  operation(:key_info,
    summary: "Inspect a virtual API key",
    responses: [ok: {"Key info", "application/json", %OpenApiSpex.Schema{type: :object}}]
  )

  def key_info(conn, %{"key" => key_ref}) do
    case Auth.get_key_info(key_ref) do
      {:ok, record} ->
        spend = Budget.current_spend({:key, record.id})

        json(
          conn,
          record |> Map.delete(:key_hash) |> Map.put(:spend_usd, spend) |> serialize_record()
        )

      {:error, :not_found} ->
        conn |> put_status(404) |> json(%{error: %{message: "key not found", type: "not_found"}})
    end
  end

  def key_info(conn, _params) do
    conn
    |> put_status(400)
    |> json(%{error: %{message: "missing key parameter", type: "invalid_request_error"}})
  end

  operation(:update_key,
    summary: "Update a virtual API key",
    responses: [ok: {"Updated key", "application/json", %OpenApiSpex.Schema{type: :object}}]
  )

  def update_key(conn, %{"key" => key_ref} = params) do
    case Auth.update_key(key_ref, params) do
      {:ok, updated} ->
        json(conn, updated |> Map.delete(:key_hash) |> serialize_record())

      {:error, :not_found} ->
        conn |> put_status(404) |> json(%{error: %{message: "key not found", type: "not_found"}})
    end
  end

  operation(:delete_key,
    summary: "Delete a virtual API key",
    responses: [ok: {"Deleted", "application/json", %OpenApiSpex.Schema{type: :object}}]
  )

  def delete_key(conn, %{"key" => key_ref}) do
    case Auth.delete_key(key_ref) do
      :ok ->
        json(conn, %{deleted: true})

      {:error, :not_found} ->
        conn |> put_status(404) |> json(%{error: %{message: "key not found", type: "not_found"}})
    end
  end

  operation(:create_organization,
    summary: "Create an organization",
    responses: [ok: {"Organization", "application/json", %OpenApiSpex.Schema{type: :object}}]
  )

  def create_organization(conn, params) do
    {:ok, org} = Auth.create_organization(params)
    json(conn, serialize_record(org))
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

  def update_organization(conn, %{"id" => id} = params) do
    case Auth.update_organization(id, params) do
      {:ok, org} ->
        json(conn, serialize_record(org))

      {:error, :not_found} ->
        conn
        |> put_status(404)
        |> json(%{error: %{message: "organization not found", type: "not_found"}})
    end
  end

  operation(:delete_organization,
    summary: "Delete an organization",
    responses: [ok: {"Deleted", "application/json", %OpenApiSpex.Schema{type: :object}}]
  )

  def delete_organization(conn, %{"id" => id}) do
    case Auth.delete_organization(id) do
      :ok ->
        json(conn, %{deleted: true})

      {:error, :not_found} ->
        conn
        |> put_status(404)
        |> json(%{error: %{message: "organization not found", type: "not_found"}})
    end
  end

  operation(:create_team,
    summary: "Create a team",
    responses: [ok: {"Team", "application/json", %OpenApiSpex.Schema{type: :object}}]
  )

  def create_team(conn, params) do
    {:ok, team} = Auth.create_team(params)
    json(conn, serialize_record(team))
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

  def update_team(conn, %{"id" => id} = params) do
    case Auth.update_team(id, params) do
      {:ok, team} ->
        json(conn, serialize_record(team))

      {:error, :not_found} ->
        conn
        |> put_status(404)
        |> json(%{error: %{message: "team not found", type: "not_found"}})
    end
  end

  operation(:delete_team,
    summary: "Delete a team",
    responses: [ok: {"Deleted", "application/json", %OpenApiSpex.Schema{type: :object}}]
  )

  def delete_team(conn, %{"id" => id}) do
    case Auth.delete_team(id) do
      :ok ->
        json(conn, %{deleted: true})

      {:error, :not_found} ->
        conn
        |> put_status(404)
        |> json(%{error: %{message: "team not found", type: "not_found"}})
    end
  end

  operation(:create_user,
    summary: "Create a user",
    responses: [ok: {"User", "application/json", %OpenApiSpex.Schema{type: :object}}]
  )

  def create_user(conn, params) do
    {:ok, user} = Auth.create_user(params)
    json(conn, serialize_record(user))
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

  def update_user(conn, %{"id" => id} = params) do
    case Auth.update_user(id, params) do
      {:ok, user} ->
        json(conn, serialize_record(user))

      {:error, :not_found} ->
        conn
        |> put_status(404)
        |> json(%{error: %{message: "user not found", type: "not_found"}})
    end
  end

  operation(:delete_user,
    summary: "Delete a user",
    responses: [ok: {"Deleted", "application/json", %OpenApiSpex.Schema{type: :object}}]
  )

  def delete_user(conn, %{"id" => id}) do
    case Auth.delete_user(id) do
      :ok ->
        json(conn, %{deleted: true})

      {:error, :not_found} ->
        conn
        |> put_status(404)
        |> json(%{error: %{message: "user not found", type: "not_found"}})
    end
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
    {:ok, summary} = Credentials.put_credential(name, provider, secrets)
    json(conn, serialize_record(summary))
  end

  def set_credential(conn, _params) do
    conn
    |> put_status(400)
    |> json(%{
      error: %{message: "name and provider are required", type: "invalid_request_error"}
    })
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

  def delete_credential(conn, %{"name" => name}) when is_binary(name) do
    :ok = Credentials.delete_credential(name)
    json(conn, %{deleted: true})
  end

  defp serialize_record(map) when is_map(map) do
    Map.new(map, fn
      {k, %DateTime{} = dt} -> {k, DateTime.to_iso8601(dt)}
      {k, v} -> {k, v}
    end)
  end
end
