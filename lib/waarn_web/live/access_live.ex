defmodule WaarnWeb.AccessLive do
  use Phoenix.LiveView

  alias Waarn.Auth

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(
       active_tab: :access,
       editing_org: nil,
       editing_team: nil,
       editing_user: nil,
       notice: nil
     )
     |> reload()}
  end

  @impl true
  def handle_event("create_org", params, socket) do
    case Auth.create_organization(params) do
      {:ok, org} ->
        {:noreply, socket |> assign(notice: "Organization #{org.name} created") |> reload()}

      {:error, reason} ->
        {:noreply, assign(socket, notice: format_error(reason))}
    end
  end

  @impl true
  def handle_event("edit_org", %{"id" => id}, socket) do
    {:noreply, assign(socket, editing_org: Auth.get_organization(id), notice: nil)}
  end

  @impl true
  def handle_event("cancel_edit_org", _params, socket) do
    {:noreply, assign(socket, editing_org: nil)}
  end

  @impl true
  def handle_event("update_org", %{"record_id" => id} = params, socket) do
    case Auth.update_organization(id, params) do
      {:ok, org} ->
        {:noreply,
         socket
         |> assign(editing_org: nil, notice: "Organization #{org.name} updated")
         |> reload()}

      {:error, :not_found} ->
        {:noreply,
         socket |> assign(editing_org: nil, notice: "Organization not found") |> reload()}

      {:error, reason} ->
        {:noreply, assign(socket, notice: format_error(reason))}
    end
  end

  @impl true
  def handle_event("delete_org", %{"id" => id}, socket) do
    _ = Auth.delete_organization(id)

    editing_org =
      if socket.assigns.editing_org && socket.assigns.editing_org.id == id,
        do: nil,
        else: socket.assigns.editing_org

    {:noreply,
     socket
     |> assign(editing_org: editing_org, notice: "Organization deleted")
     |> reload()}
  end

  @impl true
  def handle_event("create_team", params, socket) do
    case Auth.create_team(params) do
      {:ok, team} ->
        {:noreply, socket |> assign(notice: "Team #{team.name} created") |> reload()}

      {:error, reason} ->
        {:noreply, assign(socket, notice: format_error(reason))}
    end
  end

  @impl true
  def handle_event("edit_team", %{"id" => id}, socket) do
    {:noreply, assign(socket, editing_team: Auth.get_team(id), notice: nil)}
  end

  @impl true
  def handle_event("cancel_edit_team", _params, socket) do
    {:noreply, assign(socket, editing_team: nil)}
  end

  @impl true
  def handle_event("update_team", %{"record_id" => id} = params, socket) do
    case Auth.update_team(id, params) do
      {:ok, team} ->
        {:noreply,
         socket
         |> assign(editing_team: nil, notice: "Team #{team.name} updated")
         |> reload()}

      {:error, :not_found} ->
        {:noreply, socket |> assign(editing_team: nil, notice: "Team not found") |> reload()}

      {:error, reason} ->
        {:noreply, assign(socket, notice: format_error(reason))}
    end
  end

  @impl true
  def handle_event("delete_team", %{"id" => id}, socket) do
    _ = Auth.delete_team(id)

    editing_team =
      if socket.assigns.editing_team && socket.assigns.editing_team.id == id,
        do: nil,
        else: socket.assigns.editing_team

    {:noreply,
     socket
     |> assign(editing_team: editing_team, notice: "Team deleted")
     |> reload()}
  end

  @impl true
  def handle_event("create_user", params, socket) do
    case Auth.create_user(params) do
      {:ok, user} ->
        {:noreply, socket |> assign(notice: "User #{user.email} created") |> reload()}

      {:error, reason} ->
        {:noreply, assign(socket, notice: format_error(reason))}
    end
  end

  @impl true
  def handle_event("edit_user", %{"id" => id}, socket) do
    {:noreply, assign(socket, editing_user: Auth.get_user(id), notice: nil)}
  end

  @impl true
  def handle_event("cancel_edit_user", _params, socket) do
    {:noreply, assign(socket, editing_user: nil)}
  end

  @impl true
  def handle_event("update_user", %{"record_id" => id} = params, socket) do
    case Auth.update_user(id, params) do
      {:ok, user} ->
        {:noreply,
         socket
         |> assign(editing_user: nil, notice: "User #{user.email} updated")
         |> reload()}

      {:error, :not_found} ->
        {:noreply, socket |> assign(editing_user: nil, notice: "User not found") |> reload()}

      {:error, reason} ->
        {:noreply, assign(socket, notice: format_error(reason))}
    end
  end

  @impl true
  def handle_event("delete_user", %{"id" => id}, socket) do
    _ = Auth.delete_user(id)

    editing_user =
      if socket.assigns.editing_user && socket.assigns.editing_user.id == id,
        do: nil,
        else: socket.assigns.editing_user

    {:noreply,
     socket
     |> assign(editing_user: editing_user, notice: "User deleted")
     |> reload()}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="page">
      <div class="page-header">
        <h1>Access Control</h1>
        <span class="muted">Organizations, Teams, and Users</span>
      </div>

      <%= if @notice do %>
        <div class="notice"><%= @notice %></div>
      <% end %>

      <div class="card-grid">
        <section class="card">
          <h2><%= if @editing_org, do: "Edit Organization", else: "New Organization" %></h2>
          <form
            id={if @editing_org, do: "org-form-#{@editing_org.id}", else: "org-form-new"}
            phx-submit={if @editing_org, do: "update_org", else: "create_org"}
          >
            <%= if @editing_org do %>
              <input type="hidden" name="record_id" value={@editing_org.id} />
            <% end %>
            <label>Name</label>
            <input name="name" required value={@editing_org && @editing_org.name} placeholder="Acme Corp" />
            <label>Max Budget (USD)</label>
            <input
              name="max_budget_usd"
              type="number"
              step="0.01"
              value={@editing_org && @editing_org.max_budget_usd}
              placeholder="500.00"
            />
            <div class="form-actions">
              <button type="submit" class="btn btn-primary">
                <%= if @editing_org, do: "Save Org", else: "Create Org" %>
              </button>
              <%= if @editing_org do %>
                <button type="button" phx-click="cancel_edit_org" class="btn">Cancel</button>
              <% end %>
            </div>
          </form>
        </section>

        <section class="card">
          <h2><%= if @editing_team, do: "Edit Team", else: "New Team" %></h2>
          <form
            id={if @editing_team, do: "team-form-#{@editing_team.id}", else: "team-form-new"}
            phx-submit={if @editing_team, do: "update_team", else: "create_team"}
          >
            <%= if @editing_team do %>
              <input type="hidden" name="record_id" value={@editing_team.id} />
            <% end %>
            <label>Name</label>
            <input name="name" required value={@editing_team && @editing_team.name} placeholder="Platform" />
            <label>Organization</label>
            <select name="organization_id">
              <option value="" selected={is_nil(@editing_team && @editing_team.organization_id)}>None</option>
              <%= for org <- @orgs do %>
                <option value={org.id} selected={@editing_team && @editing_team.organization_id == org.id}>
                  <%= org.name %>
                </option>
              <% end %>
            </select>
            <label>Max Budget (USD)</label>
            <input
              name="max_budget_usd"
              type="number"
              step="0.01"
              value={@editing_team && @editing_team.max_budget_usd}
              placeholder="100.00"
            />
            <label>RPM Limit</label>
            <input
              name="rpm_limit"
              type="number"
              value={@editing_team && @editing_team.rpm_limit}
              placeholder="120"
            />
            <label>TPM Limit</label>
            <input
              name="tpm_limit"
              type="number"
              value={@editing_team && @editing_team.tpm_limit}
              placeholder="200000"
            />
            <div class="form-actions">
              <button type="submit" class="btn btn-primary">
                <%= if @editing_team, do: "Save Team", else: "Create Team" %>
              </button>
              <%= if @editing_team do %>
                <button type="button" phx-click="cancel_edit_team" class="btn">Cancel</button>
              <% end %>
            </div>
          </form>
        </section>

        <section class="card">
          <h2><%= if @editing_user, do: "Edit User", else: "New User" %></h2>
          <form
            id={if @editing_user, do: "user-form-#{@editing_user.id}", else: "user-form-new"}
            phx-submit={if @editing_user, do: "update_user", else: "create_user"}
          >
            <%= if @editing_user do %>
              <input type="hidden" name="record_id" value={@editing_user.id} />
            <% end %>
            <label>Email</label>
            <input
              name="email"
              type="email"
              required
              value={@editing_user && @editing_user.email}
              placeholder="dev@example.com"
            />
            <label>Team</label>
            <select name="team_id">
              <option value="" selected={is_nil(@editing_user && @editing_user.team_id)}>None</option>
              <%= for team <- @teams do %>
                <option value={team.id} selected={@editing_user && @editing_user.team_id == team.id}>
                  <%= team.name %>
                </option>
              <% end %>
            </select>
            <label for="user-role">Role</label>
            <select id="user-role" name="role" aria-describedby="user-role-help">
              <%= for {role, label} <- user_roles() do %>
                <option value={role} selected={role == ((@editing_user && @editing_user.role) || "member")}>
                  <%= label %>
                </option>
              <% end %>
            </select>
            <small id="user-role-help" class="muted">
              Org admins need a team assigned to an organization to view its spend. Global admins can view spend across all organizations.
            </small>
            <label>Max Budget (USD)</label>
            <input
              name="max_budget_usd"
              type="number"
              step="0.01"
              value={@editing_user && @editing_user.max_budget_usd}
              placeholder="50.00"
            />
            <div class="form-actions">
              <button type="submit" class="btn btn-primary">
                <%= if @editing_user, do: "Save User", else: "Create User" %>
              </button>
              <%= if @editing_user do %>
                <button type="button" phx-click="cancel_edit_user" class="btn">Cancel</button>
              <% end %>
            </div>
          </form>
        </section>
      </div>

      <section class="card">
        <h2>Organizations (<%= length(@orgs) %>)</h2>
        <%= if @orgs == [] do %>
          <p class="muted">No organizations created yet.</p>
        <% else %>
          <div class="table-wrap">
            <table>
              <thead>
                <tr>
                  <th>Name</th>
                  <th>Max Budget</th>
                  <th>ID</th>
                  <th class="col-actions">Actions</th>
                </tr>
              </thead>
              <tbody>
                <%= for org <- @orgs do %>
                  <tr>
                    <td><%= org.name %></td>
                    <td class="mono"><%= format_budget(org.max_budget_usd) %></td>
                    <td class="mono id-cell"><%= org.id %></td>
                    <td class="col-actions">
                      <div class="actions">
                        <button phx-click="edit_org" phx-value-id={org.id} class="btn btn-sm">Edit</button>
                        <button phx-click="delete_org" phx-value-id={org.id} class="btn btn-sm btn-danger">Delete</button>
                      </div>
                    </td>
                  </tr>
                <% end %>
              </tbody>
            </table>
          </div>
        <% end %>
      </section>

      <section class="card">
        <h2>Teams (<%= length(@teams) %>)</h2>
        <%= if @teams == [] do %>
          <p class="muted">No teams created yet.</p>
        <% else %>
          <div class="table-wrap">
            <table>
              <thead>
                <tr>
                  <th>Name</th>
                  <th>Organization</th>
                  <th>Max Budget</th>
                  <th>RPM / TPM</th>
                  <th>ID</th>
                  <th class="col-actions">Actions</th>
                </tr>
              </thead>
              <tbody>
                <%= for team <- @teams do %>
                  <tr>
                    <td><%= team.name %></td>
                    <td><%= Map.get(@org_names, team.organization_id, "—") %></td>
                    <td class="mono"><%= format_budget(team.max_budget_usd) %></td>
                    <td class="mono"><%= team.rpm_limit || "∞" %> / <%= team.tpm_limit || "∞" %></td>
                    <td class="mono id-cell"><%= team.id %></td>
                    <td class="col-actions">
                      <div class="actions">
                        <button phx-click="edit_team" phx-value-id={team.id} class="btn btn-sm">Edit</button>
                        <button phx-click="delete_team" phx-value-id={team.id} class="btn btn-sm btn-danger">Delete</button>
                      </div>
                    </td>
                  </tr>
                <% end %>
              </tbody>
            </table>
          </div>
        <% end %>
      </section>

      <section class="card">
        <h2>Users (<%= length(@users) %>)</h2>
        <%= if @users == [] do %>
          <p class="muted">No users created yet.</p>
        <% else %>
          <div class="table-wrap">
            <table>
              <thead>
                <tr>
                  <th>Email</th>
                  <th>Team</th>
                  <th>Role</th>
                  <th>Max Budget</th>
                  <th>ID</th>
                  <th class="col-actions">Actions</th>
                </tr>
              </thead>
              <tbody>
                <%= for user <- @users do %>
                  <tr>
                    <td><%= user.email %></td>
                    <td><%= Map.get(@team_names, user.team_id, "—") %></td>
                    <td><%= user.role %></td>
                    <td class="mono"><%= format_budget(user.max_budget_usd) %></td>
                    <td class="mono id-cell"><%= user.id %></td>
                    <td class="col-actions">
                      <div class="actions">
                        <button phx-click="edit_user" phx-value-id={user.id} class="btn btn-sm">Edit</button>
                        <button phx-click="delete_user" phx-value-id={user.id} class="btn btn-sm btn-danger">Delete</button>
                      </div>
                    </td>
                  </tr>
                <% end %>
              </tbody>
            </table>
          </div>
        <% end %>
      </section>
    </div>
    """
  end

  defp reload(socket) do
    orgs = Auth.list_organizations()
    teams = Auth.list_teams()
    users = Auth.list_users()

    assign(socket,
      orgs: orgs,
      teams: teams,
      users: users,
      org_names: Map.new(orgs, &{&1.id, &1.name}),
      team_names: Map.new(teams, &{&1.id, &1.name})
    )
  end

  defp user_roles do
    [
      {"member", "Member"},
      {"org_admin", "Organization Admin"},
      {"global_admin", "Global Admin"}
    ]
  end

  defp format_budget(nil), do: "∞"
  defp format_budget(val), do: "$" <> :erlang.float_to_binary(val * 1.0, decimals: 2)

  defp format_error(:duplicate_email), do: "User with this email already exists"
  defp format_error(:invalid_email), do: "Valid email is required"
  defp format_error(:invalid_role), do: "Select a valid role"
  defp format_error(:invalid_budget), do: "Budget must be non-negative"
  defp format_error(:invalid_limit), do: "Rate limit must be non-negative"
  defp format_error(_), do: "Unable to save record"
end
