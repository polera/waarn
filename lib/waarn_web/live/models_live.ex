defmodule WaarnWeb.ModelsLive do
  use Phoenix.LiveView

  require Logger

  alias Waarn.{Config, Credentials}
  alias Waarn.Router.DeploymentTracker

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(
       active_tab: :models,
       editing_deployment: nil,
       notice: nil,
       playground_output: nil,
       playground_meta: nil,
       playground_error: nil
     )
     |> reload()}
  end

  @impl true
  def handle_event("save_deployment", params, socket) do
    model_name = String.trim(params["model_name"] || "")
    model = String.trim(params["model"] || "")

    if model_name != "" and model != "" do
      attrs = Map.put(params, "id", params["record_id"])

      case Config.upsert_deployment(attrs) do
        {:ok, dep} ->
          action = if socket.assigns.editing_deployment, do: "updated", else: "created"

          {:noreply,
           socket
           |> assign(editing_deployment: nil, notice: "Deployment #{dep.model_name} #{action}")
           |> reload()}

        {:error, reason} ->
          {:noreply, assign(socket, notice: format_deployment_error(reason))}
      end
    else
      {:noreply, assign(socket, notice: "Model alias and upstream model are required")}
    end
  end

  @impl true
  def handle_event("edit_deployment", %{"id" => id}, socket) do
    case Config.get_deployment(id) do
      {:ok, dep} ->
        {:noreply, assign(socket, editing_deployment: dep, notice: nil)}

      {:error, :not_found} ->
        {:noreply,
         socket |> assign(editing_deployment: nil, notice: "Deployment not found") |> reload()}
    end
  end

  @impl true
  def handle_event("cancel_edit_deployment", _params, socket) do
    {:noreply, assign(socket, editing_deployment: nil)}
  end

  @impl true
  def handle_event("delete_deployment", %{"id" => id}, socket) do
    _ = Config.delete_deployment(id)

    editing =
      if socket.assigns.editing_deployment && socket.assigns.editing_deployment.id == id,
        do: nil,
        else: socket.assigns.editing_deployment

    {:noreply,
     socket
     |> assign(editing_deployment: editing, notice: "Deployment deleted")
     |> reload()}
  end

  @impl true
  def handle_event("save_router_settings", params, socket) do
    fallbacks = parse_fallbacks_text(params["fallbacks"] || "")

    case Config.put_router_settings(%{
           routing_strategy: params["routing_strategy"],
           num_retries: params["num_retries"],
           failure_threshold: params["failure_threshold"],
           cooldown_time_ms: params["cooldown_time_ms"],
           fallbacks: fallbacks
         }) do
      :ok ->
        {:noreply, socket |> assign(notice: "Router settings updated") |> reload()}

      {:error, :persistence_failed} ->
        {:noreply, assign(socket, notice: "Could not save router settings")}
    end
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

    case Waarn.Router.chat_completion(params) do
      {:ok, resp} ->
        content = get_in(resp, ["choices", Access.at(0), "message", "content"]) || inspect(resp)
        meta = Waarn.Router.last_classifier_meta()

        {:noreply,
         assign(socket,
           playground_output: content,
           playground_meta: meta,
           playground_error: nil
         )
         |> reload()}

      {:error, reason} ->
        Logger.warning("playground request failed: #{inspect(reason)}")

        {:noreply,
         assign(socket,
           playground_output: nil,
           playground_meta: nil,
           playground_error: format_playground_error(reason)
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

      <%= if @notice do %>
        <div class="notice"><%= @notice %></div>
      <% end %>

      <section class="card">
        <h2>
          <%= if @editing_deployment,
            do: "Edit Deployment (#{@editing_deployment.model_name})",
            else: "New Deployment" %>
        </h2>
        <form
          id={if @editing_deployment, do: "dep-form-#{@editing_deployment.id}", else: "dep-form-new"}
          phx-submit="save_deployment"
        >
          <%= if @editing_deployment do %>
            <input type="hidden" name="record_id" value={@editing_deployment.id} />
          <% end %>
          <div class="form-grid">
            <div>
              <label>Model Alias</label>
              <input
                name="model_name"
                required
                value={@editing_deployment && @editing_deployment.model_name}
                placeholder="gpt-4o-mini"
              />
            </div>
            <div>
              <label>Provider</label>
              <select name="provider">
                <%= for provider <- ["openai", "anthropic", "vertex", "bedrock", "openrouter"] do %>
                  <option
                    value={provider}
                    selected={@editing_deployment && to_string(@editing_deployment.provider) == provider}
                  >
                    <%= provider %>
                  </option>
                <% end %>
              </select>
            </div>
            <div>
              <label>Upstream Model</label>
              <input
                name="model"
                required
                value={@editing_deployment && @editing_deployment.model}
                placeholder="gpt-4o-mini"
              />
            </div>
            <div>
              <label>Credential Name</label>
              <input
                name="credential_name"
                list="credential-names"
                value={@editing_deployment && Map.get(@editing_deployment, :credential_name)}
                placeholder="openai-default"
              />
              <datalist id="credential-names">
                <%= for cred <- @credentials do %>
                  <option value={cred.name} />
                <% end %>
              </datalist>
            </div>
            <div>
              <label>API Base</label>
              <input
                name="api_base"
                value={@editing_deployment && Map.get(@editing_deployment, :api_base)}
                placeholder="https://api.openai.com/v1"
              />
            </div>
            <div>
              <label>Priority</label>
              <input
                name="priority"
                type="number"
                value={(@editing_deployment && @editing_deployment.priority) || 0}
              />
            </div>
            <div>
              <label>Weight</label>
              <input
                name="weight"
                type="number"
                value={(@editing_deployment && @editing_deployment.weight) || 1}
              />
            </div>
            <div>
              <label>Region / Project ID</label>
              <input
                name="region"
                value={@editing_deployment && Map.get(@editing_deployment, :region)}
                placeholder="us-east-1"
              />
            </div>
          </div>
          <div class="form-actions">
            <button type="submit" class="btn btn-primary">
              <%= if @editing_deployment, do: "Save Deployment", else: "Add Deployment" %>
            </button>
            <%= if @editing_deployment do %>
              <button type="button" phx-click="cancel_edit_deployment" class="btn">Cancel</button>
            <% end %>
          </div>
        </form>
      </section>

      <section class="card">
        <h2>Deployments (<%= length(@deployments) %>)</h2>
        <%= if @deployments == [] do %>
          <p class="muted">No model deployments configured yet.</p>
        <% else %>
          <div class="table-wrap">
            <table>
              <thead>
                <tr>
                  <th>Model Alias</th>
                  <th>Provider</th>
                  <th>Upstream Model</th>
                  <th>Credential</th>
                  <th>Priority / Weight</th>
                  <th title="Exponentially weighted moving average of successful request latency. Recent requests have more influence; 0 ms means no latency has been recorded.">EWMA Latency</th>
                  <th>Health</th>
                  <th class="col-actions">Actions</th>
                </tr>
              </thead>
              <tbody>
                <%= for dep <- @deployments do %>
                  <tr>
                    <td class="mono"><%= dep.model_name %></td>
                    <td><%= dep.provider %></td>
                    <td class="mono"><%= dep.model %></td>
                    <td class="mono"><%= Map.get(dep, :credential_name) || "—" %></td>
                    <td class="mono"><%= dep.priority %> / <%= dep.weight %></td>
                    <td class="mono"><%= Float.round(dep.latency_ms, 1) %>ms</td>
                    <td>
                      <%= if dep.in_cooldown do %>
                        <span class="pill pill-error">cooldown</span>
                      <% else %>
                        <span class="pill pill-ok">healthy</span>
                      <% end %>
                    </td>
                    <td class="col-actions">
                      <div class="actions">
                        <button phx-click="edit_deployment" phx-value-id={dep.id} class="btn btn-sm">Edit</button>
                        <button phx-click="clear_cooldown" phx-value-id={dep.id} class="btn btn-sm">Reset</button>
                        <button phx-click="delete_deployment" phx-value-id={dep.id} class="btn btn-sm btn-danger">Delete</button>
                      </div>
                    </td>
                  </tr>
                <% end %>
              </tbody>
            </table>
          </div>
        <% end %>
      </section>

      <section class="card">
        <h2>Routing Settings</h2>
        <form phx-submit="save_router_settings">
          <div class="form-grid">
            <div>
              <label>Strategy</label>
              <select name="routing_strategy">
                <%= for strategy <- ["round_robin", "weighted", "least_latency"] do %>
                  <option
                    value={strategy}
                    selected={to_string(@router_settings.routing_strategy) == strategy}
                  >
                    <%= strategy %>
                  </option>
                <% end %>
              </select>
            </div>
            <div>
              <label>Retries</label>
              <input name="num_retries" type="number" min="0" value={@router_settings.num_retries} />
            </div>
            <div>
              <label>Failure Threshold</label>
              <input
                name="failure_threshold"
                type="number"
                min="1"
                value={@router_settings.failure_threshold}
              />
            </div>
            <div>
              <label>Cooldown (ms)</label>
              <input
                name="cooldown_time_ms"
                type="number"
                min="1000"
                step="1000"
                value={@router_settings.cooldown_time_ms}
              />
            </div>
          </div>
          <label>Fallbacks (one per line: model: fallback1, fallback2)</label>
          <textarea name="fallbacks" rows="3" placeholder="gpt-4o-mini: gemini-2.5-flash, claude-sonnet"><%= format_fallbacks_text(@router_settings.fallbacks) %></textarea>
          <div class="form-actions">
            <button type="submit" class="btn btn-primary">Save Routing Settings</button>
          </div>
        </form>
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
          <div class="form-actions">
            <button type="submit" class="btn btn-primary">Send Prompt</button>
          </div>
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
      credentials: Credentials.list_credentials(),
      router_settings: Config.router_settings()
    )
  end

  defp format_deployment_error(:unsupported_provider), do: "Unsupported provider"
  defp format_deployment_error(:insecure_upstream_scheme), do: "API base must use https://"
  defp format_deployment_error(:blocked_upstream_host), do: "API base host is not permitted"
  defp format_deployment_error(:invalid_upstream_url), do: "Invalid API base URL"
  defp format_deployment_error(_), do: "Unable to save deployment"

  defp format_playground_error(:model_not_found), do: "Model not found"
  defp format_playground_error({:guardrail_blocked, msg}), do: msg
  defp format_playground_error({:upstream_error, status, _}), do: "Upstream error (#{status})"
  defp format_playground_error(_), do: "Request failed; check server logs for details"

  defp parse_fallbacks_text(text) do
    text
    |> to_string()
    |> String.split("\n", trim: true)
    |> Enum.reduce(%{}, fn line, acc ->
      case String.split(line, ":", parts: 2) do
        [source, targets] ->
          key = String.trim(source)

          list =
            targets
            |> String.split(",", trim: true)
            |> Enum.map(&String.trim/1)
            |> Enum.reject(&(&1 == ""))

          if key != "" and list != [], do: Map.put(acc, key, list), else: acc

        _ ->
          acc
      end
    end)
  end

  defp format_fallbacks_text(fallbacks) when is_map(fallbacks) do
    fallbacks
    |> Enum.sort_by(fn {k, _} -> k end)
    |> Enum.map_join("\n", fn {k, v} -> "#{k}: #{Enum.join(List.wrap(v), ", ")}" end)
  end

  defp format_fallbacks_text(_), do: ""
end
