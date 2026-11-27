defmodule WarnWeb.DashboardLive do
  use Phoenix.LiveView

  alias Warn.{Cluster, Config, SpendLogger}
  alias Warn.Router.DeploymentTracker

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      Phoenix.PubSub.subscribe(Warn.PubSub, "warn:spend")
      Phoenix.PubSub.subscribe(Warn.PubSub, "warn:cluster_ui")
    end

    {:ok, load_dashboard(socket)}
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
                  <th>Model</th>
                  <th>Provider</th>
                  <th>Tokens</th>
                  <th>Latency</th>
                  <th>Spend</th>
                  <th>Status</th>
                </tr>
              </thead>
              <tbody>
                <%= for log <- @recent_logs do %>
                  <tr>
                    <td class="mono"><%= Calendar.strftime(log.inserted_at, "%H:%M:%S") %></td>
                    <td class="mono"><%= log.model_name %></td>
                    <td><%= log.provider %></td>
                    <td class="mono"><%= log.total_tokens %></td>
                    <td class="mono"><%= log.latency_ms %>ms</td>
                    <td class="mono">$<%= :erlang.float_to_binary(log.spend_usd * 1.0, decimals: 6) %></td>
                    <td><span class={"pill pill-#{log.status}"}><%= log.status %></span></td>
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

  defp load_dashboard(socket) do
    deployments = Config.list_all_deployments()
    cooled = Enum.count(deployments, &DeploymentTracker.in_cooldown?(&1.id))

    assign(socket,
      active_tab: :dashboard,
      summary: SpendLogger.summary(),
      recent_logs: SpendLogger.list_recent(25),
      total_deployments: length(deployments),
      healthy_count: length(deployments) - cooled,
      cluster_nodes: Cluster.nodes()
    )
  end
end
