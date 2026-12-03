defmodule WaarnWeb.SpendFilters do
  use Phoenix.Component

  alias Waarn.{Auth, SpendLogger}

  @default_range "7d"
  @valid_ranges ~w(all 24h 7d 30d mtd custom)
  @default_per_page 25
  @per_page_options [25, 50, 100]

  def default_range, do: @default_range
  def per_page_options, do: @per_page_options

  def parse_params(params, now \\ DateTime.utc_now()) when is_map(params) do
    raw_from = String.trim(to_string(Map.get(params, "from", "")))
    raw_to = String.trim(to_string(Map.get(params, "to", "")))
    raw_range = String.trim(to_string(Map.get(params, "range", "")))

    range =
      cond do
        raw_range in @valid_ranges -> raw_range
        raw_from != "" or raw_to != "" -> "custom"
        true -> @default_range
      end

    {from_input, to_input} =
      if range == "custom" do
        {normalize_date_input(raw_from), normalize_date_input(raw_to)}
      else
        {"", ""}
      end

    {from_dt, to_dt} = resolve_range(range, from_input, to_input, now)

    %{
      user: String.trim(to_string(Map.get(params, "user", ""))),
      model: String.trim(to_string(Map.get(params, "model", ""))),
      range: range,
      from: from_input,
      to: to_input,
      from_dt: from_dt,
      to_dt: to_dt,
      page: parse_page(Map.get(params, "page")),
      per_page: parse_per_page(Map.get(params, "per_page"))
    }
  end

  def from_form_params(current, params) when is_map(current) and is_map(params) do
    target = List.first(List.wrap(Map.get(params, "_target")))
    raw_range = String.trim(to_string(Map.get(params, "range", current.range)))
    raw_from = String.trim(to_string(Map.get(params, "from", "")))
    raw_to = String.trim(to_string(Map.get(params, "to", "")))

    range =
      cond do
        target in ["from", "to"] ->
          "custom"

        target == "range" and raw_range in @valid_ranges ->
          raw_range

        raw_from != current.from or raw_to != current.to ->
          "custom"

        raw_range in @valid_ranges ->
          raw_range

        true ->
          current.range
      end

    {from_input, to_input} =
      if range == "custom" do
        {normalize_date_input(raw_from), normalize_date_input(raw_to)}
      else
        {"", ""}
      end

    %{
      current
      | user: String.trim(to_string(Map.get(params, "user", ""))),
        model: String.trim(to_string(Map.get(params, "model", ""))),
        range: range,
        from: from_input,
        to: to_input,
        page: 1
    }
  end

  def to_query_params(filters) when is_map(filters) do
    %{}
    |> maybe_put("user", filters.user, "")
    |> maybe_put("model", filters.model, "")
    |> maybe_put("range", filters.range, @default_range)
    |> maybe_put("from", if(filters.range == "custom", do: filters.from, else: ""), "")
    |> maybe_put("to", if(filters.range == "custom", do: filters.to, else: ""), "")
    |> maybe_put("page", to_string(filters.page), "1")
    |> maybe_put("per_page", to_string(filters.per_page), to_string(@default_per_page))
  end

  def patch_path(base_path, filters) do
    case URI.encode_query(to_query_params(filters)) do
      "" -> base_path
      qs -> "#{base_path}?#{qs}"
    end
  end

  def active?(filters) do
    filters.user != "" or filters.model != "" or filters.range != @default_range
  end

  def to_logger_opts(filters, extra \\ []) do
    [
      user_id: filters.user,
      model: filters.model,
      from: filters.from_dt,
      to: filters.to_dt,
      page: filters.page,
      per_page: filters.per_page
    ] ++ extra
  end

  def load(filters, org_id, opts \\ []) do
    scope = if is_nil(org_id), do: :all, else: {:organization, org_id}
    users = users(org_id)
    result = filters |> to_logger_opts(Keyword.put(opts, :scope, scope)) |> SpendLogger.query()

    Map.merge(result, %{
      users: users,
      user_map: user_map(users),
      key_map: if(is_nil(org_id), do: key_map(), else: %{})
    })
  end

  def users(org_id \\ nil) do
    Auth.list_users()
    |> Enum.filter(&(is_nil(org_id) or Auth.user_organization_id(&1) == org_id))
    |> Enum.sort_by(&String.downcase(&1.email || ""))
  end

  def user_map(users_list) do
    Map.new(users_list, &{&1.id, &1.email})
  end

  def key_map do
    Auth.list_keys()
    |> Map.new(&{&1.id, &1})
  end

  def format_user(nil, _user_map), do: "—"
  def format_user("", _user_map), do: "—"

  def format_user(user_id, user_map) do
    Map.get(user_map, user_id) || String.slice(to_string(user_id), 0, 8)
  end

  attr :log, :map, required: true
  attr :user_map, :map, required: true
  attr :key_map, :map, required: true
  attr :org_id, :string, default: nil

  def log_user_link(assigns) do
    key =
      if is_nil(assigns.org_id),
        do: Map.get(assigns.key_map, assigns.log[:api_key_id], %{}),
        else: %{}

    user_id = if assigns.log[:user_id] in [nil, ""], do: key[:user_id], else: assigns.log.user_id

    assigns =
      assign(assigns,
        user_id: user_id,
        email: Map.get(assigns.user_map, user_id),
        fallback: format_log_user(assigns.log, assigns.user_map, assigns.key_map, assigns.org_id)
      )

    ~H"""
    <WaarnWeb.ReportComponents.user_link user_id={@user_id} email={@email} fallback={@fallback} />
    """
  end

  def format_log_user(log, user_map, keys_by_id \\ %{}) when is_map(log) do
    case Map.get(log, :user_id) do
      val when is_binary(val) and val != "" ->
        format_user(val, user_map)

      _ ->
        case Map.get(keys_by_id, Map.get(log, :api_key_id)) do
          %{user_id: uid} when is_binary(uid) and uid != "" -> format_user(uid, user_map)
          %{key_prefix: prefix} when is_binary(prefix) and prefix != "" -> prefix
          _ -> "—"
        end
    end
  end

  def format_log_user(log, user_map, key_map, nil), do: format_log_user(log, user_map, key_map)

  def format_log_user(log, user_map, _key_map, _org_id),
    do: Map.get(user_map, log[:user_id], "—")

  def format_agent_harness(%{agent_harness: harness, agent_version: version})
      when is_binary(harness) and is_binary(version),
      do: "#{harness} #{version}"

  def format_agent_harness(%{agent_harness: harness}) when is_binary(harness), do: harness
  def format_agent_harness(_), do: "—"

  def format_timestamp(%DateTime{} = dt) do
    Calendar.strftime(dt, "%Y-%m-%d %H:%M:%S")
  end

  def format_timestamp(%NaiveDateTime{} = ndt) do
    Calendar.strftime(ndt, "%Y-%m-%d %H:%M:%S")
  end

  def format_timestamp(_), do: "—"

  def page_bounds(%{total_count: 0}), do: {0, 0}

  def page_bounds(%{total_count: total, page: page, per_page: per_page}) do
    start_idx = (page - 1) * per_page + 1
    end_idx = min(page * per_page, total)
    {start_idx, end_idx}
  end

  attr :filters, :map, required: true
  attr :users, :list, required: true
  attr :global, :boolean, default: true

  def filter_bar(assigns) do
    ~H"""
    <section class="card filter-card">
      <form id="spend-filter-form" phx-change="filter" phx-submit="filter" class="filter-bar">
        <div class="filter-field">
          <label>User</label>
          <select name="user">
            <option value="" selected={@filters.user == ""}>All users</option>
            <option value="unassigned" selected={@filters.user == "unassigned"}>
              <%= if @global, do: "waarn system", else: "Unassigned" %>
            </option>
            <%= for u <- @users do %>
              <option value={u.id} selected={@filters.user == u.id}><%= u.email %></option>
            <% end %>
          </select>
          <WaarnWeb.ReportComponents.user_link
            :for={user <- @users}
            :if={@filters.user == user.id}
            user_id={user.id}
            email={user.email}
          />
        </div>

        <div class="filter-field">
          <label>Model</label>
          <input
            name="model"
            value={@filters.model}
            placeholder="Filter by model..."
            phx-debounce="250"
          />
        </div>

        <div class="filter-field">
          <label>Date Range</label>
          <select name="range">
            <option value="24h" selected={@filters.range == "24h"}>Last 24 hours</option>
            <option value="7d" selected={@filters.range == "7d"}>Last 7 days</option>
            <option value="30d" selected={@filters.range == "30d"}>Last 30 days</option>
            <option value="mtd" selected={@filters.range == "mtd"}>MTD (Month to date)</option>
            <option value="all" selected={@filters.range == "all"}>All time</option>
            <option value="custom" selected={@filters.range == "custom"}>Custom</option>
          </select>
        </div>

        <div class="filter-field">
          <label>From (UTC)</label>
          <input type="date" name="from" value={@filters.from} />
        </div>

        <div class="filter-field">
          <label>To (UTC)</label>
          <input type="date" name="to" value={@filters.to} />
        </div>

        <div class="filter-actions">
          <%= if active?(@filters) do %>
            <button type="button" phx-click="reset_filters" class="btn">Reset</button>
          <% end %>
        </div>
      </form>
    </section>
    """
  end

  def toggle_error(socket, id) do
    if Enum.any?(socket.assigns.entries, &(&1.id == id and &1.status == "error")) do
      expanded = socket.assigns.expanded_errors

      toggled =
        if MapSet.member?(expanded, id),
          do: MapSet.delete(expanded, id),
          else: MapSet.put(expanded, id)

      assign(socket, expanded_errors: toggled)
    else
      socket
    end
  end

  def retain_visible_errors(socket) do
    visible_ids = MapSet.new(socket.assigns.entries, & &1.id)

    assign(socket,
      expanded_errors: MapSet.intersection(socket.assigns.expanded_errors, visible_ids)
    )
  end

  attr :log, :map, required: true
  attr :expanded, :boolean, required: true

  def status_cell(assigns) do
    ~H"""
    <%= if @log.status == "error" do %>
      <button
        type="button"
        class="error-toggle"
        phx-click="toggle_error"
        phx-value-id={@log.id}
        aria-expanded={to_string(@expanded)}
        aria-controls={"error-detail-#{@log.id}"}
        aria-label={if @expanded, do: "Hide error details", else: "Show error details"}
        title={if @expanded, do: "Hide error details", else: "Show error details"}
      >
        <span class="pill pill-error">error</span>
        <span class="error-chevron" aria-hidden="true"><%= if @expanded, do: "▾", else: "▸" %></span>
      </button>
    <% else %>
      <span class={"pill pill-#{@log.status}"}><%= @log.status %></span>
    <% end %>
    """
  end

  attr :log, :map, required: true
  attr :expanded, :boolean, required: true
  attr :colspan, :integer, required: true

  def error_detail_row(assigns) do
    ~H"""
    <tr :if={@log.status == "error"} id={"error-detail-#{@log.id}"} class="error-detail-row" hidden={!@expanded}>
      <td colspan={@colspan}>
        <strong>Error details</strong>
        <pre><%= @log[:error_detail] || "No error details available for this request." %></pre>
      </td>
    </tr>
    """
  end

  attr :page, :integer, required: true
  attr :total_pages, :integer, required: true
  attr :total_count, :integer, required: true
  attr :per_page, :integer, required: true

  def pagination_bar(assigns) do
    {start_idx, end_idx} =
      page_bounds(%{
        total_count: assigns.total_count,
        page: assigns.page,
        per_page: assigns.per_page
      })

    assigns =
      assigns
      |> assign(start_idx: start_idx, end_idx: end_idx, per_page_options: @per_page_options)

    ~H"""
    <div class="pagination-bar">
      <div class="muted">
        <%= if @total_count == 0 do %>
          Showing 0 results
        <% else %>
          Showing <%= @start_idx %>–<%= @end_idx %> of <%= @total_count %>
        <% end %>
      </div>

      <div class="pagination-controls">
        <form id="spend-per-page-form" phx-change="per_page" class="per-page-form">
          <label class="muted">Per page</label>
          <select name="per_page">
            <%= for opt <- @per_page_options do %>
              <option value={opt} selected={@per_page == opt}><%= opt %></option>
            <% end %>
          </select>
        </form>

        <button
          type="button"
          phx-click="page"
          phx-value-page={max(@page - 1, 1)}
          disabled={@page <= 1}
          class="btn btn-sm"
        >
          Prev
        </button>

        <span class="muted mono">Page <%= @page %> / <%= @total_pages %></span>

        <button
          type="button"
          phx-click="page"
          phx-value-page={min(@page + 1, @total_pages)}
          disabled={@page >= @total_pages}
          class="btn btn-sm"
        >
          Next
        </button>
      </div>
    </div>
    """
  end

  defp resolve_range("all", _from, _to, _now), do: {nil, nil}
  defp resolve_range("24h", _from, _to, now), do: {DateTime.add(now, -24 * 3600, :second), nil}
  defp resolve_range("7d", _from, _to, now), do: {DateTime.add(now, -7 * 86_400, :second), nil}
  defp resolve_range("30d", _from, _to, now), do: {DateTime.add(now, -30 * 86_400, :second), nil}

  defp resolve_range("mtd", _from, _to, now) do
    start = now |> DateTime.to_date() |> Date.beginning_of_month()
    {DateTime.new!(start, ~T[00:00:00.000000], "Etc/UTC"), now}
  end

  defp resolve_range("custom", from_str, to_str, _now) do
    from_dt =
      case Date.from_iso8601(from_str) do
        {:ok, date} -> DateTime.new!(date, ~T[00:00:00.000000], "Etc/UTC")
        _ -> nil
      end

    to_dt =
      case Date.from_iso8601(to_str) do
        {:ok, date} -> DateTime.new!(date, ~T[23:59:59.999999], "Etc/UTC")
        _ -> nil
      end

    {from_dt, to_dt}
  end

  defp normalize_date_input(""), do: ""

  defp normalize_date_input(str) do
    case Date.from_iso8601(str) do
      {:ok, date} -> Date.to_iso8601(date)
      _ -> ""
    end
  end

  defp parse_page(val) when is_integer(val) and val > 0, do: val

  defp parse_page(val) when is_binary(val) do
    case Integer.parse(String.trim(val)) do
      {n, ""} when n > 0 -> n
      _ -> 1
    end
  end

  defp parse_page(_), do: 1

  defp parse_per_page(val) when val in @per_page_options, do: val

  defp parse_per_page(val) when is_binary(val) do
    case Integer.parse(String.trim(val)) do
      {n, ""} when n in @per_page_options -> n
      _ -> @default_per_page
    end
  end

  defp parse_per_page(_), do: @default_per_page

  defp maybe_put(map, _key, val, default) when val == default, do: map
  defp maybe_put(map, key, val, _default), do: Map.put(map, key, val)
end
