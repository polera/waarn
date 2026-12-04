defmodule WaarnWeb.DashboardLive do
  use Phoenix.LiveView

  alias Waarn.{Cluster, Config, SpendLogger}
  alias Waarn.Router.DeploymentTracker
  alias WaarnWeb.SpendFilters

  @spend_refresh_interval_ms 1_000

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      Phoenix.PubSub.subscribe(Waarn.PubSub, SpendLogger.topic(socket.assigns.access_org_id))

      if is_nil(socket.assigns.access_org_id) do
        Phoenix.PubSub.subscribe(Waarn.PubSub, "waarn:cluster_ui")
      end
    end

    {:ok,
     socket
     |> assign(
       active_tab: :dashboard,
       filters: SpendFilters.parse_params(%{}),
       expanded_errors: MapSet.new(),
       spend_refresh_cooldown: false,
       spend_refresh_dirty: false
     )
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
  def handle_event("toggle_error", %{"id" => id}, socket) do
    {:noreply, SpendFilters.toggle_error(socket, id)}
  end

  @impl true
  def handle_info({:spend_logged, _entry}, %{assigns: %{spend_refresh_cooldown: true}} = socket) do
    {:noreply, assign(socket, spend_refresh_dirty: true)}
  end

  def handle_info({:spend_logged, _entry}, socket) do
    Process.send_after(self(), :spend_refresh_cooldown, @spend_refresh_interval_ms)

    {:noreply,
     socket
     |> assign(spend_refresh_cooldown: true, spend_refresh_dirty: false)
     |> load_dashboard()}
  end

  def handle_info(:spend_refresh_cooldown, %{assigns: %{spend_refresh_dirty: true}} = socket) do
    Process.send_after(self(), :spend_refresh_cooldown, @spend_refresh_interval_ms)

    {:noreply,
     socket
     |> assign(spend_refresh_cooldown: true, spend_refresh_dirty: false)
     |> load_dashboard()}
  end

  def handle_info(:spend_refresh_cooldown, socket) do
    {:noreply, assign(socket, spend_refresh_cooldown: false, spend_refresh_dirty: false)}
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

      <SpendFilters.filter_bar filters={@filters} users={@users} global={is_nil(@access_org_id)} />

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
        <div :if={is_nil(@access_org_id)} class="card kpi">
          <div class="kpi-label">Deployments</div>
          <div class="kpi-value"><%= @healthy_count %> / <%= @total_deployments %></div>
        </div>
        <div :if={is_nil(@access_org_id)} class="card kpi">
          <div class="kpi-label">Cluster Nodes</div>
          <div class="kpi-value"><%= length(@cluster_nodes) %></div>
        </div>
      </div>

      <section :if={is_nil(@access_org_id)} class="card">
        <h2>BEAM Cluster</h2>
        <div style="display: flex; gap: 0.5rem; flex-wrap: wrap;">
          <%= for node <- @cluster_nodes do %>
            <span class="pill pill-ok mono"><%= node %></span>
          <% end %>
        </div>
      </section>

      <section :if={@by_model != []} class="card">
        <h2>Model Usage</h2>
        <WaarnWeb.ReportComponents.bar_chart title="Requests by model" rows={@by_model} label_key={:model} metric={:requests} />
      </section>

      <section class="card">
        <h2>Recent Requests</h2>
        <%= if @entries == [] do %>
          <p class="muted">No requests recorded yet.</p>
        <% else %>
          <div class="table-wrap">
            <table>
              <thead>
                <tr>
                  <th>Time (UTC)</th>
                  <th>User</th>
                  <th>Model / Provider</th>
                  <th title="Agent harness and version reported by the request's User-Agent">Agent Harness</th>
                  <th class="num">Tokens</th>
                  <th class="num">Latency</th>
                  <th class="num">Spend</th>
                  <th>Status</th>
                </tr>
              </thead>
              <tbody>
                <%= for log <- @entries do %>
                  <tr>
                    <td class="mono"><%= SpendFilters.format_timestamp(log.inserted_at) %></td>
                    <td class="mono"><SpendFilters.log_user_link log={log} user_map={@user_map} key_map={@key_map} org_id={@access_org_id} /></td>
                    <td class="cell-truncate" title={"#{log.model_name} (#{log.provider})"}>
                      <span class="mono"><%= log.model_name %></span>
                      <span class="cell-sub"><%= log.provider %></span>
                    </td>
                    <td><%= SpendFilters.format_agent_harness(log) %></td>
                    <td class="mono num"><%= log.total_tokens %></td>
                    <td class="mono num"><%= log.latency_ms %>ms</td>
                    <td class="mono num">$<%= :erlang.float_to_binary(log.spend_usd * 1.0, decimals: 6) %></td>
                    <td><SpendFilters.status_cell log={log} expanded={MapSet.member?(@expanded_errors, log.id)} /></td>
                  </tr>
                  <SpendFilters.error_detail_row log={log} expanded={MapSet.member?(@expanded_errors, log.id)} colspan={8} />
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
    %{filters: filters, access_org_id: org_id} = socket.assigns

    socket =
      socket
      |> assign(SpendFilters.load(filters, org_id, include_by_model: true))
      |> SpendFilters.retain_visible_errors()

    if is_nil(org_id) do
      deployments = Config.list_all_deployments()
      cooled = Enum.count(deployments, &DeploymentTracker.in_cooldown?(&1.id))

      assign(socket,
        total_deployments: length(deployments),
        healthy_count: length(deployments) - cooled,
        cluster_nodes: Cluster.nodes()
      )
    else
      socket
    end
  end
end
