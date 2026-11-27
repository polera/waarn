defmodule WarnWeb.SettingsLive do
  use Phoenix.LiveView

  alias Warn.{Cache, Config, Credentials}

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(active_tab: :settings, editing_credential: nil, notice: nil)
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

    Config.put_cache_settings(%{enabled: enabled, ttl_seconds: ttl})
    {:noreply, socket |> assign(notice: "Cache settings updated") |> reload()}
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

    Config.put_guardrails(Enum.reverse(guardrails))
    {:noreply, socket |> assign(notice: "Guardrails updated") |> reload()}
  end

  @impl true
  def handle_event("save_classifier", params, socket) do
    current = Config.classifier_settings()

    timeout =
      case Integer.parse(to_string(params["timeout_ms"] || "750")) do
        {n, _} when n > 0 -> n
        _ -> 750
      end

    Config.put_classifier_settings(%{
      current
      | enabled: params["enabled"] == "true",
        model: String.trim(params["model"] || current.model),
        timeout_ms: timeout
    })

    {:noreply, socket |> assign(notice: "Jev classifier settings updated") |> reload()}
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
                <%= for provider <- ["openai", "vertex", "anthropic", "bedrock", "jev"] do %>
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

    assign(socket,
      cache: Config.cache_settings(),
      classifier: Config.classifier_settings(),
      credentials: Credentials.list_credentials(),
      max_tokens_limit: max_tokens_limit,
      pii_enabled: pii_enabled
    )
  end
end
