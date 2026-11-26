defmodule WarnWeb.SettingsLive do
  use Phoenix.LiveView

  alias Warn.{Cache, Config}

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
            <label>Max Tokens Ceiling (blank = disabled)</label>
            <input name="max_tokens_limit" type="number" value={@max_tokens_limit} placeholder="4096" />
            <label>PII Redaction (email, SSN, credit card)</label>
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
      max_tokens_limit: max_tokens_limit,
      pii_enabled: pii_enabled
    )
  end
end
