defmodule WaarnWeb.DashboardLive do
  use Phoenix.LiveView

  alias Waarn.{Cluster, Config, SpendLogger}
  alias Waarn.Router.DeploymentTracker
  alias WaarnWeb.SpendFilters

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      Phoenix.PubSub.subscribe(Waarn.PubSub, "waarn:spend")
      Phoenix.PubSub.subscribe(Waarn.PubSub, "waarn:cluster_ui")
    end

    {:ok,
     socket
     |> assign(active_tab: :dashboard, filters: SpendFilters.parse_params(%{}))
     |> load_dashboard()}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    filters = SpendFilters.parse_params(params)
    {:noreply, socket |> assign(filters: filters) |> load_dashboard()}
  end

  @impl true
  def handle_event("filter", params, socket) do
    updated = SpendFilters.from_form_params(socket.assigns.filters, params)
    {:noreply, push_patch(socket, to: SpendFilters.patch_path("/", updated))}
  end

  @impl true
  def handle_event("reset_filters", _params, socket) do
    {:noreply, push_patch(socket, to: "/")}
  end

  @impl true
  def handle_event("page", %{"page" => page}, socket) do
    parsed_page =
      case Integer.parse(to_string(page)) do
        {n, ""} when n > 0 -> n
        _ -> 1
      end

    updated = %{socket.assigns.filters | page: parsed_page}
    {:noreply, push_patch(socket, to: SpendFilters.patch_path("/", updated))}
  end

  @impl true
  def handle_event("per_page", %{"per_page" => per_page}, socket) do
    parsed =
      case Integer.parse(to_string(per_page)) do
        {n, ""} when n in [25, 50, 100] -> n
        _ -> 25
      end

    updated = %{socket.assigns.filters | per_page: parsed, page: 1}
    {:noreply, push_patch(socket, to: SpendFilters.patch_path("/", updated))}
  end

  @impl true
  def handle_info({:spend_logged, _entry}, socket) do
    {:noreply, load_dashboard(socket)}
  end

  @impl true
  def handle_info({:cluster_nodes_changed, nodes}, socket) do
    {:noreply, assign(socket, cluster_nodes: nodes)}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="page">
      <div class="page-header">
        <h1>Dashboard</h1>
        <span class="muted">Live gateway overview</span>
      </div>

      <SpendFilters.filter_bar filters={@filters} users={@users} />

      <div class="kpi-grid">
        <div class="card kpi">
          <div class="kpi-label">Requests</div>
          <div class="kpi-value"><%= @summary.total_requests %></div>
        </div>
        <div class="card kpi">
          <div class="kpi-label">Tokens</div>
          <div class="kpi-value"><%= @summary.total_tokens %></div>
        </div>
        <div class="card kpi">
          <div class="kpi-label">Spend (USD)</div>
          <div class="kpi-value">$<%= :erlang.float_to_binary(@summary.total_spend_usd * 1.0, decimals: 6) %></div>
        </div>
        <div class="card kpi">
          <div class="kpi-label">Deployments</div>
          <div class="kpi-value"><%= @healthy_count %> / <%= @total_deployments %></div>
        </div>
        <div class="card kpi">
          <div class="kpi-label">Cluster Nodes</div>
          <div class="kpi-value"><%= length(@cluster_nodes) %></div>
        </div>
      </div>

      <section class="card">
        <h2>BEAM Cluster</h2>
        <div style="display: flex; gap: 0.5rem; flex-wrap: wrap;">
          <%= for node <- @cluster_nodes do %>
            <span class="pill pill-ok mono"><%= node %></span>
          <% end %>
        </div>
      </section>

      <section class="card">
        <h2>Recent Requests</h2>
        <%= if @recent_logs == [] do %>
          <p class="muted">No requests recorded yet.</p>
        <% else %>
          <div class="table-wrap">
            <table>
              <thead>
                <tr>
                  <th>Time (UTC)</th>
                  <th>User</th>
                  <th>Model</th>
                  <th>Provider</th>
                  <th title="Agent harness and version reported by the request's User-Agent">Agent Harness</th>
                  <th>Tokens</th>
                  <th>Latency</th>
                  <th>Spend</th>
                  <th>Status</th>
                </tr>
              </thead>
              <tbody>
                <%= for log <- @recent_logs do %>
                  <tr>
                    <td class="mono"><%= SpendFilters.format_timestamp(log.inserted_at) %></td>
                    <td class="mono"><%= SpendFilters.format_log_user(log, @user_map, @key_map) %></td>
                    <td class="mono"><%= log.model_name %></td>
                    <td><%= log.provider %></td>
                    <td><%= SpendFilters.format_agent_harness(log) %></td>
                    <td class="mono"><%= log.total_tokens %></td>
                    <td class="mono"><%= log.latency_ms %>ms</td>
                    <td class="mono">$<%= :erlang.float_to_binary(log.spend_usd * 1.0, decimals: 6) %></td>
                    <td><span class={"pill pill-#{log.status}"}><%= log.status %></span></td>
                  </tr>
                <% end %>
              </tbody>
            </table>
          </div>
          <SpendFilters.pagination_bar
            page={@page}
            total_pages={@total_pages}
            total_count={@total_count}
            per_page={@per_page}
          />
        <% end %>
      </section>
    </div>
    """
  end

  defp load_dashboard(socket) do
    deployments = Config.list_all_deployments()
    cooled = Enum.count(deployments, &DeploymentTracker.in_cooldown?(&1.id))
    users = SpendFilters.users()
    result = socket.assigns.filters |> SpendFilters.to_logger_opts() |> SpendLogger.query()

    assign(socket,
      active_tab: :dashboard,
      users: users,
      user_map: SpendFilters.user_map(users),
      key_map: SpendFilters.key_map(),
      summary: result.summary,
      recent_logs: result.entries,
      page: result.page,
      total_pages: result.total_pages,
      total_count: result.total_count,
      per_page: result.per_page,
      total_deployments: length(deployments),
      healthy_count: length(deployments) - cooled,
      cluster_nodes: Cluster.nodes()
    )
  end
end
