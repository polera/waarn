defmodule WarnWeb.ModelsLive do
  use Phoenix.LiveView

  alias Warn.Config
  alias Warn.Router.DeploymentTracker

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(
       active_tab: :models,
       playground_output: nil,
       playground_meta: nil,
       playground_error: nil
     )
     |> reload()}
  end

  @impl true
  def handle_event("clear_cooldown", %{"id" => id}, socket) do
    DeploymentTracker.clear_cooldown(id)
    {:noreply, reload(socket)}
  end

  @impl true
  def handle_event("run_playground", %{"model" => model, "prompt" => prompt}, socket) do
    params = %{
      "model" => model,
      "messages" => [%{"role" => "user", "content" => prompt}]
    }

    case Warn.Router.chat_completion(params) do
      {:ok, resp} ->
        content = get_in(resp, ["choices", Access.at(0), "message", "content"]) || inspect(resp)
        meta = Warn.Router.last_classifier_meta()

        {:noreply,
         assign(socket,
           playground_output: content,
           playground_meta: meta,
           playground_error: nil
         )
         |> reload()}

      {:error, reason} ->
        {:noreply,
         assign(socket,
           playground_output: nil,
           playground_meta: nil,
           playground_error: inspect(reason)
         )
         |> reload()}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="page">
      <div class="page-header">
        <h1>Models &amp; Routing</h1>
        <span class="muted">Strategy: <%= @router_settings.routing_strategy %> &middot; Retries: <%= @router_settings.num_retries %></span>
      </div>

      <section class="card">
        <h2>Deployments</h2>
        <table>
          <thead>
            <tr>
              <th>Model Alias</th>
              <th>Provider</th>
              <th>Upstream Model</th>
              <th>Priority / Weight</th>
              <th>EWMA Latency</th>
              <th>Health</th>
              <th>Actions</th>
            </tr>
          </thead>
          <tbody>
            <%= for dep <- @deployments do %>
              <tr>
                <td class="mono"><%= dep.model_name %></td>
                <td><%= dep.provider %></td>
                <td class="mono"><%= dep.model %></td>
                <td class="mono"><%= dep.priority %> / <%= dep.weight %></td>
                <td class="mono"><%= Float.round(dep.latency_ms, 1) %>ms</td>
                <td>
                  <%= if dep.in_cooldown do %>
                    <span class="pill pill-error">cooldown</span>
                  <% else %>
                    <span class="pill pill-ok">healthy</span>
                  <% end %>
                </td>
                <td>
                  <button phx-click="clear_cooldown" phx-value-id={dep.id} class="btn">Reset</button>
                </td>
              </tr>
            <% end %>
          </tbody>
        </table>
      </section>

      <section class="card">
        <h2>Test Playground</h2>
        <form phx-submit="run_playground">
          <label>Model</label>
          <select name="model">
            <%= for m <- @models do %>
              <option value={m.model_name}><%= m.model_name %> (<%= m.provider %>)</option>
            <% end %>
          </select>
          <label>Prompt</label>
          <textarea name="prompt" rows="3" required placeholder="Say hello"></textarea>
          <button type="submit" class="btn btn-primary">Send Prompt</button>
        </form>
        <%= if @playground_output do %>
          <div class="card" style="margin-top: 1rem;">
            <strong>Response</strong>
            <%= if @playground_meta do %>
              <div class="muted mono" style="margin: 0.25rem 0;">
                routed: <%= @playground_meta.routed_model %> &middot; label: <%= @playground_meta.label %> &middot; confidence: <%= Float.round(@playground_meta.confidence, 3) %>
              </div>
            <% end %>
            <pre class="mono" style="white-space: pre-wrap;"><%= @playground_output %></pre>
          </div>
        <% end %>
        <%= if @playground_error do %>
          <div class="alert alert-error" style="margin-top: 1rem;"><%= @playground_error %></div>
        <% end %>
      </section>
    </div>
    """
  end

  defp reload(socket) do
    deployments =
      Config.list_all_deployments()
      |> Enum.map(fn dep ->
        dep
        |> Map.put(:in_cooldown, DeploymentTracker.in_cooldown?(dep.id))
        |> Map.put(:latency_ms, DeploymentTracker.latency(dep.id))
      end)

    assign(socket,
      deployments: deployments,
      models: Config.list_models(),
      router_settings: Config.router_settings()
    )
  end
end
