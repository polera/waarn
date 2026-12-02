defmodule WaarnWeb.UsageLive do
  use Phoenix.LiveView

  alias Waarn.SpendLogger
  alias WaarnWeb.SpendFilters

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      Phoenix.PubSub.subscribe(Waarn.PubSub, SpendLogger.topic(socket.assigns.access_org_id))
    end

    {:ok,
     socket
     |> assign(active_tab: :usage, filters: SpendFilters.parse_params(%{}))
     |> reload()}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    filters = SpendFilters.parse_params(params)
    {:noreply, socket |> assign(filters: filters) |> reload()}
  end

  @impl true
  def handle_info({:spend_logged, _entry}, socket) do
    {:noreply, reload(socket)}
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
                  <th>Model</th>
                  <th>Provider</th>
                  <th title="Agent harness and version reported by the request's User-Agent">Agent Harness</th>
                  <th>Prompt / Completion</th>
                  <th>Latency</th>
                  <th>Spend</th>
                  <th>Status</th>
                </tr>
              </thead>
              <tbody>
                <%= for log <- @entries do %>
                  <tr>
                    <td class="mono"><%= SpendFilters.format_timestamp(log.inserted_at) %></td>
                    <td class="mono"><SpendFilters.log_user_link log={log} user_map={@user_map} key_map={@key_map} org_id={@access_org_id} /></td>
                    <td class="mono"><%= log.model_name %></td>
                    <td><%= log.provider %></td>
                    <td><%= SpendFilters.format_agent_harness(log) %></td>
                    <td class="mono"><%= log.prompt_tokens %> / <%= log.completion_tokens %></td>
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

  defp reload(socket) do
    %{filters: filters, access_org_id: org_id} = socket.assigns
    assign(socket, SpendFilters.load(filters, org_id, include_by_model: true))
  end
end
