defmodule WaarnWeb.KeysLive do
  use Phoenix.LiveView

  alias Waarn.{Auth, Budget}

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(active_tab: :keys, generated_key: nil, editing_key: nil, notice: nil)
     |> reload()}
  end

  @impl true
  def handle_event("generate", params, socket) do
    case Auth.generate_key(normalize_key_params(params)) do
      {:ok, created} ->
        {:noreply,
         socket
         |> assign(generated_key: created.key, notice: nil)
         |> reload()}

      {:error, reason} ->
        {:noreply, assign(socket, notice: format_error(reason))}
    end
  end

  @impl true
  def handle_event("edit_key", %{"id" => id}, socket) do
    case Auth.get_key_info(id) do
      {:ok, record} ->
        {:noreply, assign(socket, editing_key: record, generated_key: nil, notice: nil)}

      {:error, :not_found} ->
        {:noreply, socket |> assign(editing_key: nil, notice: "Key not found") |> reload()}
    end
  end

  @impl true
  def handle_event("cancel_edit_key", _params, socket) do
    {:noreply, assign(socket, editing_key: nil)}
  end

  @impl true
  def handle_event("update_key", %{"record_id" => id} = params, socket) do
    case Auth.update_key(id, normalize_key_params(params)) do
      {:ok, updated} ->
        {:noreply,
         socket
         |> assign(editing_key: nil, notice: "Key #{updated.key_prefix}... updated")
         |> reload()}

      {:error, :not_found} ->
        {:noreply, socket |> assign(editing_key: nil, notice: "Key not found") |> reload()}

      {:error, reason} ->
        {:noreply, assign(socket, notice: format_error(reason))}
    end
  end

  @impl true
  def handle_event("revoke", %{"id" => id}, socket) do
    _ = Auth.delete_key(id)

    editing_key =
      if socket.assigns.editing_key && socket.assigns.editing_key.id == id,
        do: nil,
        else: socket.assigns.editing_key

    {:noreply,
     socket
     |> assign(editing_key: editing_key, notice: "Virtual key revoked")
     |> reload()}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="page">
      <div class="page-header">
        <h1>Virtual Keys</h1>
        <span class="muted"><%= length(@keys) %> active</span>
      </div>

      <%= if @notice do %>
        <div class="notice"><%= @notice %></div>
      <% end %>

      <%= if @generated_key do %>
        <div class="card">
          <strong>New Virtual Key (copy now — shown once):</strong>
          <div class="mono" style="margin-top: 0.4rem; word-break: break-all;"><%= @generated_key %></div>
        </div>
      <% end %>

      <section class="card">
        <h2>
          <%= if @editing_key,
            do: "Edit Virtual Key (#{@editing_key.key_prefix}...)",
            else: "Generate Virtual Key" %>
        </h2>
        <form
          id={if @editing_key, do: "key-form-#{@editing_key.id}", else: "key-form-new"}
          phx-submit={if @editing_key, do: "update_key", else: "generate"}
        >
          <%= if @editing_key do %>
            <input type="hidden" name="record_id" value={@editing_key.id} />
          <% end %>
          <div class="form-grid">
            <div>
              <label>Allowed Models</label>
              <input
                name="allowed_models"
                value={@editing_key && Enum.join(@editing_key.allowed_models || [], ", ")}
                placeholder="gpt-4o-mini, gemini-2.5-flash"
              />
            </div>
            <div>
              <label>Max Budget (USD)</label>
              <input
                name="max_budget_usd"
                type="number"
                step="0.01"
                value={@editing_key && @editing_key.max_budget_usd}
                placeholder="10.00"
              />
            </div>
            <div>
              <label>RPM Limit</label>
              <input
                name="rpm_limit"
                type="number"
                value={@editing_key && @editing_key.rpm_limit}
                placeholder="60"
              />
            </div>
            <div>
              <label>TPM Limit</label>
              <input
                name="tpm_limit"
                type="number"
                value={@editing_key && @editing_key.tpm_limit}
                placeholder="100000"
              />
            </div>
            <div>
              <label>Organization</label>
              <select name="organization_id">
                <option value="" selected={is_nil(@editing_key && @editing_key.organization_id)}>None</option>
                <%= for org <- @orgs do %>
                  <option value={org.id} selected={@editing_key && @editing_key.organization_id == org.id}>
                    <%= org.name %>
                  </option>
                <% end %>
              </select>
            </div>
            <div>
              <label>Team</label>
              <select name="team_id">
                <option value="" selected={is_nil(@editing_key && @editing_key.team_id)}>None</option>
                <%= for team <- @teams do %>
                  <option value={team.id} selected={@editing_key && @editing_key.team_id == team.id}>
                    <%= team.name %>
                  </option>
                <% end %>
              </select>
            </div>
            <div>
              <label>User</label>
              <select name="user_id">
                <option value="" selected={is_nil(@editing_key && @editing_key.user_id)}>None</option>
                <%= for user <- @users do %>
                  <option value={user.id} selected={@editing_key && @editing_key.user_id == user.id}>
                    <%= user.email %>
                  </option>
                <% end %>
              </select>
              <WaarnWeb.ReportComponents.user_link
                :if={@editing_key && Map.has_key?(@user_emails, @editing_key.user_id)}
                user_id={@editing_key.user_id}
                email={@user_emails[@editing_key.user_id]}
              />
            </div>
            <div>
              <label>Expires At (ISO-8601 UTC)</label>
              <input
                name="expires_at"
                value={@editing_key && format_iso(@editing_key.expires_at)}
                placeholder="2027-01-01T00:00:00Z"
              />
            </div>
          </div>
          <div class="form-actions">
            <button type="submit" class="btn btn-primary">
              <%= if @editing_key, do: "Save Key", else: "Generate Key" %>
            </button>
            <%= if @editing_key do %>
              <button type="button" phx-click="cancel_edit_key" class="btn">Cancel</button>
            <% end %>
          </div>
        </form>
      </section>

      <section class="card">
        <h2>Active Keys</h2>
        <%= if @keys == [] do %>
          <p class="muted">No virtual keys generated yet.</p>
        <% else %>
          <div class="table-wrap">
            <table>
              <thead>
                <tr>
                  <th>Prefix</th>
                  <th>Scope</th>
                  <th>Allowed Models</th>
                  <th>Spend / Budget</th>
                  <th>RPM / TPM</th>
                  <th class="col-actions">Actions</th>
                </tr>
              </thead>
              <tbody>
                <%= for key <- @keys do %>
                  <tr>
                    <td class="mono"><%= key.key_prefix %>...</td>
                    <td>
                      <.key_scope key={key} org_names={@org_names} team_names={@team_names} user_emails={@user_emails} />
                    </td>
                    <td class="mono"><%= format_models(key.allowed_models) %></td>
                    <td class="mono">$<%= format_usd(Budget.current_spend({:key, key.id})) %> / <%= format_cap(key.max_budget_usd) %></td>
                    <td class="mono"><%= key.rpm_limit || "∞" %> / <%= key.tpm_limit || "∞" %></td>
                    <td class="col-actions">
                      <div class="actions">
                        <button phx-click="edit_key" phx-value-id={key.id} class="btn btn-sm">Edit</button>
                        <button phx-click="revoke" phx-value-id={key.id} class="btn btn-sm btn-danger">Revoke</button>
                      </div>
                    </td>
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

  defp reload(socket) do
    orgs = Auth.list_organizations()
    teams = Auth.list_teams()
    users = Auth.list_users()

    assign(socket,
      keys: Auth.list_keys(),
      orgs: orgs,
      teams: teams,
      users: users,
      org_names: Map.new(orgs, &{&1.id, &1.name}),
      team_names: Map.new(teams, &{&1.id, &1.name}),
      user_emails: Map.new(users, &{&1.id, &1.email})
    )
  end

  defp normalize_key_params(params) do
    allowed =
      params["allowed_models"]
      |> to_string()
      |> String.split(",", trim: true)
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))

    %{
      "organization_id" => blank_to_nil(params["organization_id"]),
      "team_id" => blank_to_nil(params["team_id"]),
      "user_id" => blank_to_nil(params["user_id"]),
      "allowed_models" => allowed,
      "max_budget_usd" => blank_to_nil(params["max_budget_usd"]),
      "rpm_limit" => blank_to_nil(params["rpm_limit"]),
      "tpm_limit" => blank_to_nil(params["tpm_limit"]),
      "expires_at" => blank_to_nil(params["expires_at"])
    }
  end

  defp blank_to_nil(nil), do: nil
  defp blank_to_nil(""), do: nil
  defp blank_to_nil(val), do: val

  defp key_scope(assigns) do
    scope =
      [
        Map.get(assigns.org_names, assigns.key.organization_id),
        Map.get(assigns.team_names, assigns.key.team_id)
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.join(" / ")

    assigns =
      assign(assigns, scope: scope, email: Map.get(assigns.user_emails, assigns.key.user_id))

    ~H"""
    <span :if={@scope != ""}>{@scope}</span>
    <span :if={@scope != "" and @email}> / </span>
    <WaarnWeb.ReportComponents.user_link :if={@email} user_id={@key.user_id} email={@email} />
    <span :if={@scope == "" and !@email}>—</span>
    """
  end

  defp format_models([]), do: "*"
  defp format_models(list), do: Enum.join(list, ", ")

  defp format_iso(nil), do: nil
  defp format_iso(%DateTime{} = dt), do: DateTime.to_iso8601(dt)

  defp format_usd(val), do: :erlang.float_to_binary(val * 1.0, decimals: 6)
  defp format_cap(nil), do: "∞"
  defp format_cap(cap), do: "$" <> :erlang.float_to_binary(cap * 1.0, decimals: 2)

  defp format_error(:invalid_budget), do: "Budget must be non-negative"
  defp format_error(:invalid_limit), do: "Rate limit must be non-negative"
  defp format_error(_), do: "Unable to save virtual key"
end
