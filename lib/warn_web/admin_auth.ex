defmodule WarnWeb.AdminAuth do
  import Phoenix.Component
  import Phoenix.LiveView

  alias Warn.Auth

  def on_mount(:ensure_authenticated, _params, session, socket) do
    cond do
      not Auth.auth_required?() ->
        {:cont, assign(socket, admin_authenticated: true, open_dev_mode: true)}

      session["admin_authenticated"] == true ->
        {:cont, assign(socket, admin_authenticated: true, open_dev_mode: false)}

      true ->
        {:halt, redirect(socket, to: "/login")}
    end
  end
end
