defmodule WarnWeb.KeysLive do
  use Phoenix.LiveView

  alias Warn.{Auth, Budget}

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(active_tab: :keys, generated_key: nil)
     |> reload()}
  end

  @impl true
  def handle_event("generate", params, socket) do
    allowed =
      params["allowed_models"]
      |> to_string()
      |> String.split(",", trim: true)
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))

    attrs = %{
      "organization_id" => blank_to_nil(params["organization_id"]),
      "team_id" => blank_to_nil(params["team_id"]),
      "user_id" => blank_to_nil(params["user_id"]),
      "allowed_models" => allowed,
      "max_budget_usd" => blank_to_nil(params["max_budget_usd"]),
      "rpm_limit" => blank_to_nil(params["rpm_limit"]),
      "tpm_limit" => blank_to_nil(params["tpm_limit"])
    }

    {:ok, created} = Auth.generate_key(attrs)

    {:noreply,
     socket
     |> assign(generated_key: created.key)
     |> reload()}
  end

  @impl true
  def handle_event("revoke", %{"id" => id}, socket) do
    _ = Auth.delete_key(id)
    {:noreply, reload(socket)}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="page">
      <div class="page-header">
        <h1>Virtual Keys</h1>
        <span class="muted"><%= length(@keys) %> active</span>
      </div>

      <%= if @generated_key do %>
        <div class="card">
          <strong>New Virtual Key (copy now — shown once):</strong>
          <div class="mono" style="margin-top: 0.4rem; word-break: break-all;"><%= @generated_key %></div>
        </div>
      <% end %>

      <section class="card">
        <h2>Generate Virtual Key</h2>
        <form phx-submit="generate">
          <div class="form-grid">
            <div>
              <label>Allowed Models (comma-separated, blank = all)</label>
              <input name="allowed_models" placeholder="gpt-4o-mini, gemini-2.5-flash" />
            </div>
            <div>
              <label>Max Budget (USD)</label>
              <input name="max_budget_usd" type="number" step="0.01" placeholder="10.00" />
            </div>
            <div>
              <label>RPM Limit</label>
              <input name="rpm_limit" type="number" placeholder="60" />
            </div>
            <div>
              <label>TPM Limit</label>
              <input name="tpm_limit" type="number" placeholder="100000" />
            </div>
            <div>
              <label>Team</label>
              <select name="team_id">
                <option value="">None</option>
                <%= for team <- @teams do %>
                  <option value={team.id}><%= team.name %></option>
                <% end %>
              </select>
            </div>
            <div>
              <label>Organization</label>
              <select name="organization_id">
                <option value="">None</option>
                <%= for org <- @orgs do %>
                  <option value={org.id}><%= org.name %></option>
                <% end %>
              </select>
            </div>
          </div>
          <button type="submit" class="btn btn-primary">Generate Key</button>
        </form>
      </section>

      <section class="card">
        <h2>Active Keys</h2>
        <%= if @keys == [] do %>
          <p class="muted">No virtual keys generated yet.</p>
        <% else %>
          <table>
            <thead>
              <tr>
                <th>Prefix</th>
                <th>Allowed Models</th>
                <th>Spend / Budget</th>
                <th>RPM / TPM</th>
                <th>Actions</th>
              </tr>
            </thead>
            <tbody>
              <%= for key <- @keys do %>
                <tr>
                  <td class="mono"><%= key.key_prefix %>...</td>
                  <td class="mono"><%= format_models(key.allowed_models) %></td>
                  <td class="mono">$<%= format_usd(Budget.current_spend({:key, key.id})) %> / <%= format_cap(key.max_budget_usd) %></td>
                  <td class="mono"><%= key.rpm_limit || "∞" %> / <%= key.tpm_limit || "∞" %></td>
                  <td>
                    <button phx-click="revoke" phx-value-id={key.id} class="btn">Revoke</button>
                  </td>
                </tr>
              <% end %>
            </tbody>
          </table>
        <% end %>
      </section>
    </div>
    """
  end

  defp reload(socket) do
    assign(socket,
      keys: Auth.list_keys(),
      orgs: Auth.list_organizations(),
      teams: Auth.list_teams()
    )
  end

  defp blank_to_nil(nil), do: nil
  defp blank_to_nil(""), do: nil
  defp blank_to_nil(val), do: val

  defp format_models([]), do: "*"
  defp format_models(list), do: Enum.join(list, ", ")

  defp format_usd(val), do: :erlang.float_to_binary(val * 1.0, decimals: 6)
  defp format_cap(nil), do: "∞"
  defp format_cap(cap), do: "$" <> :erlang.float_to_binary(cap * 1.0, decimals: 2)
end
