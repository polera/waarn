defmodule WaarnWeb.UserUsageLive do
  use Phoenix.LiveView

  alias Waarn.{Auth, SpendLogger}
  alias WaarnWeb.{ReportComponents, SpendFilters}

  @impl true
  def mount(_params, _session, socket) do
    {:ok, assign(socket, active_tab: :access)}
  end

  @impl true
  def handle_params(%{"user_id" => user_id} = params, _uri, socket) do
    with %{} = user <- Auth.get_user(user_id),
         true <- authorized?(socket.assigns, user) do
      filters = params |> ReportComponents.usage_filter_params() |> SpendFilters.parse_params()

      scope = if org_id = socket.assigns.access_org_id, do: {:organization, org_id}, else: :all

      result =
        %{filters | user: user.id}
        |> SpendFilters.to_logger_opts(
          include_by_model: true,
          include_by_agent: true,
          scope: scope
        )
        |> SpendLogger.query()

      {:noreply,
       assign(socket,
         user: user,
         filters: filters,
         by_model: result.by_model,
         by_agent:
           Enum.map(
             result.by_agent,
             &Map.update!(&1, :agent, fn name -> name || "Not reported" end)
           ),
         summary: result.summary,
         back_path: users_path(user),
         team_usage_path: team_usage_path(user, filters)
       )}
    else
      _ ->
        {:noreply,
         socket
         |> put_flash(:error, "User not found")
         |> push_navigate(to: fallback_path(socket.assigns.access_org_id))}
    end
  end

  @impl true
  def handle_event("filter", params, socket) do
    params = Map.put(ReportComponents.usage_filter_params(params), "_target", params["_target"])
    updated = SpendFilters.from_form_params(socket.assigns.filters, params)
    path = SpendFilters.patch_path(usage_path(socket.assigns.user), updated)
    {:noreply, push_patch(socket, to: path)}
  end

  def handle_event("reset_filters", _params, socket) do
    {:noreply, push_patch(socket, to: usage_path(socket.assigns.user))}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="page">
      <nav aria-label="Access breadcrumb">
        <.link navigate={@back_path}>Back to users</.link>
        <span :if={@team_usage_path} aria-hidden="true"> / </span>
        <.link :if={@team_usage_path} navigate={@team_usage_path}>Team usage</.link>
      </nav>
      <div class="page-header">
        <h1>User Usage &amp; Spend</h1>
        <span class="muted">{@user.email}</span>
      </div>

      <ReportComponents.usage_filters id="user-usage" filters={@filters} />

      <section class="card">
        <h2>Spend by Model</h2>
        <ReportComponents.csv_download :if={@by_model != []} table_id="user-usage-by-model" label="model breakdown" />
        <WaarnWeb.ReportComponents.bar_chart title="Spend by model (USD)" rows={@by_model} label_key={:model} metric={:spend} />
        <p :if={@by_model == []} class="muted">No usage recorded for the selected filters.</p>
        <div :if={@by_model != []} class="table-wrap">
          <table id="user-usage-by-model">
            <thead>
              <tr>
                <th scope="col">Model</th>
                <th scope="col">Requests</th>
                <th scope="col">Tokens</th>
                <th scope="col">Spend (USD)</th>
              </tr>
            </thead>
            <tbody>
              <tr :for={row <- @by_model}>
                <th scope="row" class="mono">{row.model}</th>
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

      <section class="card">
        <h2>Usage by Agent</h2>
        <ReportComponents.csv_download :if={@by_agent != []} table_id="user-usage-by-agent" label="agent breakdown" />
        <p :if={@by_agent == []} class="muted">No agent usage for the selected filters.</p>
        <WaarnWeb.ReportComponents.bar_chart title="Requests by agent" rows={@by_agent} label_key={:agent} metric={:requests} />
        <div :if={@by_agent != []} class="table-wrap">
          <table id="user-usage-by-agent">
            <thead>
              <tr>
                <th scope="col">Agent Harness</th>
                <th scope="col">Requests</th>
                <th scope="col">Tokens</th>
                <th scope="col">Spend (USD)</th>
              </tr>
            </thead>
            <tbody>
              <tr :for={row <- @by_agent}>
                <th scope="row">{row.agent}</th>
                <td class="mono">{row.requests}</td>
                <td class="mono">{row.tokens}</td>
                <td class="mono" data-csv-value={row.spend}>{format_spend(row.spend)}</td>
              </tr>
            </tbody>
          </table>
        </div>
      </section>
    </div>
    """
  end

  defp authorized?(%{admin_authenticated: true}, _user), do: true

  defp authorized?(%{access_org_id: org_id}, user) when is_binary(org_id),
    do: Auth.user_organization_id(user) == org_id

  defp authorized?(_assigns, _user), do: false

  defp usage_path(user), do: "/access/users/#{user.id}/usage"

  defp users_path(%{team_id: team_id} = user) do
    case Auth.user_organization_id(user) do
      nil -> fallback_path(nil)
      org_id -> "#{fallback_path(org_id)}/teams/#{team_id}"
    end
  end

  defp team_usage_path(user, filters) do
    if org_id = Auth.user_organization_id(user) do
      SpendFilters.patch_path("#{fallback_path(org_id)}/teams/#{user.team_id}/usage", filters)
    end
  end

  defp fallback_path(nil), do: "/access/users"
  defp fallback_path(org_id), do: "/access/organizations/#{org_id}"

  defp format_spend(value), do: "$" <> :erlang.float_to_binary(value * 1.0, decimals: 6)
end
