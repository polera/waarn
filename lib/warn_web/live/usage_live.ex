defmodule WarnWeb.UsageLive do
  use Phoenix.LiveView

  alias Warn.SpendLogger

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      Phoenix.PubSub.subscribe(Warn.PubSub, "warn:spend")
    end

    {:ok, socket |> assign(active_tab: :usage, filter_model: "") |> reload()}
  end

  @impl true
  def handle_info({:spend_logged, _entry}, socket) do
    {:noreply, reload(socket)}
  end

  @impl true
  def handle_event("filter", %{"model" => model}, socket) do
    {:noreply, socket |> assign(filter_model: String.trim(model)) |> reload()}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="page">
      <div class="page-header">
        <h1>Usage &amp; Spend</h1>
        <form phx-change="filter" class="inline-form">
          <input name="model" value={@filter_model} placeholder="Filter by model..." />
        </form>
      </div>

      <section class="card">
        <h2>Spend by Model</h2>
        <div class="table-wrap">
          <table>
            <thead><tr><th>Model</th><th>Requests</th><th>Tokens</th><th>Spend (USD)</th></tr></thead>
            <tbody>
              <%= for row <- @by_model do %>
                <tr>
                  <td class="mono"><%= row.model %></td>
                  <td class="mono"><%= row.requests %></td>
                  <td class="mono"><%= row.tokens %></td>
                  <td class="mono">$<%= :erlang.float_to_binary(row.spend * 1.0, decimals: 6) %></td>
                </tr>
              <% end %>
            </tbody>
          </table>
        </div>
      </section>

      <section class="card">
        <h2>Audit Logs</h2>
        <div class="table-wrap">
          <table>
            <thead>
              <tr>
                <th>Time</th>
                <th>Model</th>
                <th>Provider</th>
                <th>Prompt / Completion</th>
                <th>Latency</th>
                <th>Spend</th>
                <th>Status</th>
              </tr>
            </thead>
            <tbody>
              <%= for log <- @logs do %>
                <tr>
                  <td class="mono"><%= Calendar.strftime(log.inserted_at, "%H:%M:%S") %></td>
                  <td class="mono"><%= log.model_name %></td>
                  <td><%= log.provider %></td>
                  <td class="mono"><%= log.prompt_tokens %> / <%= log.completion_tokens %></td>
                  <td class="mono"><%= log.latency_ms %>ms</td>
                  <td class="mono">$<%= :erlang.float_to_binary(log.spend_usd * 1.0, decimals: 6) %></td>
                  <td><span class={"pill pill-#{log.status}"}><%= log.status %></span></td>
                </tr>
              <% end %>
            </tbody>
          </table>
        </div>
      </section>
    </div>
    """
  end

  defp reload(socket) do
    filter = socket.assigns.filter_model

    logs =
      SpendLogger.list_recent(200)
      |> Enum.filter(fn log ->
        filter == "" or String.contains?(log.model_name, filter)
      end)

    by_model =
      logs
      |> Enum.group_by(& &1.model_name)
      |> Enum.map(fn {model, entries} ->
        %{
          model: model,
          requests: length(entries),
          tokens: Enum.reduce(entries, 0, &(&1.total_tokens + &2)),
          spend: Enum.reduce(entries, 0.0, &(&1.spend_usd + &2))
        }
      end)
      |> Enum.sort_by(& &1.spend, :desc)

    assign(socket, logs: logs, by_model: by_model)
  end
end
