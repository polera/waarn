defmodule WaarnWeb.RollupUsageLive do
  use Phoenix.LiveView
  use Phoenix.VerifiedRoutes, endpoint: WaarnWeb.OpsEndpoint, router: WaarnWeb.OpsRouter

  alias Waarn.{Auth, SpendLogger}
  alias WaarnWeb.{ReportComponents, SpendFilters}

  @impl true
  def mount(_params, _session, socket), do: {:ok, assign(socket, active_tab: :access)}

  @impl true
  def handle_params(%{"organization_id" => org_id} = params, _uri, socket) do
    with true <- authorized?(socket.assigns, org_id),
         %{} = org <- Auth.get_organization(org_id),
         {:ok, team} <- find_team(socket.assigns.live_action, org, params) do
      filters = params |> ReportComponents.usage_filter_params() |> SpendFilters.parse_params()
      group = if team, do: :user, else: :team

      opts = [
        scope: {:organization, org.id},
        group_by: group,
        include_by_model: true,
        include_by_agent: true
      ]

      opts = if team, do: Keyword.put(opts, :team_id, team.id), else: opts
      result = filters |> SpendFilters.to_logger_opts(opts) |> SpendLogger.query()

      {:noreply,
       assign(socket,
         org: org,
         team: team,
         filters: filters,
         report_path: report_path(org, team),
         summary: result.summary,
         by_model: result.by_model,
         by_agent:
           Enum.map(
             result.by_agent,
             &Map.update!(&1, :agent, fn name -> name || "Not reported" end)
           ),
         rows: Enum.map(result.breakdown, &describe_row(&1, org, team, filters))
       )}
    else
      _ ->
        {:noreply,
         socket |> put_flash(:error, "Usage report not found") |> push_navigate(to: ~p"/access")}
    end
  end

  @impl true
  def handle_event("filter", params, socket) do
    params = Map.put(ReportComponents.usage_filter_params(params), "_target", params["_target"])
    filters = SpendFilters.from_form_params(socket.assigns.filters, params)

    {:noreply,
     push_patch(socket, to: SpendFilters.patch_path(socket.assigns.report_path, filters))}
  end

  def handle_event("reset_filters", _params, socket),
    do: {:noreply, push_patch(socket, to: socket.assigns.report_path)}

  @impl true
  def render(assigns) do
    ~H"""
    <div class="page">
      <nav aria-label="Usage breadcrumb">
        <%= if @team do %>
          <.link navigate={SpendFilters.patch_path(report_path(@org, nil), @filters)}>
            {@org.name} usage
          </.link>
          <span aria-hidden="true"> / </span>
          <span aria-current="page">{@team.name}</span>
        <% else %>
          <.link navigate={~p"/access/organizations/#{@org.id}"}>Back to teams</.link>
        <% end %>
      </nav>
      <div class="page-header">
        <h1>{if @team, do: "Team Usage & Spend", else: "Organization Usage & Spend"}</h1>
        <span class="muted">{if @team, do: @team.name, else: @org.name}</span>
        <.link :if={@team} navigate={~p"/access/organizations/#{@org.id}/teams/#{@team.id}"} class="btn btn-sm">
          Back to users
        </.link>
      </div>

      <ReportComponents.usage_filters id="rollup-usage" filters={@filters} />

      <section class="card">
        <h2>{if @team, do: "Usage by User", else: "Usage by Team"}</h2>
        <ReportComponents.csv_download :if={@rows != []} table_id="usage-rollup" label={if @team, do: "user rollup", else: "team rollup"} />
        <p :if={@rows == []} class="muted">No usage recorded for the selected filters.</p>
        <ReportComponents.bar_chart title={if @team, do: "Spend by user (USD)", else: "Spend by team (USD)"} rows={@rows} label_key={:label} metric={:spend} />
        <div :if={@rows != []} class="table-wrap">
          <table id="usage-rollup">
            <thead>
              <tr>
                <th scope="col">{if @team, do: "User", else: "Team"}</th>
                <th scope="col">Requests</th>
                <th scope="col">Tokens</th>
                <th scope="col">Spend (USD)</th>
              </tr>
            </thead>
            <tbody>
              <tr :for={row <- @rows}>
                <th scope="row">
                  <.link :if={row.path} navigate={row.path} class="user-usage-link">{row.label}</.link>
                  <span :if={!row.path}>{row.label}</span>
                </th>
                <td class="mono">{row.requests}</td>
                <td class="mono">{row.tokens}</td>
                <td class="mono" data-csv-value={row.spend}>{format_spend(row.spend)}</td>
              </tr>
            </tbody>
            <tfoot>
              <tr>
                <th scope="row">Total</th>
                <td class="mono">{@summary.total_requests}</td>
                <td class="mono">{@summary.total_tokens}</td>
                <td class="mono" data-csv-value={@summary.total_spend_usd}>{format_spend(@summary.total_spend_usd)}</td>
              </tr>
            </tfoot>
          </table>
        </div>
      </section>

      <.breakdown id="rollup-by-model" title="Spend by Model" label="Model" rows={@by_model} label_key={:model} chart_title="Spend by model (USD)" metric={:spend} />
      <.breakdown id="rollup-by-agent" title="Usage by Agent" label="Agent Harness" rows={@by_agent} label_key={:agent} chart_title="Requests by agent" metric={:requests} />
    </div>
    """
  end

  attr :id, :string, required: true
  attr :title, :string, required: true
  attr :label, :string, required: true
  attr :rows, :list, required: true
  attr :label_key, :atom, required: true
  attr :chart_title, :string, required: true
  attr :metric, :atom, required: true

  defp breakdown(assigns) do
    ~H"""
    <section class="card">
      <h2>{@title}</h2>
      <ReportComponents.csv_download :if={@rows != []} table_id={@id} label={@title} />
      <p :if={@rows == []} class="muted">No usage recorded for the selected filters.</p>
      <ReportComponents.bar_chart title={@chart_title} rows={@rows} label_key={@label_key} metric={@metric} />
      <div :if={@rows != []} class="table-wrap">
        <table id={@id}>
          <thead>
            <tr>
              <th scope="col">{@label}</th>
              <th scope="col">Requests</th>
              <th scope="col">Tokens</th>
              <th scope="col">Spend (USD)</th>
            </tr>
          </thead>
          <tbody>
            <tr :for={row <- @rows}>
              <th scope="row">{Map.fetch!(row, @label_key)}</th>
              <td class="mono">{row.requests}</td>
              <td class="mono">{row.tokens}</td>
              <td class="mono" data-csv-value={row.spend}>{format_spend(row.spend)}</td>
            </tr>
          </tbody>
        </table>
      </div>
    </section>
    """
  end

  defp authorized?(%{admin_authenticated: true}, _org_id), do: true
  defp authorized?(%{access_org_id: org_id}, org_id), do: true
  defp authorized?(_assigns, _org_id), do: false

  defp find_team(:organization, _org, _params), do: {:ok, nil}

  defp find_team(:team, org, %{"team_id" => id}) do
    case Auth.get_team(id) do
      %{organization_id: org_id} = team when org_id == org.id -> {:ok, team}
      _ -> :error
    end
  end

  defp describe_row(%{id: id} = row, org, nil, filters) do
    case Auth.get_team(id) do
      %{organization_id: org_id} = team when org_id == org.id ->
        label_row(row, team.name, SpendFilters.patch_path(report_path(org, team), filters))

      _ ->
        label_row(row, if(is_nil(id), do: "Unassigned team", else: "Former team"))
    end
  end

  defp describe_row(%{id: id} = row, _org, team, filters) do
    case Auth.get_user(id) do
      %{team_id: team_id} = user when team_id == team.id ->
        path = SpendFilters.patch_path(~p"/access/users/#{user.id}/usage", filters)
        label_row(row, user.email, path)

      _ ->
        label_row(row, if(is_nil(id), do: "Unassigned user", else: "Former user"))
    end
  end

  defp label_row(row, label, path \\ nil), do: Map.merge(row, %{label: label, path: path})

  defp report_path(org, nil), do: ~p"/access/organizations/#{org.id}/usage"
  defp report_path(org, team), do: ~p"/access/organizations/#{org.id}/teams/#{team.id}/usage"

  defp format_spend(value), do: "$" <> :erlang.float_to_binary(value * 1.0, decimals: 6)
end
