defmodule WaarnWeb.AccessLive do
  use Phoenix.LiveView
  use Phoenix.VerifiedRoutes, endpoint: WaarnWeb.OpsEndpoint, router: WaarnWeb.OpsRouter

  alias Waarn.Auth
  alias WaarnWeb.SpendFilters

  @per_page_options [25, 50, 100]

  embed_templates "access_live/*"

  @impl true
  def mount(_params, _session, socket) do
    {:ok, assign(socket, active_tab: :access)}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    case access_scope(socket.assigns.access_org_id, socket.assigns.live_action, params) do
      {:ok, scope} ->
        {:noreply,
         socket
         |> assign(scope: scope, editing: nil, notice: nil, search: "", page: 1, per_page: 25)
         |> reload()}

      {:error, path, message} ->
        socket = if message, do: put_flash(socket, :error, message), else: socket
        {:noreply, push_navigate(socket, to: path)}
    end
  end

  @impl true
  def handle_event("search", %{"search" => search}, socket) when is_binary(search) do
    {:noreply, socket |> assign(search: search, page: 1) |> reload()}
  end

  def handle_event("page", %{"page" => page}, socket) when is_binary(page) do
    page =
      case Integer.parse(page) do
        {number, ""} when number > 0 -> number
        _ -> 1
      end

    {:noreply, socket |> assign(page: page) |> reload()}
  end

  def handle_event("per_page", %{"per_page" => per_page}, socket) when is_binary(per_page) do
    per_page =
      case Integer.parse(per_page) do
        {number, ""} when number in @per_page_options -> number
        _ -> 25
      end

    {:noreply, socket |> assign(per_page: per_page, page: 1) |> reload()}
  end

  def handle_event("create", params, socket) do
    scope = socket.assigns.scope

    with :ok <- authorize_change(socket),
         :ok <- validate_scope(scope),
         {:ok, record} <- create_record(scope, params) do
      record_saved(socket, record, "created")
    else
      {:error, reason} -> show_error(socket, reason)
    end
  end

  def handle_event("edit", %{"id" => id}, socket) do
    with :ok <- authorize_change(socket),
         {:ok, record} <- fetch_editable_record(socket, id) do
      {:noreply, assign(socket, editing: record, notice: nil)}
    else
      {:error, reason} -> show_error(socket, reason)
    end
  end

  def handle_event("cancel_edit", _params, socket) do
    {:noreply, assign(socket, editing: nil, notice: nil)}
  end

  def handle_event("update", params, socket) do
    scope = socket.assigns.scope

    with :ok <- authorize_change(socket),
         %{"record_id" => id} <- params,
         %{id: ^id} <- socket.assigns.editing,
         {:ok, _record} <- fetch_editable_record(socket, id),
         {:ok, record} <- update_record(scope, id, params) do
      record_saved(socket, record, "updated")
    else
      {:error, reason} -> show_error(socket, reason)
      _ -> show_error(socket, :not_found)
    end
  end

  def handle_event("delete", %{"id" => id}, socket) do
    scope = socket.assigns.scope

    with :ok <- authorize_change(socket),
         {:ok, record} <- fetch_editable_record(socket, id),
         :ok <- delete_record(scope, id) do
      editing = socket.assigns.editing
      editing = if match?(%{id: ^id}, editing), do: nil, else: editing
      notice = "#{record_label(scope, record)} deleted"
      {:noreply, socket |> assign(editing: editing, notice: notice) |> reload()}
    else
      {:error, reason} -> show_error(socket, reason)
    end
  end

  @impl true
  def render(%{live_action: :index} = assigns), do: organizations(assigns)
  def render(%{live_action: :organization} = assigns), do: teams(assigns)
  def render(assigns), do: users(assigns)

  defp access_scope(nil, action, params), do: load_scope(action, params)

  defp access_scope(org_id, action, %{"organization_id" => org_id} = params)
       when action in [:organization, :team],
       do: load_scope(action, params)

  defp access_scope(org_id, action, _params) do
    message = if action == :index, do: nil, else: "You can only access your own organization"
    {:error, ~p"/access/organizations/#{org_id}", message}
  end

  defp authorize_change(%{assigns: %{access_org_id: nil}}), do: :ok

  defp authorize_change(%{
         assigns: %{access_org_id: org_id, scope: {:users, %{id: org_id}, _team}}
       }),
       do: :ok

  defp authorize_change(_socket), do: {:error, :forbidden}

  defp load_scope(:top_level_users, _params), do: {:ok, :top_level_users}

  defp load_scope(:index, _params), do: {:ok, :organizations}

  defp load_scope(action, %{"organization_id" => org_id} = params) do
    case Auth.get_organization(org_id) do
      nil -> {:error, ~p"/access", "Organization not found"}
      org when action == :organization -> {:ok, {:teams, org}}
      org -> load_team(org, params["team_id"])
    end
  end

  defp load_team(org, team_id) do
    case Auth.get_team(team_id) do
      %{organization_id: org_id} = team when org_id == org.id ->
        {:ok, {:users, org, team}}

      _ ->
        {:error, ~p"/access/organizations/#{org.id}", "Team not found in this organization"}
    end
  end

  defp validate_scope(scope) when scope in [:organizations, :top_level_users], do: :ok

  defp validate_scope({:teams, org}) do
    if Auth.get_organization(org.id), do: :ok, else: {:error, :not_found}
  end

  defp validate_scope({:users, org, team}) do
    with :ok <- validate_scope({:teams, org}),
         %{organization_id: org_id} when org_id == org.id <- Auth.get_team(team.id) do
      :ok
    else
      _ -> {:error, :not_found}
    end
  end

  defp fetch_editable_record(socket, id) do
    scope = socket.assigns.scope

    with :ok <- validate_scope(scope),
         %{} = record <- scoped_record(scope, id) do
      if editable?(socket.assigns.admin_authenticated, record),
        do: {:ok, record},
        else: {:error, :forbidden}
    else
      _ -> {:error, :not_found}
    end
  end

  defp editable?(false, %{role: "global_admin"}), do: false
  defp editable?(_admin_authenticated, _record), do: true

  defp scoped_record(:organizations, id), do: Auth.get_organization(id)

  defp scoped_record({:teams, org}, id) do
    case Auth.get_team(id) do
      %{organization_id: org_id} = team when org_id == org.id -> team
      _ -> nil
    end
  end

  defp scoped_record(:top_level_users, id) do
    case Auth.get_user(id) do
      %{} = user -> if is_nil(Auth.user_organization_id(user)), do: user
      _ -> nil
    end
  end

  defp scoped_record({:users, _org, team}, id) do
    case Auth.get_user(id) do
      %{team_id: team_id} = user when team_id == team.id -> user
      _ -> nil
    end
  end

  defp create_record(:organizations, params), do: Auth.create_organization(params)

  defp create_record({:teams, org}, params),
    do: Auth.create_team(Map.put(params, "organization_id", org.id))

  defp create_record(:top_level_users, params),
    do: Auth.create_user(Map.delete(params, "team_id"))

  defp create_record({:users, _org, team}, params),
    do: Auth.create_user(Map.put(params, "team_id", team.id))

  defp update_record(:organizations, id, params), do: Auth.update_organization(id, params)

  defp update_record({:teams, _org}, id, params),
    do: Auth.update_team(id, Map.delete(params, "organization_id"))

  defp update_record(:top_level_users, id, params),
    do: Auth.update_user(id, Map.delete(params, "team_id"))

  defp update_record({:users, _org, _team}, id, params),
    do: Auth.update_user(id, Map.delete(params, "team_id"))

  defp delete_record(:organizations, id), do: Auth.delete_organization(id)
  defp delete_record({:teams, _org}, id), do: Auth.delete_team(id)
  defp delete_record(:top_level_users, id), do: Auth.delete_user(id)
  defp delete_record({:users, _org, _team}, id), do: Auth.delete_user(id)

  defp record_saved(socket, record, action) do
    notice = "#{record_label(socket.assigns.scope, record)} #{action}"
    {:noreply, socket |> assign(editing: nil, notice: notice) |> reload()}
  end

  defp record_label(:organizations, org), do: "Organization #{org.name}"
  defp record_label({:teams, _org}, team), do: "Team #{team.name}"
  defp record_label(_scope, user), do: "User #{user.email}"

  defp reload(%{assigns: %{scope: :top_level_users}} = socket) do
    users = Enum.filter(Auth.list_users(), &is_nil(Auth.user_organization_id(&1)))
    paginate(socket, :users, users, [:email, :role, :id])
  end

  defp reload(%{assigns: %{scope: :organizations}} = socket),
    do: assign(socket, orgs: Auth.list_organizations())

  defp reload(%{assigns: %{scope: {:teams, org}}} = socket) do
    teams = Enum.filter(Auth.list_teams(), &(&1.organization_id == org.id))
    socket |> assign(org: org) |> paginate(:teams, teams, [:name, :id])
  end

  defp reload(%{assigns: %{scope: {:users, org, team}}} = socket) do
    users = Enum.filter(Auth.list_users(), &(&1.team_id == team.id))
    socket |> assign(org: org, team: team) |> paginate(:users, users, [:email, :role, :id])
  end

  defp paginate(socket, key, records, fields) do
    search = socket.assigns.search |> String.trim() |> String.downcase()

    filtered =
      records
      |> Enum.filter(fn record ->
        Enum.any?(fields, fn field ->
          record
          |> Map.get(field, "")
          |> to_string()
          |> String.downcase()
          |> String.contains?(search)
        end)
      end)
      |> Enum.sort_by(fn record ->
        {record |> Map.get(hd(fields), "") |> to_string() |> String.downcase(), record.id}
      end)

    count = length(filtered)
    per_page = socket.assigns.per_page
    total_pages = max(div(count + per_page - 1, per_page), 1)
    page = min(socket.assigns.page, total_pages)

    socket
    |> assign(key, Enum.slice(filtered, (page - 1) * per_page, per_page))
    |> assign(
      record_count: length(records),
      total_count: count,
      total_pages: total_pages,
      page: page
    )
  end

  defp show_error(socket, :not_found),
    do: {:noreply, assign(socket, notice: "Record not found on this page")}

  defp show_error(socket, :forbidden),
    do:
      {:noreply,
       assign(socket, notice: "Organization admins can only manage users in their organization")}

  defp show_error(socket, reason), do: {:noreply, assign(socket, notice: format_error(reason))}

  attr :search, :string, required: true
  attr :label, :string, required: true

  defp search_form(assigns) do
    ~H"""
    <form id="access-search-form" phx-change="search" phx-submit="search" class="filter-bar">
      <div class="filter-field">
        <label for="access-search">Search {@label}</label>
        <input id="access-search" name="search" type="search" value={@search} phx-debounce="250" />
      </div>
    </form>
    """
  end

  attr :notice, :string, default: nil
  attr :flash, :map, required: true

  defp status(assigns) do
    ~H"""
    <div :if={message = @notice || Phoenix.Flash.get(@flash, :error)} class="notice" role="status">
      {message}
    </div>
    """
  end

  attr :id, :string, required: true
  attr :editable, :boolean, default: true
  slot :inner_block

  defp row_actions(assigns) do
    ~H"""
    <div class="actions">
      {render_slot(@inner_block)}
      <button :if={@editable} phx-click="edit" phx-value-id={@id} class="btn btn-sm">Edit</button>
      <button :if={@editable} phx-click="delete" phx-value-id={@id} class="btn btn-sm btn-danger">Delete</button>
    </div>
    """
  end

  attr :editing, :map, default: nil
  attr :label, :string, required: true

  defp form_actions(assigns) do
    ~H"""
    <div class="form-actions">
      <button type="submit" class="btn btn-primary">
        {if @editing, do: "Save #{@label}", else: "Create #{@label}"}
      </button>
      <button :if={@editing} type="button" phx-click="cancel_edit" class="btn">Cancel</button>
    </div>
    """
  end

  defp user_roles(:top_level_users), do: ~w(member global_admin)
  defp user_roles(_scope), do: ~w(member org_admin)

  defp role_label("member"), do: "Member"
  defp role_label("global_admin"), do: "Global Admin"
  defp role_label("org_admin"), do: "Organization Admin"
  defp role_label(_role), do: "Unknown"

  defp format_budget(nil), do: "∞"
  defp format_budget(val), do: "$" <> :erlang.float_to_binary(val * 1.0, decimals: 2)

  defp format_error(:duplicate_email), do: "User with this email already exists"
  defp format_error(:invalid_email), do: "Valid email is required"

  defp format_error(:global_admin_requires_no_org),
    do: "Global admins cannot belong to an organization"

  defp format_error(:invalid_role), do: "Select a valid role"
  defp format_error(:invalid_budget), do: "Budget must be non-negative"
  defp format_error(:invalid_limit), do: "Rate limit must be non-negative"

  defp format_error(:invalid_sub_key_ttl),
    do: "Maximum sub-key lifetime must be a positive whole number of seconds"

  defp format_error(_), do: "Unable to save record"
end
