defmodule WarnWeb.AdminController do
  use Phoenix.Controller, formats: [:json]
  use OpenApiSpex.ControllerSpecs

  alias Warn.{Auth, Budget, SpendLogger}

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

  defp serialize_record(map) when is_map(map) do
    Map.new(map, fn
      {k, %DateTime{} = dt} -> {k, DateTime.to_iso8601(dt)}
      {k, v} -> {k, v}
    end)
  end
end
