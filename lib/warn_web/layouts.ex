defmodule WarnWeb.Layouts do
  use Phoenix.Component

  def root(assigns) do
    ~H"""
    <!DOCTYPE html>
    <html lang="en">
      <head>
        <meta charset="utf-8" />
        <meta name="viewport" content="width=device-width, initial-scale=1" />
        <meta name="csrf-token" content={Plug.CSRFProtection.get_csrf_token()} />
        <title>warn admin</title>
        <link rel="stylesheet" href="/assets/admin.css" />
        <script defer src="/assets/phoenix/phoenix.min.js"></script>
        <script defer src="/assets/phoenix_live_view/phoenix_live_view.min.js"></script>
        <script defer src="/assets/admin.js"></script>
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
          <a href="/">warn</a>
          <span class="badge">admin</span>
        </div>
        <div class="nav-links">
          <a href="/" class={nav_class(assigns[:active_tab], :dashboard)}>Dashboard</a>
          <a href="/models" class={nav_class(assigns[:active_tab], :models)}>Models</a>
          <a href="/keys" class={nav_class(assigns[:active_tab], :keys)}>Keys</a>
          <a href="/access" class={nav_class(assigns[:active_tab], :access)}>Access</a>
          <a href="/usage" class={nav_class(assigns[:active_tab], :usage)}>Usage</a>
          <a href="/settings" class={nav_class(assigns[:active_tab], :settings)}>Settings</a>
          <a href="/swaggerui" target="_blank">Swagger UI</a>
          <a href="/metrics" target="_blank">Metrics</a>
          <%= unless assigns[:open_dev_mode] do %>
            <form action="/logout" method="post" class="inline-form">
              <input type="hidden" name="_csrf_token" value={Plug.CSRFProtection.get_csrf_token()} />
              <button type="submit" class="btn-link">Sign out</button>
            </form>
          <% end %>
        </div>
      </nav>
      <%= if assigns[:open_dev_mode] do %>
        <div class="dev-banner">Open dev mode (WARN_MASTER_KEY is unset)</div>
      <% end %>
      <main class="container">
        <%= @inner_content %>
      </main>
    </div>
    """
  end

  defp nav_class(active, tab) when active == tab, do: "nav-link active"
  defp nav_class(_, _), do: "nav-link"
end
