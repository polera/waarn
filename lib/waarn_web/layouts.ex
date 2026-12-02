defmodule WaarnWeb.Layouts do
  use Phoenix.Component

  @admin_css_path Path.expand("../../priv/static/admin.css", __DIR__)
  @admin_js_path Path.expand("../../priv/static/admin.js", __DIR__)

  @external_resource @admin_css_path
  @external_resource @admin_js_path

  @admin_css_vsn :crypto.hash(:sha256, File.read!(@admin_css_path))
                 |> Base.encode16(case: :lower)
                 |> binary_part(0, 12)

  @admin_js_vsn :crypto.hash(:sha256, File.read!(@admin_js_path))
                |> Base.encode16(case: :lower)
                |> binary_part(0, 12)

  def root(assigns) do
    ~H"""
    <!DOCTYPE html>
    <html lang="en">
      <head>
        <meta charset="utf-8" />
        <meta name="viewport" content="width=device-width, initial-scale=1" />
        <meta name="csrf-token" content={Plug.CSRFProtection.get_csrf_token()} />
        <title>waarn admin</title>
        <link rel="icon" type="image/svg+xml" href="/assets/logo.svg" />
        <link phx-track-static rel="stylesheet" href={"/assets/admin.css?v=#{admin_css_vsn()}"} />
        <script defer src="/assets/phoenix/phoenix.min.js"></script>
        <script defer src="/assets/phoenix_live_view/phoenix_live_view.min.js"></script>
        <script defer phx-track-static src={"/assets/admin.js?v=#{admin_js_vsn()}"}></script>
      </head>
      <body>
        <%= @inner_content %>
      </body>
    </html>
    """
  end

  def app(assigns) do
    ~H"""
    <div class="shell">
      <nav class="topbar">
        <div class="brand">
          <a href="/" class="brand-link">
            <svg class="brand-mark" viewBox="0 0 5 5" width="20" height="20" shape-rendering="crispEdges" aria-hidden="true">
              <rect fill="currentColor" x="0" y="0" width="1" height="4" />
              <rect fill="currentColor" x="4" y="0" width="1" height="4" />
              <rect fill="currentColor" x="2" y="2" width="1" height="1" />
              <rect fill="currentColor" x="1" y="3" width="1" height="2" />
              <rect fill="currentColor" x="3" y="3" width="1" height="2" />
              <rect fill="var(--accent)" x="2" y="0" width="1" height="1" />
            </svg>
            <span>waarn</span>
          </a>
          <span class="badge">admin</span>
        </div>
        <div class="nav-links">
          <a href="/" class={nav_class(assigns[:active_tab], :dashboard)}>Dashboard</a>
          <%= unless assigns[:access_org_id] do %>
            <a href="/models" class={nav_class(assigns[:active_tab], :models)}>Models</a>
            <a href="/keys" class={nav_class(assigns[:active_tab], :keys)}>Keys</a>
          <% end %>
          <a href="/access" class={nav_class(assigns[:active_tab], :access)}>Access</a>
          <a href="/usage" class={nav_class(assigns[:active_tab], :usage)}>Usage</a>
          <%= unless assigns[:access_org_id] do %>
            <a href="/settings" class={nav_class(assigns[:active_tab], :settings)}>Settings</a>
            <a href="/swaggerui" target="_blank">Swagger UI</a>
            <a href="/metrics" target="_blank">Metrics</a>
          <% end %>
          <%= unless assigns[:open_dev_mode] do %>
            <form action="/logout" method="post" class="inline-form">
              <input type="hidden" name="_csrf_token" value={Plug.CSRFProtection.get_csrf_token()} />
              <button type="submit" class="btn-link">Sign out</button>
            </form>
          <% end %>
        </div>
      </nav>
      <%= if assigns[:open_dev_mode] do %>
        <div class="dev-banner">Open dev mode (WAARN_MASTER_KEY is unset)</div>
      <% end %>
      <main class="container">
        <%= @inner_content %>
      </main>
    </div>
    """
  end

  defp nav_class(active, tab) when active == tab, do: "nav-link active"
  defp nav_class(_, _), do: "nav-link"

  defp admin_css_vsn, do: @admin_css_vsn
  defp admin_js_vsn, do: @admin_js_vsn
end
