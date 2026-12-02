defmodule WaarnWeb.ReportComponents do
  use Phoenix.Component
  use Phoenix.VerifiedRoutes, endpoint: WaarnWeb.OpsEndpoint, router: WaarnWeb.OpsRouter

  attr :user_id, :string, required: true
  attr :email, :string, default: nil
  attr :fallback, :string, default: "—"

  def user_link(assigns) do
    ~H"""
    <a :if={@email} href={~p"/access/users/#{@user_id}/usage"} class="user-usage-link">{@email}</a>
    <span :if={!@email}>{@fallback}</span>
    """
  end

  alias WaarnWeb.SpendFilters

  @date_ranges [
    {"24h", "Last 24 hours"},
    {"7d", "Last 7 days"},
    {"30d", "Last 30 days"},
    {"mtd", "MTD (Month to date)"},
    {"all", "All time"},
    {"custom", "Custom"}
  ]

  def usage_filter_params(params) do
    params
    |> Map.take(~w(model range from to))
    |> Map.filter(fn {_key, value} -> is_binary(value) end)
  end

  attr :id, :string, required: true
  attr :filters, :map, required: true

  def usage_filters(assigns) do
    assigns = assign(assigns, date_ranges: @date_ranges)

    ~H"""
    <section class="card filter-card">
      <form id={"#{@id}-filter-form"} phx-change="filter" phx-submit="filter" class="filter-bar">
        <div class="filter-field">
          <label for={"#{@id}-model"}>Model</label>
          <input id={"#{@id}-model"} name="model" value={@filters.model} placeholder="Filter by model..." phx-debounce="250" />
        </div>
        <div class="filter-field">
          <label for={"#{@id}-range"}>Date Range</label>
          <select id={"#{@id}-range"} name="range">
            <option :for={{value, label} <- @date_ranges} value={value} selected={value == @filters.range}>{label}</option>
          </select>
        </div>
        <div class="filter-field">
          <label for={"#{@id}-from"}>From (UTC)</label>
          <input id={"#{@id}-from"} type="date" name="from" value={@filters.from} />
        </div>
        <div class="filter-field">
          <label for={"#{@id}-to"}>To (UTC)</label>
          <input id={"#{@id}-to"} type="date" name="to" value={@filters.to} />
        </div>
        <div class="filter-actions">
          <button :if={SpendFilters.active?(@filters)} type="button" phx-click="reset_filters" class="btn">Reset</button>
        </div>
      </form>
    </section>
    """
  end

  attr :table_id, :string, required: true
  attr :label, :string, required: true

  def csv_download(assigns) do
    ~H"""
    <button type="button" class="btn btn-sm" data-csv-table={@table_id} aria-label={"Download #{@label} CSV"}>
      Download CSV
    </button>
    """
  end

  attr :title, :string, required: true
  attr :rows, :list, required: true
  attr :label_key, :atom, required: true
  attr :metric, :atom, required: true

  def bar_chart(assigns) do
    rows = assigns.rows |> Enum.sort_by(&Map.fetch!(&1, assigns.metric), :desc) |> Enum.take(8)
    max_value = Enum.reduce(rows, 0, &max(Map.fetch!(&1, assigns.metric), &2))
    assigns = assign(assigns, rows: rows, max_value: max(max_value, 1.0e-9))

    ~H"""
    <figure :if={@rows != []} class="report-chart">
      <figcaption>{@title}<span class="muted"> · Top {length(@rows)}</span></figcaption>
      <ul>
        <li :for={row <- @rows}>
          <span class="report-chart-label">{Map.fetch!(row, @label_key)}</span>
          <div class="report-chart-track" aria-hidden="true">
            <div class="report-chart-bar" style={"width: #{bar_width(row, @metric, @max_value)}%"}>
            </div>
          </div>
          <span class="mono">{format_value(row, @metric)}</span>
        </li>
      </ul>
    </figure>
    """
  end

  defp bar_width(row, metric, max_value), do: max(Map.fetch!(row, metric), 0) / max_value * 100

  defp format_value(row, :spend), do: "$" <> :erlang.float_to_binary(row.spend * 1.0, decimals: 6)
  defp format_value(row, metric), do: Map.fetch!(row, metric)
end
