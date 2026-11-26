defmodule WarnWeb.AccessLive do
  use Phoenix.LiveView

  alias Warn.Auth

  @impl true
  def mount(_params, _session, socket) do
    {:ok, socket |> assign(active_tab: :access) |> reload()}
  end

  @impl true
  def handle_event("create_org", params, socket) do
    {:ok, _} = Auth.create_organization(params)
    {:noreply, reload(socket)}
  end

  @impl true
  def handle_event("create_team", params, socket) do
    {:ok, _} = Auth.create_team(params)
    {:noreply, reload(socket)}
  end

  @impl true
  def handle_event("create_user", params, socket) do
    {:ok, _} = Auth.create_user(params)
    {:noreply, reload(socket)}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="page">
      <div class="page-header">
        <h1>Access Control</h1>
        <span class="muted">Organizations, Teams, and Users</span>
      </div>

      <div class="form-grid">
        <section class="card">
          <h2>New Organization</h2>
          <form phx-submit="create_org">
            <label>Name</label>
            <input name="name" required placeholder="Acme Corp" />
            <label>Max Budget (USD)</label>
            <input name="max_budget_usd" type="number" step="0.01" placeholder="500.00" />
            <button type="submit" class="btn btn-primary">Create Org</button>
          </form>
        </section>

        <section class="card">
          <h2>New Team</h2>
          <form phx-submit="create_team">
            <label>Name</label>
            <input name="name" required placeholder="Platform" />
            <label>Organization</label>
            <select name="organization_id">
              <option value="">None</option>
              <%= for org <- @orgs do %>
                <option value={org.id}><%= org.name %></option>
              <% end %>
            </select>
            <label>Max Budget (USD)</label>
            <input name="max_budget_usd" type="number" step="0.01" placeholder="100.00" />
            <button type="submit" class="btn btn-primary">Create Team</button>
          </form>
        </section>

        <section class="card">
          <h2>New User</h2>
          <form phx-submit="create_user">
            <label>Email</label>
            <input name="email" type="email" required placeholder="dev@example.com" />
            <label>Team</label>
            <select name="team_id">
              <option value="">None</option>
              <%= for team <- @teams do %>
                <option value={team.id}><%= team.name %></option>
              <% end %>
            </select>
            <button type="submit" class="btn btn-primary">Create User</button>
          </form>
        </section>
      </div>

      <section class="card">
        <h2>Organizations (<%= length(@orgs) %>)</h2>
        <table>
          <thead><tr><th>Name</th><th>Max Budget</th><th>ID</th></tr></thead>
          <tbody>
            <%= for org <- @orgs do %>
              <tr>
                <td><%= org.name %></td>
                <td class="mono"><%= org.max_budget_usd || "∞" %></td>
                <td class="mono"><%= org.id %></td>
              </tr>
            <% end %>
          </tbody>
        </table>
      </section>

      <section class="card">
        <h2>Teams (<%= length(@teams) %>)</h2>
        <table>
          <thead><tr><th>Name</th><th>Max Budget</th><th>ID</th></tr></thead>
          <tbody>
            <%= for team <- @teams do %>
              <tr>
                <td><%= team.name %></td>
                <td class="mono"><%= team.max_budget_usd || "∞" %></td>
                <td class="mono"><%= team.id %></td>
              </tr>
            <% end %>
          </tbody>
        </table>
      </section>

      <section class="card">
        <h2>Users (<%= length(@users) %>)</h2>
        <table>
          <thead><tr><th>Email</th><th>Role</th><th>ID</th></tr></thead>
          <tbody>
            <%= for user <- @users do %>
              <tr>
                <td><%= user.email %></td>
                <td><%= user.role %></td>
                <td class="mono"><%= user.id %></td>
              </tr>
            <% end %>
          </tbody>
        </table>
      </section>
    </div>
    """
  end

  defp reload(socket) do
    assign(socket,
      orgs: Auth.list_organizations(),
      teams: Auth.list_teams(),
      users: Auth.list_users()
    )
  end
end
