defmodule WaarnWeb.SettingsLive do
  use Phoenix.LiveView

  alias Waarn.{Cache, Config, Credentials, Sink}

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(
       active_tab: :settings,
       editing_credential: nil,
       cred_provider: "openai",
       cred_use_federated: false,
       editing_sink_credential: nil,
       editing_route: nil,
       editing_sink: nil,
       notice: nil
     )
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
  def handle_event("change_classifier", params, socket) do
    current = socket.assigns.classifier
    provider = classifier_provider(params["provider"], current.provider)

    classifier =
      current
      |> Map.merge(%{
        enabled: params["enabled"] == "true",
        provider: provider,
        timeout_ms: params["timeout_ms"] || current.timeout_ms
      })
      |> Map.merge(
        if provider != current.provider do
          %{model: classifier_default_model(provider), credential_name: nil}
        else
          %{
            model: params["model"] || current.model,
            credential_name: params["credential_name"] || current.credential_name
          }
        end
      )

    {:noreply, assign(socket, classifier: classifier)}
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
        "" -> nil
        val -> val
      end

    provider = classifier_provider(params["provider"], current.provider)

    model =
      case String.trim(params["model"] || "") do
        "" -> classifier_default_model(provider)
        val -> val
      end

    settings = %{
      current
      | enabled: params["enabled"] == "true",
        provider: provider,
        model: model,
        credential_name: cred_name,
        timeout_ms: timeout
    }

    settings =
      if provider != current.provider,
        do: Map.drop(settings, [:api_base, :api_key]),
        else: settings

    case Config.put_classifier_settings(settings) do
      :ok ->
        {:noreply, socket |> assign(notice: "Classifier settings updated") |> reload()}

      {:error, _} ->
        {:noreply, assign(socket, notice: "Could not save classifier settings")}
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
  def handle_event("select_cred_provider", params, socket) do
    provider = params["provider"] || socket.assigns.cred_provider

    use_federated =
      if federated_auth_supported?(provider) do
        case Map.fetch(params, "use_federated_auth") do
          {:ok, val} -> val == "true"
          :error -> false
        end
      else
        false
      end

    {:noreply, assign(socket, cred_provider: provider, cred_use_federated: use_federated)}
  end

  @impl true
  def handle_event("save_credential", params, socket) do
    name = String.trim(params["name"] || "")
    provider = String.trim(params["provider"] || "openai")

    if name != "" do
      case Credentials.put_credential(
             name,
             provider,
             provider_credential_secrets(provider, params)
           ) do
        {:ok, _} ->
          {:noreply,
           socket
           |> assign(
             notice: "Provider credential #{name} saved",
             cred_provider: "openai",
             cred_use_federated: false
           )
           |> reload()}

        {:error, :invalid_credentials_path} ->
          {:noreply,
           assign(socket,
             notice: "GCP credentials path must reside within the configured secrets directory"
           )}

        {:error, _} ->
          {:noreply, assign(socket, notice: "Unable to save provider credential")}
      end
    else
      {:noreply, assign(socket, notice: "Credential name is required")}
    end
  end

  @impl true
  def handle_event("edit_credential", %{"name" => name}, socket) do
    case Credentials.get_credential(name) do
      {:ok, cred} ->
        {:noreply,
         assign(socket,
           editing_credential: cred,
           cred_provider: cred.provider,
           cred_use_federated: cred.auth_mode in ["sts", "wif"],
           notice: nil
         )}

      {:error, :not_found} ->
        {:noreply,
         socket
         |> assign(
           editing_credential: nil,
           cred_use_federated: false,
           notice: "Credential not found"
         )
         |> reload()}
    end
  end

  @impl true
  def handle_event("cancel_edit_credential", _params, socket) do
    {:noreply,
     assign(socket, editing_credential: nil, cred_provider: "openai", cred_use_federated: false)}
  end

  @impl true
  def handle_event("update_credential", params, socket) do
    name = String.trim(params["name"] || "")
    provider = String.trim(params["provider"] || "openai")

    case Credentials.update_credential(
           name,
           provider,
           provider_credential_secrets(provider, params)
         ) do
      {:ok, _} ->
        {:noreply,
         socket
         |> assign(
           editing_credential: nil,
           cred_provider: "openai",
           cred_use_federated: false,
           notice: "Provider credential #{name} updated"
         )
         |> reload()}

      {:error, :not_found} ->
        {:noreply,
         socket
         |> assign(
           editing_credential: nil,
           cred_provider: "openai",
           cred_use_federated: false,
           notice: "Credential #{name} not found"
         )
         |> reload()}

      {:error, :invalid_credentials_path} ->
        {:noreply,
         assign(socket,
           notice: "GCP credentials path must reside within the configured secrets directory"
         )}

      {:error, _} ->
        {:noreply, assign(socket, notice: "Unable to update provider credential")}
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
     |> assign(editing_credential: editing, notice: "Provider credential #{name} deleted")
     |> reload()}
  end

  @impl true
  def handle_event("save_sink_credential", params, socket) do
    name = String.trim(params["name"] || "")
    provider = String.trim(params["provider"] || "kafka")

    if name != "" do
      case Credentials.put_credential(name, provider, sink_credential_secrets(params)) do
        {:ok, _} ->
          {:noreply, socket |> assign(notice: "Sink credential #{name} saved") |> reload()}

        {:error, _} ->
          {:noreply, assign(socket, notice: "Unable to save sink credential")}
      end
    else
      {:noreply, assign(socket, notice: "Sink credential name is required")}
    end
  end

  @impl true
  def handle_event("edit_sink_credential", %{"name" => name}, socket) do
    case Credentials.get_credential(name) do
      {:ok, cred} ->
        {:noreply, assign(socket, editing_sink_credential: cred, notice: nil)}

      {:error, :not_found} ->
        {:noreply,
         socket
         |> assign(editing_sink_credential: nil, notice: "Sink credential not found")
         |> reload()}
    end
  end

  @impl true
  def handle_event("cancel_edit_sink_credential", _params, socket) do
    {:noreply, assign(socket, editing_sink_credential: nil)}
  end

  @impl true
  def handle_event("update_sink_credential", params, socket) do
    name = String.trim(params["name"] || "")
    provider = String.trim(params["provider"] || "kafka")

    case Credentials.update_credential(name, provider, sink_credential_secrets(params)) do
      {:ok, _} ->
        {:noreply,
         socket
         |> assign(editing_sink_credential: nil, notice: "Sink credential #{name} updated")
         |> reload()}

      {:error, :not_found} ->
        {:noreply,
         socket
         |> assign(editing_sink_credential: nil, notice: "Sink credential #{name} not found")
         |> reload()}

      {:error, _} ->
        {:noreply, assign(socket, notice: "Unable to update sink credential")}
    end
  end

  @impl true
  def handle_event("delete_sink_credential", %{"name" => name}, socket) do
    :ok = Credentials.delete_credential(name)

    editing =
      if socket.assigns.editing_sink_credential &&
           socket.assigns.editing_sink_credential.name == name,
         do: nil,
         else: socket.assigns.editing_sink_credential

    {:noreply,
     socket
     |> assign(editing_sink_credential: editing, notice: "Sink credential #{name} deleted")
     |> reload()}
  end

  @impl true
  def handle_event("save_sink", params, socket) do
    sink_params = %{
      "name" => String.trim(params["name"] || ""),
      "type" => params["type"] || "kafka",
      "enabled" => params["enabled"] == "true",
      "format" => params["format"] || "protobuf",
      "brokers" => params["brokers"] || "",
      "topic" => String.trim(params["topic"] || ""),
      "partition_key" => params["partition_key"] || "organization_id",
      "compression" => params["compression"] || "lz4",
      "required_acks" => params["required_acks"] || "1",
      "credential_name" => String.trim(params["credential_name"] || ""),
      "tls" => %{
        "enabled" => params["tls_enabled"] == "true",
        "ca_cert_file" => String.trim(params["tls_ca_cert_file"] || "")
      },
      "batch_size" => params["batch_size"],
      "flush_interval_ms" => params["flush_interval_ms"],
      "max_buffer_events" => params["max_buffer_events"],
      "max_payload_bytes" => params["max_payload_bytes"],
      "drop_policy" => params["drop_policy"] || "oldest",
      "strip_media" => params["strip_media"] == "true",
      "sample_rate" => params["sample_rate"],
      "include_endpoints" => parse_sink_endpoints(params["include_endpoints"]),
      "include_errors" => params["include_errors"] == "true",
      "include_cache_hits" => params["include_cache_hits"] == "true"
    }

    case Config.upsert_sink(sink_params) do
      {:ok, sink} ->
        action = if socket.assigns.editing_sink, do: "updated", else: "created"

        {:noreply,
         socket
         |> assign(editing_sink: nil, notice: "Sink #{sink.name} #{action}")
         |> reload()}

      {:error, reason} ->
        {:noreply, assign(socket, notice: sink_error_message(reason))}
    end
  end

  @impl true
  def handle_event("edit_sink", %{"name" => name}, socket) do
    case Config.get_sink(name) do
      {:ok, sink} ->
        {:noreply, assign(socket, editing_sink: sink, notice: nil)}

      {:error, :not_found} ->
        {:noreply, socket |> assign(editing_sink: nil, notice: "Sink not found") |> reload()}
    end
  end

  @impl true
  def handle_event("cancel_edit_sink", _params, socket) do
    {:noreply, assign(socket, editing_sink: nil)}
  end

  @impl true
  def handle_event("toggle_sink", %{"name" => name}, socket) do
    case Config.get_sink(name) do
      {:ok, sink} ->
        case Config.upsert_sink(%{"name" => sink.name, "enabled" => not sink.enabled}) do
          {:ok, updated} ->
            state_label = if updated.enabled, do: "enabled", else: "disabled"

            {:noreply,
             socket |> assign(notice: "Sink #{updated.name} #{state_label}") |> reload()}

          {:error, reason} ->
            {:noreply, assign(socket, notice: sink_error_message(reason))}
        end

      {:error, :not_found} ->
        {:noreply, socket |> assign(notice: "Sink #{name} not found") |> reload()}
    end
  end

  @impl true
  def handle_event("delete_sink", %{"name" => name}, socket) do
    case Config.delete_sink(name) do
      :ok ->
        editing =
          if socket.assigns.editing_sink && socket.assigns.editing_sink.name == name,
            do: nil,
            else: socket.assigns.editing_sink

        {:noreply,
         socket
         |> assign(editing_sink: editing, notice: "Sink #{name} deleted")
         |> reload()}

      {:error, :not_found} ->
        {:noreply, socket |> assign(notice: "Sink #{name} not found") |> reload()}

      {:error, reason} ->
        {:noreply, assign(socket, notice: sink_error_message(reason))}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="page">
      <div class="page-header">
        <h1>Settings</h1>
        <span class="muted">Gateway controls, credentials, and event sinks</span>
      </div>

      <%= if @notice do %>
        <div class="notice"><%= @notice %></div>
      <% end %>

      <div class="section-header" style="margin-top: 0;">
        <h2>Gateway Controls</h2>
        <span class="muted">Caching, guardrails, and classifier routing</span>
      </div>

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
          <h2>Classifier Router</h2>
          <form id="classifier-form" phx-change="change_classifier" phx-submit="save_classifier">
            <label>Enabled</label>
            <select name="enabled">
              <option value="true" selected={@classifier.enabled}>Enabled</option>
              <option value="false" selected={!@classifier.enabled}>Disabled</option>
            </select>
            <label>Provider</label>
            <select name="provider">
              <option value="jev" selected={@classifier.provider == :jev}>Jev</option>
              <option value="gemini" selected={@classifier.provider == :gemini}>Gemini Decision 2</option>
              <option value="openrouter" selected={@classifier.provider == :openrouter}>OpenRouter Decisions</option>
            </select>
            <label>Model</label>
            <input
              name="model"
              value={@classifier.model}
              placeholder={classifier_default_model(@classifier.provider)}
            />
            <label>Credential Name</label>
            <input
              name="credential_name"
              list="settings-credential-names"
              value={Map.get(@classifier, :credential_name) || ""}
              placeholder={classifier_credential_placeholder(@classifier.provider)}
            />
            <datalist id="settings-credential-names">
              <%= for cred <- @provider_credentials do %>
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

      <div class="section-header">
        <h2>Credentials</h2>
        <span class="muted">Encrypted secrets stored separately for LLM providers and event brokers</span>
      </div>

      <section class="card">
        <div class="card-header">
          <h2>
            <%= if @editing_credential do %>
              Edit Provider Credential (<span class="mono"><%= @editing_credential.name %></span>)
            <% else %>
              Provider Credentials <span class="badge"><%= length(@provider_credentials) %></span>
            <% end %>
          </h2>
          <p>API keys and cloud credentials used by model deployments and classifiers</p>
        </div>
        <form
          id={if @editing_credential, do: "cred-form-#{@editing_credential.name}", else: "cred-form-new"}
          phx-change="select_cred_provider"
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
                <%= for provider <- @provider_types do %>
                  <option
                    value={provider}
                    selected={@cred_provider == provider}
                  >
                    <%= provider %>
                  </option>
                <% end %>
              </select>
            </div>
            <%= case @cred_provider do %>
              <% "bedrock" -> %>
                <%= if !@cred_use_federated do %>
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
                    <label>AWS Session Token (optional)</label>
                    <input
                      name="aws_session_token"
                      type="password"
                      placeholder={if @editing_credential, do: "Leave blank to keep existing", else: "Optional temporary token"}
                    />
                  </div>
                <% end %>
              <% "vertex" -> %>
                <%= if !@cred_use_federated do %>
                  <div>
                    <label>GCP Credentials Path</label>
                    <input
                      name="credentials_file"
                      placeholder={if @editing_credential, do: "Leave blank to keep existing", else: "/secrets/gcp.json"}
                    />
                  </div>
                  <div>
                    <label>OAuth Access Token (optional)</label>
                    <input
                      name="access_token"
                      type="password"
                      placeholder={if @editing_credential, do: "Leave blank to keep existing", else: "Optional static token"}
                    />
                  </div>
                <% end %>
              <% _ -> %>
                <div>
                  <label>API Key</label>
                  <input
                    name="api_key"
                    type="password"
                    placeholder={api_key_placeholder(@cred_provider, @editing_credential != nil)}
                  />
                </div>
            <% end %>
          </div>
          <%= if federated_auth_supported?(@cred_provider) do %>
            <div class="identity-toggle" style="margin-top: 0.85rem; margin-bottom: 0;">
              <input type="hidden" name="use_federated_auth" value="false" />
              <label for="cred-use-federated" class="checkbox-label">
                <input
                  id="cred-use-federated"
                  type="checkbox"
                  name="use_federated_auth"
                  value="true"
                  checked={@cred_use_federated}
                />
                <span><%= federated_auth_label(@cred_provider) %></span>
              </label>
            </div>
            <%= if @cred_use_federated do %>
              <div class="identity-callout">
                <%= federated_auth_hint(@cred_provider) %>
              </div>
            <% end %>
          <% end %>
          <div class="form-actions">
            <button type="submit" class="btn btn-primary">
              <%= if @editing_credential, do: "Update Provider Credential", else: "Save Provider Credential" %>
            </button>
            <%= if @editing_credential do %>
              <button type="button" phx-click="cancel_edit_credential" class="btn">Cancel</button>
            <% end %>
          </div>
        </form>

        <%= if @provider_credentials != [] do %>
          <div class="table-wrap" style="margin-top: 1rem;">
            <table>
              <thead>
                <tr>
                  <th>Name</th>
                  <th>Provider</th>
                  <th>Auth / Preview</th>
                  <th class="col-actions">Actions</th>
                </tr>
              </thead>
              <tbody>
                <%= for cred <- @provider_credentials do %>
                  <tr>
                    <td class="mono"><%= cred.name %></td>
                    <td><span class="badge"><%= cred.provider %></span></td>
                    <td>
                      <%= if cred.auth_mode in ["sts", "wif"] do %>
                        <span class="pill pill-ok"><%= cred.key_preview %></span>
                      <% else %>
                        <span class="mono"><%= cred.key_preview %></span>
                      <% end %>
                    </td>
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
        <% else %>
          <div class="empty-state">No provider credentials configured yet.</div>
        <% end %>
      </section>

      <div class="section-header">
        <h2>Event Sinks</h2>
        <span class="muted">Broker authentication and asynchronous prompt/response streaming</span>
      </div>

      <section class="card">
        <div class="card-header">
          <h2>
            <%= if @editing_sink_credential do %>
              Edit Sink Credential (<span class="mono"><%= @editing_sink_credential.name %></span>)
            <% else %>
              Sink Credentials <span class="badge"><%= length(@sink_credentials) %></span>
            <% end %>
          </h2>
          <p>Broker SASL authentication secrets referenced by prompt/response sinks</p>
        </div>
        <form
          id={if @editing_sink_credential, do: "sink-cred-form-#{@editing_sink_credential.name}", else: "sink-cred-form-new"}
          phx-submit={if @editing_sink_credential, do: "update_sink_credential", else: "save_sink_credential"}
        >
          <div class="form-grid">
            <div>
              <label>Name</label>
              <input
                name="name"
                required
                readonly={@editing_sink_credential != nil}
                value={@editing_sink_credential && @editing_sink_credential.name}
                placeholder="kafka-prod"
              />
            </div>
            <div>
              <label>Broker</label>
              <select name="provider">
                <%= for broker <- @sink_types do %>
                  <option
                    value={broker}
                    selected={@editing_sink_credential && @editing_sink_credential.provider == broker}
                  >
                    <%= broker %>
                  </option>
                <% end %>
              </select>
            </div>
            <div>
              <label>SASL Mechanism</label>
              <select name="sasl_mechanism">
                <option value="scram_sha_512">SCRAM-SHA-512</option>
                <option value="scram_sha_256">SCRAM-SHA-256</option>
                <option value="plain">PLAIN</option>
              </select>
            </div>
            <div>
              <label>SASL Username</label>
              <input
                name="sasl_username"
                placeholder={if @editing_sink_credential, do: "Leave blank to keep existing", else: "waarn-producer"}
              />
            </div>
            <div>
              <label>SASL Password</label>
              <input
                name="sasl_password"
                type="password"
                placeholder={if @editing_sink_credential, do: "Leave blank to keep existing", else: ""}
              />
            </div>
          </div>
          <div class="form-actions">
            <button type="submit" class="btn btn-primary">
              <%= if @editing_sink_credential, do: "Update Sink Credential", else: "Save Sink Credential" %>
            </button>
            <%= if @editing_sink_credential do %>
              <button type="button" phx-click="cancel_edit_sink_credential" class="btn">Cancel</button>
            <% end %>
          </div>
        </form>

        <%= if @sink_credentials != [] do %>
          <div class="table-wrap" style="margin-top: 1rem;">
            <table>
              <thead>
                <tr>
                  <th>Name</th>
                  <th>Broker</th>
                  <th>Preview</th>
                  <th class="col-actions">Actions</th>
                </tr>
              </thead>
              <tbody>
                <%= for cred <- @sink_credentials do %>
                  <tr>
                    <td class="mono"><%= cred.name %></td>
                    <td><span class="badge"><%= cred.provider %></span></td>
                    <td class="mono"><%= cred.key_preview %></td>
                    <td class="col-actions">
                      <div class="actions">
                        <button phx-click="edit_sink_credential" phx-value-name={cred.name} class="btn btn-sm">Edit</button>
                        <button phx-click="delete_sink_credential" phx-value-name={cred.name} class="btn btn-sm btn-danger">Delete</button>
                      </div>
                    </td>
                  </tr>
                <% end %>
              </tbody>
            </table>
          </div>
        <% else %>
          <div class="empty-state">No sink credentials configured yet.</div>
        <% end %>
      </section>

      <section class="card">
        <div class="card-header">
          <h2>
            <%= if @editing_sink do %>
              Edit Prompt/Response Sink (<span class="mono"><%= @editing_sink.name %></span>)
            <% else %>
              Prompt/Response Sinks <span class="badge"><%= length(@sinks) %></span>
            <% end %>
          </h2>
          <p>Asynchronous event streaming in binary Protobuf or JSON format</p>
        </div>
        <form
          id={if @editing_sink, do: "sink-form-#{@editing_sink.name}", else: "sink-form-new"}
          phx-submit="save_sink"
        >
          <div class="form-grid">
            <div>
              <label>Name</label>
              <input
                name="name"
                required
                readonly={@editing_sink != nil}
                value={@editing_sink && @editing_sink.name}
                placeholder="analytics-kafka"
              />
            </div>
            <div>
              <label>Broker Type</label>
              <select name="type">
                <option value="kafka" selected={!@editing_sink || @editing_sink.type == :kafka}>kafka</option>
              </select>
            </div>
            <div>
              <label>Enabled</label>
              <select name="enabled">
                <option value="true" selected={!@editing_sink || @editing_sink.enabled}>Enabled</option>
                <option value="false" selected={@editing_sink && !@editing_sink.enabled}>Disabled</option>
              </select>
            </div>
            <div>
              <label>Payload Format</label>
              <select name="format">
                <option value="protobuf" selected={!@editing_sink || @editing_sink.format == :protobuf}>protobuf</option>
                <option value="json" selected={@editing_sink && @editing_sink.format == :json}>json</option>
              </select>
            </div>
            <div>
              <label>Brokers (comma-separated)</label>
              <input
                name="brokers"
                required
                value={if @editing_sink, do: Enum.join(@editing_sink.brokers, ","), else: ""}
                placeholder="kafka:9092"
              />
            </div>
            <div>
              <label>Topic</label>
              <input
                name="topic"
                required
                value={@editing_sink && @editing_sink.topic}
                placeholder="waarn.prompt_responses.v1"
              />
            </div>
            <div>
              <label>Sink Credential</label>
              <select name="credential_name">
                <option value="">None (unauthenticated)</option>
                <%= for cred <- @sink_credentials do %>
                  <option
                    value={cred.name}
                    selected={@editing_sink && @editing_sink.credential_name == cred.name}
                  >
                    <%= cred.name %> (<%= cred.provider %>)
                  </option>
                <% end %>
              </select>
            </div>
            <div>
              <label>TLS</label>
              <select name="tls_enabled">
                <option value="false" selected={!@editing_sink || !get_in(@editing_sink, [:tls, :enabled])}>Disabled</option>
                <option value="true" selected={@editing_sink && get_in(@editing_sink, [:tls, :enabled])}>Enabled</option>
              </select>
            </div>
          </div>

          <details class="advanced-section" open={@editing_sink != nil}>
            <summary>Delivery, Buffering &amp; Filtering</summary>
            <div class="advanced-section-body form-grid">
              <div>
                <label>Partition Key</label>
                <select name="partition_key">
                  <%= for key <- [:organization_id, :user_id, :api_key_id, :model_name, :request_id, :random] do %>
                    <option
                      value={to_string(key)}
                      selected={(@editing_sink && @editing_sink.partition_key == key) || (!@editing_sink && key == :organization_id)}
                    >
                      <%= key %>
                    </option>
                  <% end %>
                </select>
              </div>
              <div>
                <label>Compression</label>
                <select name="compression">
                  <%= for comp <- [:lz4, :snappy, :gzip, :none] do %>
                    <option
                      value={to_string(comp)}
                      selected={(@editing_sink && @editing_sink.compression == comp) || (!@editing_sink && comp == :lz4)}
                    >
                      <%= comp %>
                    </option>
                  <% end %>
                </select>
              </div>
              <div>
                <label>Required Acks</label>
                <select name="required_acks">
                  <option value="1" selected={!@editing_sink || @editing_sink.required_acks == 1}>1 (leader)</option>
                  <option value="-1" selected={@editing_sink && @editing_sink.required_acks == -1}>-1 (all ISR)</option>
                  <option value="0" selected={@editing_sink && @editing_sink.required_acks == 0}>0 (none)</option>
                </select>
              </div>
              <div>
                <label>TLS CA Cert File (optional)</label>
                <input
                  name="tls_ca_cert_file"
                  value={@editing_sink && get_in(@editing_sink, [:tls, :ca_cert_file])}
                  placeholder="/secrets/kafka-ca.pem"
                />
              </div>
              <div>
                <label>Batch Size</label>
                <input
                  name="batch_size"
                  type="number"
                  value={if @editing_sink, do: @editing_sink.batch_size, else: 100}
                />
              </div>
              <div>
                <label>Flush Interval (ms)</label>
                <input
                  name="flush_interval_ms"
                  type="number"
                  value={if @editing_sink, do: @editing_sink.flush_interval_ms, else: 1000}
                />
              </div>
              <div>
                <label>Max Buffer Events</label>
                <input
                  name="max_buffer_events"
                  type="number"
                  value={if @editing_sink, do: @editing_sink.max_buffer_events, else: 5000}
                />
              </div>
              <div>
                <label>Max Payload Bytes</label>
                <input
                  name="max_payload_bytes"
                  type="number"
                  value={if @editing_sink, do: @editing_sink.max_payload_bytes, else: 262144}
                />
              </div>
              <div>
                <label>Drop Policy</label>
                <select name="drop_policy">
                  <option value="oldest" selected={!@editing_sink || @editing_sink.drop_policy == :oldest}>oldest</option>
                  <option value="newest" selected={@editing_sink && @editing_sink.drop_policy == :newest}>newest</option>
                </select>
              </div>
              <div>
                <label>Sample Rate (0.0 - 1.0)</label>
                <input
                  name="sample_rate"
                  type="number"
                  step="0.01"
                  min="0"
                  max="1"
                  value={if @editing_sink, do: @editing_sink.sample_rate, else: 1.0}
                />
              </div>
              <div>
                <label>Endpoints (comma-separated)</label>
                <input
                  name="include_endpoints"
                  value={if @editing_sink, do: Enum.map_join(@editing_sink.include_endpoints, ",", &to_string/1), else: "chat_completions,chat_completions_stream"}
                />
              </div>
              <div>
                <label>Strip Base64 Media</label>
                <select name="strip_media">
                  <option value="true" selected={!@editing_sink || @editing_sink.strip_media}>Enabled</option>
                  <option value="false" selected={@editing_sink && !@editing_sink.strip_media}>Disabled</option>
                </select>
              </div>
              <div>
                <label>Include Errors</label>
                <select name="include_errors">
                  <option value="true" selected={!@editing_sink || @editing_sink.include_errors}>Enabled</option>
                  <option value="false" selected={@editing_sink && !@editing_sink.include_errors}>Disabled</option>
                </select>
              </div>
              <div>
                <label>Include Cache Hits</label>
                <select name="include_cache_hits">
                  <option value="false" selected={!@editing_sink || !@editing_sink.include_cache_hits}>Disabled</option>
                  <option value="true" selected={@editing_sink && @editing_sink.include_cache_hits}>Enabled</option>
                </select>
              </div>
            </div>
          </details>

          <div class="form-actions">
            <button type="submit" class="btn btn-primary">
              <%= if @editing_sink, do: "Update Sink", else: "Save Sink" %>
            </button>
            <%= if @editing_sink do %>
              <button type="button" phx-click="cancel_edit_sink" class="btn">Cancel</button>
            <% end %>
          </div>
        </form>

        <%= if @sinks != [] do %>
          <div class="table-wrap" style="margin-top: 1rem;">
            <table>
              <thead>
                <tr>
                  <th>Name</th>
                  <th>Format</th>
                  <th>Target</th>
                  <th>Status</th>
                  <th>Published / Dropped</th>
                  <th class="col-actions">Actions</th>
                </tr>
              </thead>
              <tbody>
                <%= for sink <- @sinks do %>
                  <% runtime = Map.get(@sink_statuses, sink.name, %{}) %>
                  <% status = if sink.enabled, do: Map.get(runtime, :status, :starting), else: :disabled %>
                  <tr>
                    <td class="mono"><%= sink.name %></td>
                    <td>
                      <span class="badge"><%= sink.type %></span>
                      <span class="badge"><%= sink.format %></span>
                    </td>
                    <td>
                      <div class="stack-meta">
                        <span class="mono"><%= sink.topic %></span>
                        <span class="stack-meta-sub mono"><%= Enum.join(sink.brokers, ", ") %></span>
                      </div>
                    </td>
                    <td>
                      <span class={"pill #{sink_status_pill_class(status)}"}><%= status %></span>
                    </td>
                    <td class="mono">
                      <%= Map.get(runtime, :published_count, 0) %> / <%= Map.get(runtime, :dropped_count, 0) %>
                    </td>
                    <td class="col-actions">
                      <div class="actions">
                        <button phx-click="toggle_sink" phx-value-name={sink.name} class="btn btn-sm">
                          <%= if sink.enabled, do: "Disable", else: "Enable" %>
                        </button>
                        <button phx-click="edit_sink" phx-value-name={sink.name} class="btn btn-sm">Edit</button>
                        <button phx-click="delete_sink" phx-value-name={sink.name} class="btn btn-sm btn-danger">Delete</button>
                      </div>
                    </td>
                  </tr>
                <% end %>
              </tbody>
            </table>
          </div>
        <% else %>
          <div class="empty-state">No prompt/response sinks configured yet.</div>
        <% end %>
      </section>
    </div>
    """
  end

  defp federated_auth_supported?(provider), do: provider in ["bedrock", "vertex"]

  defp federated_auth_label("bedrock"),
    do: "Use AWS STS / IAM role (IRSA, EKS Pod Identity, or EC2 IMDS) instead of static keys"

  defp federated_auth_label("vertex"),
    do: "Use GCP Workload Identity Federation (WIF / ADC) instead of a service account key file"

  defp federated_auth_hint("bedrock"),
    do:
      "No long-lived AWS access keys will be stored. Bedrock requests will authenticate using temporary STS credentials from the pod or instance IAM role."

  defp federated_auth_hint("vertex"),
    do:
      "No service account key file or static token will be stored. Vertex requests will authenticate using short-lived tokens from Workload Identity Federation / ADC."

  defp provider_credential_secrets("bedrock", %{"use_federated_auth" => "true"}),
    do: %{"auth_mode" => "sts"}

  defp provider_credential_secrets("vertex", %{"use_federated_auth" => "true"}),
    do: %{"auth_mode" => "wif"}

  defp provider_credential_secrets(_provider, params) do
    %{
      "auth_mode" => "static",
      "api_key" => params["api_key"],
      "aws_access_key_id" => params["aws_access_key_id"],
      "aws_secret_access_key" => params["aws_secret_access_key"],
      "aws_session_token" => params["aws_session_token"],
      "credentials_file" => params["credentials_file"],
      "access_token" => params["access_token"]
    }
  end

  defp sink_credential_secrets(params) do
    %{
      "sasl_mechanism" => params["sasl_mechanism"],
      "sasl_username" => params["sasl_username"],
      "sasl_password" => params["sasl_password"]
    }
  end

  defp api_key_placeholder(_provider, true), do: "Leave blank to keep existing"
  defp api_key_placeholder("anthropic", false), do: "sk-ant-..."
  defp api_key_placeholder("openrouter", false), do: "sk-or-..."
  defp api_key_placeholder("gemini", false), do: "AIza..."
  defp api_key_placeholder(_, false), do: "sk-..."

  defp sink_status_pill_class(:connected), do: "pill-ok"
  defp sink_status_pill_class(:retrying), do: "pill-warn"
  defp sink_status_pill_class(_), do: "pill-muted"

  defp parse_sink_endpoints(nil), do: []

  defp parse_sink_endpoints(raw) when is_binary(raw) do
    raw
    |> String.split(",")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp parse_sink_endpoints(list) when is_list(list), do: list

  defp sink_error_message(:invalid_sink_name),
    do: "Sink name must be 1-64 alphanumeric, dot, underscore, or hyphen characters"

  defp sink_error_message(:missing_brokers),
    do: "At least one broker endpoint (host:port) is required"

  defp sink_error_message({:invalid_broker, entry}),
    do: "Invalid broker endpoint #{entry}; expected host:port"

  defp sink_error_message(:missing_topic), do: "Topic is required"

  defp sink_error_message(:invalid_credentials_path),
    do: "TLS CA cert path must reside within the configured secrets directory"

  defp sink_error_message(:persistence_failed), do: "Could not save sink configuration"
  defp sink_error_message(_), do: "Unable to save sink configuration"

  defp classifier_provider("gemini", _current), do: :gemini
  defp classifier_provider("openrouter", _current), do: :openrouter
  defp classifier_provider("jev", _current), do: :jev
  defp classifier_provider(_, current), do: current

  defp classifier_default_model(:gemini), do: "gemini-decision-2"
  defp classifier_default_model(:openrouter), do: "google/gemini-decision-2"
  defp classifier_default_model(:jev), do: "jev-latest"

  defp classifier_credential_placeholder(:gemini), do: "gemini-default"
  defp classifier_credential_placeholder(:openrouter), do: "openrouter-default"
  defp classifier_credential_placeholder(:jev), do: "jev-default"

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
      provider_types: Credentials.provider_types(),
      sink_types: Credentials.sink_types(),
      provider_credentials: Credentials.list_provider_credentials(),
      sink_credentials: Credentials.list_sink_credentials(),
      sinks: Config.sinks(),
      sink_statuses: Sink.statuses(),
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
