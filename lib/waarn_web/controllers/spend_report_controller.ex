defmodule WaarnWeb.SpendReportController do
  use Phoenix.Controller, formats: [:json]
  use OpenApiSpex.ControllerSpecs

  alias Waarn.{Auth, SpendLogger}
  alias OpenApiSpex.Schema

  operation(:index,
    summary: "Report spend by user, model and UTC day",
    parameters: [
      from: [in: :query, schema: %Schema{type: :string, format: :date}, required: true],
      to: [in: :query, schema: %Schema{type: :string, format: :date}, required: true],
      user_email: [in: :query, type: :string, description: "Filter by user email"]
    ],
    responses: [ok: {"Daily spend report", "application/json", %Schema{type: :object}}]
  )

  def index(conn, params) do
    with {:ok, scope} <- report_scope(conn.assigns.waarn_principal),
         {:ok, from} <- parse_date(params["from"]),
         {:ok, to} <- parse_date(params["to"]),
         true <- Date.compare(from, to) != :gt,
         {:ok, email} <- parse_email(params["user_email"]),
         users = visible_users(scope, email),
         {:ok, rows} <- SpendLogger.daily_by_user(users, from, to) do
      json(conn, %{data: rows})
    else
      {:error, :forbidden} ->
        error(conn, 403, "forbidden", "report administrator required")

      {:error, :invalid_email} ->
        error(conn, 400, "invalid_request_error", "user_email must be non-empty")

      {:error, :invalid_date} ->
        invalid_dates(conn)

      false ->
        invalid_dates(conn)

      {:error, _} ->
        error(conn, 503, "service_unavailable", "spend report is unavailable")
    end
  end

  defp report_scope(%{type: :master}), do: {:ok, :all}

  defp report_scope(%{user_id: user_id}) do
    case Auth.get_user(user_id) do
      %{role: "global_admin"} ->
        {:ok, :all}

      %{role: "org_admin"} = user ->
        case organization_id(user) do
          nil -> {:error, :forbidden}
          id -> {:ok, {:organization, id}}
        end

      _ ->
        {:error, :forbidden}
    end
  end

  defp report_scope(_), do: {:error, :forbidden}

  defp visible_users(scope, email) do
    for user <- Auth.list_users(),
        scope == :all or scope == {:organization, organization_id(user)},
        is_nil(email) or String.downcase(user.email) == email,
        into: %{},
        do: {user.id, user.email}
  end

  defp organization_id(user) do
    case Auth.get_team(user.team_id) do
      %{organization_id: id} -> if Auth.get_organization(id), do: id
      _ -> nil
    end
  end

  defp parse_date(value) when is_binary(value) do
    case Date.from_iso8601(value) do
      {:ok, date} -> {:ok, date}
      _ -> {:error, :invalid_date}
    end
  end

  defp parse_date(_), do: {:error, :invalid_date}

  defp parse_email(nil), do: {:ok, nil}

  defp parse_email(value) when is_binary(value) do
    case String.trim(value) do
      "" -> {:error, :invalid_email}
      email -> {:ok, String.downcase(email)}
    end
  end

  defp parse_email(_), do: {:error, :invalid_email}

  defp invalid_dates(conn) do
    error(conn, 400, "invalid_request_error", "from and to must be ordered ISO dates (inclusive)")
  end

  defp error(conn, status, type, message) do
    conn |> put_status(status) |> json(%{error: %{type: type, message: message}})
  end
end
