defmodule WarnWeb.SettingsLive do
  use Phoenix.LiveView

  alias Warn.{Cache, Config, Credentials}

  @impl true
  def mount(_params, _session, socket) do
    {:ok, socket |> assign(active_tab: :settings, notice: nil) |> reload()}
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
      secrets = %{
        "api_key" => params["api_key"],
        "aws_access_key_id" => params["aws_access_key_id"],
        "aws_secret_access_key" => params["aws_secret_access_key"],
        "credentials_file" => params["credentials_file"]
      }

      {:ok, _} = Credentials.put_credential(name, provider, secrets)
      {:noreply, socket |> assign(notice: "Credential #{name} saved") |> reload()}
    else
      {:noreply, assign(socket, notice: "Credential name is required")}
    end
  end

  @impl true
  def handle_event("delete_credential", %{"name" => name}, socket) do
    :ok = Credentials.delete_credential(name)
    {:noreply, socket |> assign(notice: "Credential #{name} deleted") |> reload()}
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
        <div class="card"><%= @notice %></div>
      <% end %>

      <div class="form-grid">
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
            <div style="margin-top: 0.9rem; display: flex; gap: 0.5rem;">
              <button type="submit" class="btn btn-primary" style="margin-top: 0;">Save Cache</button>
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
            <button type="submit" class="btn btn-primary">Save Guardrails</button>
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
            <button type="submit" class="btn btn-primary">Save Classifier</button>
          </form>
        </section>
      </div>

      <section class="card">
        <h2>Provider Credentials</h2>
        <form phx-submit="save_credential">
          <div class="form-grid">
            <div>
              <label>Name</label>
              <input name="name" required placeholder="openai-default" />
            </div>
            <div>
              <label>Provider</label>
              <select name="provider">
                <option value="openai">openai</option>
                <option value="vertex">vertex</option>
                <option value="anthropic">anthropic</option>
                <option value="bedrock">bedrock</option>
                <option value="jev">jev</option>
              </select>
            </div>
            <div>
              <label>API Key</label>
              <input name="api_key" type="password" placeholder="sk-..." />
            </div>
            <div>
              <label>AWS Access Key ID</label>
              <input name="aws_access_key_id" placeholder="AKIA..." />
            </div>
            <div>
              <label>AWS Secret Access Key</label>
              <input name="aws_secret_access_key" type="password" />
            </div>
            <div>
              <label>GCP Credentials Path</label>
              <input name="credentials_file" placeholder="/secrets/gcp.json" />
            </div>
          </div>
          <button type="submit" class="btn btn-primary">Save Credential</button>
        </form>

        <%= if @credentials != [] do %>
          <table style="margin-top: 1rem;">
            <thead>
              <tr>
                <th>Name</th>
                <th>Provider</th>
                <th>Preview</th>
                <th>Actions</th>
              </tr>
            </thead>
            <tbody>
              <%= for cred <- @credentials do %>
                <tr>
                  <td class="mono"><%= cred.name %></td>
                  <td><%= cred.provider %></td>
                  <td class="mono"><%= cred.key_preview %></td>
                  <td>
                    <button phx-click="delete_credential" phx-value-name={cred.name} class="btn">Delete</button>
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
