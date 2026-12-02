defmodule WaarnWeb.SessionHTML do
  use Phoenix.Component

  def new(assigns) do
    ~H"""
    <div class="login-wrap">
      <div class="card login-card">
        <h1>waarn admin</h1>
        <p class="muted">Sign in with your master key or an administrator API key.</p>
        <%= if @error do %>
          <div class="alert alert-error"><%= @error %></div>
        <% end %>
        <form action="/login" method="post">
          <input type="hidden" name="_csrf_token" value={@csrf_token} />
          <label for="master_key">Master Key or Administrator API Key</label>
          <input id="master_key" name="master_key" type="password" required autofocus placeholder="sk-..." />
          <button type="submit" class="btn btn-primary">Sign In</button>
        </form>
      </div>
    </div>
    """
  end
end
