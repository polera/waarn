defmodule WaarnWeb.ModelsLive do
  use Phoenix.LiveView

  require Logger

  alias Waarn.{Config, Credentials}
  alias Waarn.Router.DeploymentTracker

  @providers ~w(openai anthropic vertex bedrock openrouter)

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(
       active_tab: :models,
       editing_deployment: nil,
       adding_credential: false,
       deployment_form: deployment_form(nil),
       notice: nil,
       playground_output: nil,
       playground_meta: nil,
       playground_error: nil
     )
     |> reload()}
  end

  @impl true
  def handle_event("add_credential", _params, socket) do
    {:noreply, assign(socket, adding_credential: true, notice: nil)}
  end

  def handle_event("cancel_add_credential", _params, socket) do
    {:noreply, assign(socket, adding_credential: false, notice: nil)}
  end

  def handle_event("save_credential", %{"name" => name, "provider" => provider} = params, socket) do
    name = String.trim(name)

    result =
      cond do
        name == "" -> {:error, :blank_name}
        provider not in @providers -> {:error, :unsupported_provider}
        match?({:ok, _}, Credentials.get_credential(name)) -> {:error, :already_exists}
        true -> Credentials.put_credential(name, provider, params)
      end

    case result do
      {:ok, _} ->
        {:noreply,
         socket
         |> assign(
           adding_credential: false,
           deployment_form: Map.put(socket.assigns.deployment_form, "credential_name", name),
           notice: "Credential #{name} saved"
         )
         |> reload()}

      {:error, reason} ->
        {:noreply, assign(socket, notice: format_credential_error(reason))}
    end
  end

  def handle_event("change_deployment", params, socket) do
    draft = socket.assigns.deployment_form
    updated = Map.merge(draft, Map.take(params, Map.keys(draft)))

    updated =
      if ambient_identity_enabled?(updated["provider"]) do
        updated
      else
        Map.put(updated, "use_ambient_identity", "false")
      end

    adding_credential =
      if ambient_identity?(updated), do: false, else: socket.assigns.adding_credential

    {:noreply, assign(socket, deployment_form: updated, adding_credential: adding_credential)}
  end

  def handle_event("save_deployment", params, socket) do
    model_name = String.trim(params["model_name"] || "")
    model = String.trim(params["model"] || "")

    updated_draft =
      Map.merge(
        socket.assigns.deployment_form,
        Map.take(params, Map.keys(socket.assigns.deployment_form))
      )

    ambient? = ambient_identity?(updated_draft)

    params =
      if ambient? do
        params
        |> Map.put("credential_name", "")
        |> Map.put("api_base", "")
      else
        params
      end

    socket = assign(socket, deployment_form: updated_draft)

    cond do
      model_name == "" or model == "" ->
        {:noreply, assign(socket, notice: "Model alias and upstream model are required")}

      not ambient? and
          not valid_credential?(params["credential_name"], socket.assigns.editing_deployment) ->
        previous = socket.assigns.editing_deployment

        draft =
          Map.put(
            socket.assigns.deployment_form,
            "credential_name",
            previous && previous[:credential_name]
          )

        {:noreply,
         socket
         |> assign(deployment_form: draft, notice: "Select an existing credential")
         |> reload()}

      true ->
        attrs = Map.put(params, "id", params["record_id"])

        case Config.upsert_deployment(attrs) do
          {:ok, dep} ->
            action = if socket.assigns.editing_deployment, do: "updated", else: "created"

            {:noreply,
             socket
             |> reset_deployment_form()
             |> assign(notice: "Deployment #{dep.model_name} #{action}")
             |> reload()}

          {:error, reason} ->
            {:noreply, assign(socket, notice: format_deployment_error(reason))}
        end
    end
  end

  @impl true
  def handle_event("edit_deployment", %{"id" => id}, socket) do
    case Config.get_deployment(id) do
      {:ok, dep} ->
        {:noreply,
         assign(socket,
           editing_deployment: dep,
           adding_credential: false,
           deployment_form: deployment_form(dep),
           notice: nil
         )}

      {:error, :not_found} ->
        {:noreply,
         socket |> reset_deployment_form() |> assign(notice: "Deployment not found") |> reload()}
    end
  end

  @impl true
  def handle_event("cancel_edit_deployment", _params, socket) do
    {:noreply, reset_deployment_form(socket)}
  end

  @impl true
  def handle_event("delete_deployment", %{"id" => id}, socket) do
    _ = Config.delete_deployment(id)

    socket =
      if socket.assigns.editing_deployment && socket.assigns.editing_deployment.id == id,
        do: reset_deployment_form(socket),
        else: socket

    {:noreply, socket |> assign(notice: "Deployment deleted") |> reload()}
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

    socket =
      socket
      |> assign(playground_output: nil, playground_meta: nil, playground_error: nil)
      |> start_async(:playground, fn ->
        case Waarn.Router.chat_completion_with_meta(params) do
          {:ok, resp, meta} ->
            {:ok, resp, meta.classifier_meta}

          {:error, reason} ->
            {:error, reason}
        end
      end)

    {:noreply, socket}
  end

  @impl true
  def handle_async(:playground, {:ok, {:ok, resp, meta}}, socket) do
    content = get_in(resp, ["choices", Access.at(0), "message", "content"]) || inspect(resp)

    {:noreply,
     socket
     |> assign(
       playground_output: content,
       playground_meta: meta,
       playground_error: nil
     )
     |> reload()}
  end

  def handle_async(:playground, {:ok, {:error, reason}}, socket) do
    Logger.warning("playground request failed: #{inspect(reason)}")

    {:noreply,
     socket
     |> assign(
       playground_output: nil,
       playground_meta: nil,
       playground_error: format_playground_error(reason)
     )
     |> reload()}
  end

  def handle_async(:playground, {:exit, reason}, socket) do
    Logger.warning("playground task exited: #{inspect(reason)}")

    {:noreply,
     socket
     |> assign(
       playground_output: nil,
       playground_meta: nil,
       playground_error: "Playground request failed unexpectedly."
     )
     |> reload()}
  end

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :providers, @providers)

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
          phx-change="change_deployment"
        >
          <%= if @editing_deployment do %>
            <input type="hidden" name="record_id" value={@editing_deployment.id} />
          <% end %>
          <div :if={ambient_identity_enabled?(@deployment_form["provider"])} class="identity-toggle">
            <input type="hidden" name="use_ambient_identity" value="false" />
            <label for="deployment-ambient-identity" class="checkbox-label">
              <input
                id="deployment-ambient-identity"
                type="checkbox"
                name="use_ambient_identity"
                value="true"
                checked={ambient_identity?(@deployment_form)}
              />
              <span>
                <%= if @deployment_form["provider"] == "bedrock" do %>
                  Use AWS IAM role (IRSA / EKS Pod Identity / EC2 IMDS)
                <% else %>
                  Use GCP Workload Identity / ADC (GKE WIF / Metadata)
                <% end %>
              </span>
            </label>
          </div>
          <div class="form-grid">
            <div>
              <label>Model Alias</label>
              <input
                name="model_name"
                required
                value={@deployment_form["model_name"]}
                placeholder="gpt-4o-mini"
              />
            </div>
            <div>
              <label>Provider</label>
              <select name="provider">
                <%= for provider <- @providers do %>
                  <option
                    value={provider}
                    selected={@deployment_form["provider"] == provider}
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
                value={@deployment_form["model"]}
                placeholder="gpt-4o-mini"
              />
            </div>
            <div :if={not ambient_identity?(@deployment_form)}>
              <div class="credential-field-header">
                <label for="deployment-credential">Credential Name</label>
                <button :if={not @adding_credential} type="button" phx-click="add_credential" class="btn-link credential-add">
                  Add Credential
                </button>
              </div>
              <select id="deployment-credential" name="credential_name">
                <option value="" selected={@deployment_form["credential_name"] in [nil, ""]}>Use provider default</option>
                <option
                  :if={@deployment_form["credential_name"] not in [nil, ""] and not Enum.any?(@credentials, &(&1.name == @deployment_form["credential_name"]))}
                  value={@deployment_form["credential_name"]}
                  selected
                >
                  {@deployment_form["credential_name"]} (not found)
                </option>
                <option :for={cred <- @credentials} value={cred.name} selected={cred.name == @deployment_form["credential_name"]}>
                  {cred.name} ({cred.provider})
                </option>
              </select>
            </div>
            <div :if={not ambient_identity?(@deployment_form)}>
              <label for="deployment-api-base">API Base</label>
              <input
                id="deployment-api-base"
                name="api_base"
                value={@deployment_form["api_base"]}
                placeholder="https://api.openai.com/v1"
              />
            </div>
            <div>
              <label>Priority</label>
              <input
                name="priority"
                type="number"
                value={@deployment_form["priority"]}
              />
            </div>
            <div>
              <label>Weight</label>
              <input
                name="weight"
                type="number"
                value={@deployment_form["weight"]}
              />
            </div>
            <div :if={@deployment_form["provider"] == "bedrock"}>
              <label for="deployment-region">AWS Region</label>
              <input
                id="deployment-region"
                name="region"
                value={@deployment_form["region"]}
                placeholder="us-east-1"
              />
            </div>
            <div :if={@deployment_form["provider"] == "vertex"}>
              <label for="deployment-project-id">GCP Project ID</label>
              <input
                id="deployment-project-id"
                name="project_id"
                value={@deployment_form["project_id"]}
                placeholder="my-gcp-project"
              />
            </div>
            <div :if={@deployment_form["provider"] == "vertex"}>
              <label for="deployment-location">Vertex Location</label>
              <input
                id="deployment-location"
                name="location"
                value={@deployment_form["location"]}
                placeholder="us-central1"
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
        <div :if={@adding_credential} class="credential-panel">
          <h3>New Provider Credential</h3>
          <form id="model-credential-form" phx-submit="save_credential">
            <div class="form-grid">
              <div>
                <label for="new-credential-name">Name</label>
                <input id="new-credential-name" name="name" required />
              </div>
              <div>
                <label for="new-credential-provider">Provider</label>
                <select id="new-credential-provider" name="provider">
                  <option :for={provider <- @providers} value={provider} selected={provider == @deployment_form["provider"]}>
                    {provider}
                  </option>
                </select>
              </div>
              <div>
                <label for="new-credential-api-key">API Key</label>
                <input id="new-credential-api-key" type="password" name="api_key" />
              </div>
              <div>
                <label for="new-credential-aws-id">AWS Access Key ID</label>
                <input id="new-credential-aws-id" name="aws_access_key_id" />
              </div>
              <div>
                <label for="new-credential-aws-secret">AWS Secret Access Key</label>
                <input id="new-credential-aws-secret" type="password" name="aws_secret_access_key" />
              </div>
              <div>
                <label for="new-credential-gcp-path">GCP Credentials Path</label>
                <input id="new-credential-gcp-path" name="credentials_file" />
              </div>
            </div>
            <div class="form-actions">
              <button type="submit" class="btn btn-primary">Save Credential</button>
              <button type="button" phx-click="cancel_add_credential" class="btn">Cancel</button>
            </div>
          </form>
        </div>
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
      credentials: Credentials.list_provider_credentials(),
      router_settings: Config.router_settings()
    )
  end

  defp valid_credential?(name, deployment) do
    name in [nil, ""] or
      (not is_nil(deployment) and deployment[:credential_name] == name) or
      (is_binary(name) and match?({:ok, _}, Credentials.get_credential(name)))
  end

  defp reset_deployment_form(socket) do
    assign(socket,
      editing_deployment: nil,
      adding_credential: false,
      deployment_form: deployment_form(nil)
    )
  end

  defp deployment_form(deployment) do
    deployment = deployment || %{}
    provider = to_string(deployment[:provider] || :openai)

    ambient? =
      deployment != %{} and ambient_identity_enabled?(provider) and
        deployment[:credential_name] in [nil, ""] and deployment[:api_base] in [nil, ""]

    %{
      "model_name" => deployment[:model_name],
      "provider" => provider,
      "model" => deployment[:model],
      "credential_name" => deployment[:credential_name],
      "api_base" => deployment[:api_base],
      "priority" => deployment[:priority] || 0,
      "weight" => deployment[:weight] || 1,
      "region" => deployment[:region],
      "project_id" => deployment[:project_id],
      "location" => deployment[:location],
      "use_ambient_identity" => if(ambient?, do: "true", else: "false")
    }
  end

  defp ambient_identity?(form) do
    ambient_identity_enabled?(form["provider"]) and form["use_ambient_identity"] == "true"
  end

  defp ambient_identity_enabled?("bedrock"),
    do: Application.get_env(:waarn, :aws_iam_auth, false) == true

  defp ambient_identity_enabled?("vertex"),
    do: Application.get_env(:waarn, :gcp_wif_auth, false) == true

  defp ambient_identity_enabled?(_), do: false

  defp format_credential_error(:blank_name), do: "Credential name is required"
  defp format_credential_error(:already_exists), do: "A credential with that name already exists"
  defp format_credential_error(:unsupported_provider), do: "Unsupported provider"

  defp format_credential_error(:invalid_credentials_path),
    do: "GCP credentials path must reside within the configured secrets directory"

  defp format_credential_error(_), do: "Unable to save credential"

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
