defmodule WaarnWeb.SettingsLive do
  use Phoenix.LiveView

  alias Waarn.{Cache, Config, Credentials}

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(active_tab: :settings, editing_credential: nil, editing_route: nil, notice: nil)
     |> reload()}
  end

  @impl true
  def handle_event("save_cache", params, socket) do
    enabled = params["enabled"] == "true"

    ttl =
      case Integer.parse(to_string(params["ttl_seconds"] || "300")) do
        {n, _} when n > 0 -> n
        _ -> 300
      end

    case Config.put_cache_settings(%{enabled: enabled, ttl_seconds: ttl}) do
      :ok -> {:noreply, socket |> assign(notice: "Cache settings updated") |> reload()}
      {:error, _} -> {:noreply, assign(socket, notice: "Could not save cache settings")}
    end
  end

  @impl true
  def handle_event("flush_cache", _params, socket) do
    Cache.reset()
    {:noreply, assign(socket, notice: "Cache flushed")}
  end

  @impl true
  def handle_event("save_guardrails", params, socket) do
    guardrails = []

    guardrails =
      case Integer.parse(to_string(params["max_tokens_limit"] || "")) do
        {n, _} when n > 0 -> [%{type: :max_tokens, max_tokens_limit: n} | guardrails]
        _ -> guardrails
      end

    guardrails =
      if params["pii_enabled"] == "true" do
        [%{type: :pii_redaction, redact_input: true, redact_output: true} | guardrails]
      else
        guardrails
      end

    case Config.put_guardrails(Enum.reverse(guardrails)) do
      :ok -> {:noreply, socket |> assign(notice: "Guardrails updated") |> reload()}
      {:error, _} -> {:noreply, assign(socket, notice: "Could not save guardrails")}
    end
  end

  @impl true
  def handle_event("save_classifier", params, socket) do
    current = Config.classifier_settings()

    timeout =
      case Integer.parse(to_string(params["timeout_ms"] || "750")) do
        {n, _} when n > 0 -> n
        _ -> 750
      end

    cred_name =
      case String.trim(params["credential_name"] || "") do
        "" -> Map.get(current, :credential_name)
        val -> val
      end

    settings = %{
      current
      | enabled: params["enabled"] == "true",
        model: String.trim(params["model"] || current.model),
        credential_name: cred_name,
        timeout_ms: timeout
    }

    case Config.put_classifier_settings(settings) do
      :ok ->
        {:noreply, socket |> assign(notice: "Jev classifier settings updated") |> reload()}

      {:error, :persistence_failed} ->
        {:noreply, assign(socket, notice: "Could not save Jev classifier settings")}
    end
  end

  @impl true
  def handle_event("save_route", params, socket) do
    alias_name = String.trim(params["alias_name"] || "")

    route_params = %{
      "default_model" => params["default_model"],
      "min_confidence" => params["min_confidence"],
      "instructions" => params["instructions"],
      "label_map" => parse_kv_lines(params["label_map"] || ""),
      "criteria" => parse_kv_lines(params["criteria"] || ""),
      "guardrail_nouls" => parse_nouls_lines(params["guardrail_nouls"] || "")
    }

    case Config.upsert_classifier_route(alias_name, route_params) do
      {:ok, _} ->
        action = if socket.assigns.editing_route, do: "updated", else: "created"

        {:noreply,
         socket
         |> assign(editing_route: nil, notice: "Classifier route #{alias_name} #{action}")
         |> reload()}

      {:error, :invalid_route_name} ->
        {:noreply, assign(socket, notice: "Route alias is required")}

      {:error, :missing_default_model} ->
        {:noreply, assign(socket, notice: "Default fallback model is required")}

      {:error, :persistence_failed} ->
        {:noreply, assign(socket, notice: "Could not save classifier route #{alias_name}")}
    end
  end

  @impl true
  def handle_event("edit_route", %{"name" => name}, socket) do
    routes = Map.get(Config.classifier_settings(), :routes, %{})

    case Map.get(routes, name) do
      nil ->
        {:noreply, assign(socket, editing_route: nil, notice: "Route #{name} not found")}

      route ->
        {:noreply, assign(socket, editing_route: Map.put(route, :alias_name, name), notice: nil)}
    end
  end

  @impl true
  def handle_event("cancel_edit_route", _params, socket) do
    {:noreply, assign(socket, editing_route: nil)}
  end

  @impl true
  def handle_event("delete_route", %{"name" => name}, socket) do
    case Config.delete_classifier_route(name) do
      :ok ->
        editing = socket.assigns.editing_route
        editing = if editing && editing.alias_name == name, do: nil, else: editing

        {:noreply,
         socket
         |> assign(editing_route: editing, notice: "Classifier route #{name} deleted")
         |> reload()}

      {:error, :not_found} ->
        {:noreply, socket |> assign(notice: "Route #{name} not found") |> reload()}

      {:error, :persistence_failed} ->
        {:noreply, assign(socket, notice: "Could not delete classifier route #{name}")}
    end
  end

  @impl true
  def handle_event("save_credential", params, socket) do
    name = String.trim(params["name"] || "")
    provider = String.trim(params["provider"] || "openai")

    if name != "" do
      case Credentials.put_credential(name, provider, credential_secrets(params)) do
        {:ok, _} ->
          {:noreply, socket |> assign(notice: "Credential #{name} saved") |> reload()}

        {:error, :invalid_credentials_path} ->
          {:noreply,
           assign(socket,
             notice: "GCP credentials path must reside within the configured secrets directory"
           )}

        {:error, _} ->
          {:noreply, assign(socket, notice: "Unable to save credential")}
      end
    else
      {:noreply, assign(socket, notice: "Credential name is required")}
    end
  end

  @impl true
  def handle_event("edit_credential", %{"name" => name}, socket) do
    case Credentials.get_credential(name) do
      {:ok, cred} ->
        {:noreply, assign(socket, editing_credential: cred, notice: nil)}

      {:error, :not_found} ->
        {:noreply,
         socket |> assign(editing_credential: nil, notice: "Credential not found") |> reload()}
    end
  end

  @impl true
  def handle_event("cancel_edit_credential", _params, socket) do
    {:noreply, assign(socket, editing_credential: nil)}
  end

  @impl true
  def handle_event("update_credential", params, socket) do
    name = String.trim(params["name"] || "")
    provider = String.trim(params["provider"] || "openai")

    case Credentials.update_credential(name, provider, credential_secrets(params)) do
      {:ok, _} ->
        {:noreply,
         socket
         |> assign(editing_credential: nil, notice: "Credential #{name} updated")
         |> reload()}

      {:error, :not_found} ->
        {:noreply,
         socket
         |> assign(editing_credential: nil, notice: "Credential #{name} not found")
         |> reload()}

      {:error, :invalid_credentials_path} ->
        {:noreply,
         assign(socket,
           notice: "GCP credentials path must reside within the configured secrets directory"
         )}

      {:error, _} ->
        {:noreply, assign(socket, notice: "Unable to update credential")}
    end
  end

  @impl true
  def handle_event("delete_credential", %{"name" => name}, socket) do
    :ok = Credentials.delete_credential(name)

    editing =
      if socket.assigns.editing_credential && socket.assigns.editing_credential.name == name,
        do: nil,
        else: socket.assigns.editing_credential

    {:noreply,
     socket
     |> assign(editing_credential: editing, notice: "Credential #{name} deleted")
     |> reload()}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="page">
      <div class="page-header">
        <h1>Cache &amp; Guardrails</h1>
        <span class="muted">Runtime gateway controls</span>
      </div>

      <%= if @notice do %>
        <div class="notice"><%= @notice %></div>
      <% end %>

      <div class="card-grid">
        <section class="card">
          <h2>Response Cache</h2>
          <form phx-submit="save_cache">
            <label>Enabled</label>
            <select name="enabled">
              <option value="true" selected={@cache.enabled}>Enabled</option>
              <option value="false" selected={!@cache.enabled}>Disabled</option>
            </select>
            <label>TTL (seconds)</label>
            <input name="ttl_seconds" type="number" value={@cache.ttl_seconds} />
            <div class="form-actions">
              <button type="submit" class="btn btn-primary">Save Cache</button>
              <button type="button" phx-click="flush_cache" class="btn">Flush Cache</button>
            </div>
          </form>
        </section>

        <section class="card">
          <h2>Guardrails</h2>
          <form phx-submit="save_guardrails">
            <label>Max Tokens Ceiling</label>
            <input name="max_tokens_limit" type="number" value={@max_tokens_limit} placeholder="4096" />
            <label>PII Redaction</label>
            <select name="pii_enabled">
              <option value="true" selected={@pii_enabled}>Enabled</option>
              <option value="false" selected={!@pii_enabled}>Disabled</option>
            </select>
            <div class="form-actions">
              <button type="submit" class="btn btn-primary">Save Guardrails</button>
            </div>
          </form>
        </section>

        <section class="card">
          <h2>Jev Classifier Router</h2>
          <form phx-submit="save_classifier">
            <label>Enabled</label>
            <select name="enabled">
              <option value="true" selected={@classifier.enabled}>Enabled</option>
              <option value="false" selected={!@classifier.enabled}>Disabled</option>
            </select>
            <label>Jev Model</label>
            <input name="model" value={@classifier.model} />
            <label>Credential Name</label>
            <input
              name="credential_name"
              list="settings-credential-names"
              value={Map.get(@classifier, :credential_name)}
              placeholder="jev-default"
            />
            <datalist id="settings-credential-names">
              <%= for cred <- @credentials do %>
                <option value={cred.name} />
              <% end %>
            </datalist>
            <label>Timeout (ms)</label>
            <input name="timeout_ms" type="number" value={@classifier.timeout_ms} />
            <div class="form-actions">
              <button type="submit" class="btn btn-primary">Save Classifier</button>
            </div>
          </form>
        </section>
      </div>

      <section class="card">
        <h2>
          <%= if @editing_route,
            do: "Edit Classifier Route (#{@editing_route.alias_name})",
            else: "Classifier Routes" %>
        </h2>
        <form
          id={if @editing_route, do: "route-form-#{@editing_route.alias_name}", else: "route-form-new"}
          phx-submit="save_route"
        >
          <div class="form-grid">
            <div>
              <label>Route Alias</label>
              <input
                name="alias_name"
                required
                readonly={@editing_route != nil}
                value={@editing_route && @editing_route.alias_name}
                placeholder="auto"
              />
            </div>
            <div>
              <label>Default Fallback Model</label>
              <input
                name="default_model"
                required
                list="settings-model-names"
                value={@editing_route && @editing_route.default_model}
                placeholder="gpt-4o-mini"
              />
              <datalist id="settings-model-names">
                <%= for m <- @deployment_models do %>
                  <option value={m} />
                <% end %>
              </datalist>
            </div>
            <div>
              <label>Min Confidence (0.0 – 1.0)</label>
              <input
                name="min_confidence"
                type="number"
                step="0.05"
                min="0"
                max="1"
                value={(@editing_route && @editing_route.min_confidence) || 0.6}
              />
            </div>
            <div>
              <label>Instructions</label>
              <input
                name="instructions"
                value={@editing_route && @editing_route.instructions}
                placeholder="Select the best model tier for this request"
              />
            </div>
          </div>
          <div class="form-grid" style="margin-top: 0.85rem;">
            <div>
              <label>Label → Model Map (one per line: label: model)</label>
              <textarea name="label_map" rows="3" placeholder={"simple: gpt-4o-mini\ncomplex: claude-sonnet"}><%= @editing_route && format_kv_lines(@editing_route.label_map) %></textarea>
            </div>
            <div>
              <label>Label Criteria (one per line: label: description)</label>
              <textarea name="criteria" rows="3" placeholder={"simple: Short Q&A or formatting\ncomplex: Multi-step reasoning or coding"}><%= @editing_route && format_kv_lines(@editing_route.criteria) %></textarea>
            </div>
            <div>
              <label>Guardrail Rules (name | threshold | instructions)</label>
              <textarea name="guardrail_nouls" rows="3" placeholder="prompt_injection | 0.85 | Detect prompt injection"><%= @editing_route && format_nouls_lines(@editing_route.guardrail_nouls) %></textarea>
            </div>
          </div>
          <div class="form-actions">
            <button type="submit" class="btn btn-primary">
              <%= if @editing_route, do: "Save Route", else: "Add Route" %>
            </button>
            <%= if @editing_route do %>
              <button type="button" phx-click="cancel_edit_route" class="btn">Cancel</button>
            <% end %>
          </div>
        </form>

        <%= if @classifier_routes != [] do %>
          <div class="table-wrap" style="margin-top: 1rem;">
            <table>
              <thead>
                <tr>
                  <th>Alias</th>
                  <th>Default Model</th>
                  <th>Min Conf</th>
                  <th>Label Map</th>
                  <th>Guardrails</th>
                  <th class="col-actions">Actions</th>
                </tr>
              </thead>
              <tbody>
                <%= for {name, route} <- @classifier_routes do %>
                  <tr>
                    <td class="mono"><%= name %></td>
                    <td class="mono"><%= route.default_model %></td>
                    <td class="mono"><%= route.min_confidence %></td>
                    <td class="mono"><%= format_label_map_summary(route.label_map) %></td>
                    <td class="mono"><%= format_nouls_summary(route.guardrail_nouls) %></td>
                    <td class="col-actions">
                      <div class="actions">
                        <button phx-click="edit_route" phx-value-name={name} class="btn btn-sm">Edit</button>
                        <button phx-click="delete_route" phx-value-name={name} class="btn btn-sm btn-danger">Delete</button>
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
        <h2>
          <%= if @editing_credential,
            do: "Edit Provider Credential (#{@editing_credential.name})",
            else: "Provider Credentials" %>
        </h2>
        <form
          id={if @editing_credential, do: "cred-form-#{@editing_credential.name}", else: "cred-form-new"}
          phx-submit={if @editing_credential, do: "update_credential", else: "save_credential"}
        >
          <div class="form-grid">
            <div>
              <label>Name</label>
              <input
                name="name"
                required
                readonly={@editing_credential != nil}
                value={@editing_credential && @editing_credential.name}
                placeholder="openai-default"
              />
            </div>
            <div>
              <label>Provider</label>
              <select name="provider">
                <%= for provider <- ["openai", "vertex", "anthropic", "bedrock", "openrouter", "jev"] do %>
                  <option
                    value={provider}
                    selected={@editing_credential && @editing_credential.provider == provider}
                  >
                    <%= provider %>
                  </option>
                <% end %>
              </select>
            </div>
            <div>
              <label>API Key</label>
              <input
                name="api_key"
                type="password"
                placeholder={if @editing_credential, do: "Leave blank to keep existing", else: "sk-..."}
              />
            </div>
            <div>
              <label>AWS Access Key ID</label>
              <input
                name="aws_access_key_id"
                placeholder={if @editing_credential, do: "Leave blank to keep existing", else: "AKIA..."}
              />
            </div>
            <div>
              <label>AWS Secret Access Key</label>
              <input
                name="aws_secret_access_key"
                type="password"
                placeholder={if @editing_credential, do: "Leave blank to keep existing", else: ""}
              />
            </div>
            <div>
              <label>GCP Credentials Path</label>
              <input
                name="credentials_file"
                placeholder={if @editing_credential, do: "Leave blank to keep existing", else: "/secrets/gcp.json"}
              />
            </div>
          </div>
          <div class="form-actions">
            <button type="submit" class="btn btn-primary">
              <%= if @editing_credential, do: "Update Credential", else: "Save Credential" %>
            </button>
            <%= if @editing_credential do %>
              <button type="button" phx-click="cancel_edit_credential" class="btn">Cancel</button>
            <% end %>
          </div>
        </form>

        <%= if @credentials != [] do %>
          <div class="table-wrap" style="margin-top: 1rem;">
            <table>
              <thead>
                <tr>
                  <th>Name</th>
                  <th>Provider</th>
                  <th>Preview</th>
                  <th class="col-actions">Actions</th>
                </tr>
              </thead>
              <tbody>
                <%= for cred <- @credentials do %>
                  <tr>
                    <td class="mono"><%= cred.name %></td>
                    <td><%= cred.provider %></td>
                    <td class="mono"><%= cred.key_preview %></td>
                    <td class="col-actions">
                      <div class="actions">
                        <button phx-click="edit_credential" phx-value-name={cred.name} class="btn btn-sm">Edit</button>
                        <button phx-click="delete_credential" phx-value-name={cred.name} class="btn btn-sm btn-danger">Delete</button>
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

  defp credential_secrets(params) do
    %{
      "api_key" => params["api_key"],
      "aws_access_key_id" => params["aws_access_key_id"],
      "aws_secret_access_key" => params["aws_secret_access_key"],
      "credentials_file" => params["credentials_file"]
    }
  end

  defp reload(socket) do
    guardrails = Config.guardrails()

    max_tokens_limit =
      Enum.find_value(guardrails, fn
        %{type: :max_tokens, max_tokens_limit: limit} -> limit
        _ -> nil
      end)

    pii_enabled = Enum.any?(guardrails, &(&1.type == :pii_redaction))

    classifier = Config.classifier_settings()

    classifier_routes =
      classifier
      |> Map.get(:routes, %{})
      |> Enum.sort_by(fn {name, _} -> name end)

    deployment_models =
      Config.list_all_deployments()
      |> Enum.map(& &1.model_name)
      |> Enum.uniq()
      |> Enum.sort()

    assign(socket,
      cache: Config.cache_settings(),
      classifier: classifier,
      classifier_routes: classifier_routes,
      deployment_models: deployment_models,
      credentials: Credentials.list_credentials(),
      max_tokens_limit: max_tokens_limit,
      pii_enabled: pii_enabled
    )
  end

  defp parse_kv_lines(text) do
    text
    |> to_string()
    |> String.split("\n", trim: true)
    |> Enum.reduce(%{}, fn line, acc ->
      case String.split(line, ":", parts: 2) do
        [k, v] ->
          key = String.trim(k)
          val = String.trim(v)
          if key != "" and val != "", do: Map.put(acc, key, val), else: acc

        _ ->
          acc
      end
    end)
  end

  defp format_kv_lines(map) when is_map(map) do
    map
    |> Enum.sort_by(fn {k, _} -> to_string(k) end)
    |> Enum.map_join("\n", fn {k, v} -> "#{k}: #{v}" end)
  end

  defp format_kv_lines(_), do: ""

  defp parse_nouls_lines(text) do
    text
    |> to_string()
    |> String.split("\n", trim: true)
    |> Enum.reduce(%{}, fn line, acc ->
      case String.split(line, "|", parts: 3) do
        [name, threshold, instructions] ->
          key = String.trim(name)

          if key != "" do
            Map.put(acc, key, %{
              "block_threshold" => String.trim(threshold),
              "instructions" => String.trim(instructions)
            })
          else
            acc
          end

        _ ->
          acc
      end
    end)
  end

  defp format_nouls_lines(map) when is_map(map) do
    map
    |> Enum.sort_by(fn {k, _} -> to_string(k) end)
    |> Enum.map_join("\n", fn {k, spec} ->
      "#{k} | #{spec.block_threshold} | #{spec.instructions}"
    end)
  end

  defp format_nouls_lines(_), do: ""

  defp format_label_map_summary(map) when is_map(map) and map_size(map) > 0 do
    map
    |> Enum.sort_by(fn {k, _} -> to_string(k) end)
    |> Enum.map_join(", ", fn {k, v} -> "#{k}→#{v}" end)
  end

  defp format_label_map_summary(_), do: "—"

  defp format_nouls_summary(map) when is_map(map) and map_size(map) > 0 do
    map |> Map.keys() |> Enum.sort() |> Enum.join(", ")
  end

  defp format_nouls_summary(_), do: "—"
end
