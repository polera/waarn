defmodule WaarnWeb.UsageLive do
  use Phoenix.LiveView

  alias Waarn.SpendLogger
  alias WaarnWeb.SpendFilters

  @spend_refresh_interval_ms 1_000

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      Phoenix.PubSub.subscribe(Waarn.PubSub, SpendLogger.topic(socket.assigns.access_org_id))
    end

    {:ok,
     socket
     |> assign(
       active_tab: :usage,
       filters: SpendFilters.parse_params(%{}),
       expanded_errors: MapSet.new(),
       spend_refresh_cooldown: false,
       spend_refresh_dirty: false
     )
     |> reload()}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    filters = SpendFilters.parse_params(params)
    {:noreply, socket |> assign(filters: filters) |> reload()}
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
     |> reload()}
  end

  def handle_info(:spend_refresh_cooldown, %{assigns: %{spend_refresh_dirty: true}} = socket) do
    Process.send_after(self(), :spend_refresh_cooldown, @spend_refresh_interval_ms)

    {:noreply,
     socket
     |> assign(spend_refresh_cooldown: true, spend_refresh_dirty: false)
     |> reload()}
  end

  def handle_info(:spend_refresh_cooldown, socket) do
    {:noreply, assign(socket, spend_refresh_cooldown: false, spend_refresh_dirty: false)}
  end

  @impl true
  def handle_event("toggle_error", %{"id" => id}, socket) do
    {:noreply, SpendFilters.toggle_error(socket, id)}
  end

  @impl true
  def handle_event("filter", params, socket) do
    updated = SpendFilters.from_form_params(socket.assigns.filters, params)
    {:noreply, push_patch(socket, to: SpendFilters.patch_path("/usage", updated))}
  end

  @impl true
  def handle_event("reset_filters", _params, socket) do
    {:noreply, push_patch(socket, to: "/usage")}
  end

  @impl true
  def handle_event("page", %{"page" => page}, socket) do
    parsed_page =
      case Integer.parse(to_string(page)) do
        {n, ""} when n > 0 -> n
        _ -> 1
      end

    updated = %{socket.assigns.filters | page: parsed_page}
    {:noreply, push_patch(socket, to: SpendFilters.patch_path("/usage", updated))}
  end

  @impl true
  def handle_event("per_page", %{"per_page" => per_page}, socket) do
    parsed =
      case Integer.parse(to_string(per_page)) do
        {n, ""} when n in [25, 50, 100] -> n
        _ -> 25
      end

    updated = %{socket.assigns.filters | per_page: parsed, page: 1}
    {:noreply, push_patch(socket, to: SpendFilters.patch_path("/usage", updated))}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="page">
      <div class="page-header">
        <h1>Usage &amp; Spend</h1>
        <span class="muted">Filtered breakdown and audit trail</span>
      </div>

      <SpendFilters.filter_bar filters={@filters} users={@users} global={is_nil(@access_org_id)} />

      <section class="card">
        <h2>Spend by Model</h2>
        <WaarnWeb.ReportComponents.csv_download :if={@by_model != []} table_id="usage-by-model" label="model breakdown" />
        <WaarnWeb.ReportComponents.bar_chart title="Spend by model (USD)" rows={@by_model} label_key={:model} metric={:spend} />
        <%= if @by_model == [] do %>
          <p class="muted">No usage recorded for the selected filters.</p>
        <% else %>
          <div class="table-wrap">
            <table id="usage-by-model">
              <thead>
                <tr>
                  <th>Model</th>
                  <th>Requests</th>
                  <th>Tokens</th>
                  <th>Spend (USD)</th>
                </tr>
              </thead>
              <tbody>
                <%= for row <- @by_model do %>
                  <tr>
                    <td class="mono"><%= row.model %></td>
                    <td class="mono"><%= row.requests %></td>
                    <td class="mono"><%= row.tokens %></td>
                    <td class="mono" data-csv-value={row.spend}>$<%= :erlang.float_to_binary(row.spend * 1.0, decimals: 6) %></td>
                  </tr>
                <% end %>
              </tbody>
            </table>
          </div>
        <% end %>
      </section>

      <section class="card">
        <h2>Audit Logs</h2>
        <%= if @entries == [] do %>
          <p class="muted">No requests match the selected filters.</p>
        <% else %>
          <div class="table-wrap">
            <table>
              <thead>
                <tr>
                  <th>Time (UTC)</th>
                  <th>User</th>
                  <th>Model / Provider</th>
                  <th title="Agent harness and version reported by the request's User-Agent">Agent Harness</th>
                  <th class="num">Prompt / Completion</th>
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
                    <td class="mono num"><%= log.prompt_tokens %> / <%= log.completion_tokens %></td>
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

  defp reload(socket) do
    %{filters: filters, access_org_id: org_id} = socket.assigns

    socket
    |> assign(SpendFilters.load(filters, org_id, include_by_model: true))
    |> SpendFilters.retain_visible_errors()
  end
end
