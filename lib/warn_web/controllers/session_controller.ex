defmodule WarnWeb.SessionController do
  use Phoenix.Controller, formats: [:html]

  alias Warn.Auth

  def new(conn, _params) do
    if not Auth.auth_required?() or get_session(conn, :admin_authenticated) == true do
      redirect(conn, to: "/")
    else
      conn
      |> put_view(html: WarnWeb.SessionHTML)
      |> render(:new, error: nil, csrf_token: Plug.CSRFProtection.get_csrf_token())
    end
  end

  def create(conn, %{"master_key" => key}) do
    case Auth.authenticate_admin(String.trim(key)) do
      {:ok, _principal} ->
        conn
        |> put_session(:admin_authenticated, true)
        |> redirect(to: "/")

      {:error, _} ->
        conn
        |> put_status(401)
        |> put_view(html: WarnWeb.SessionHTML)
        |> render(:new,
          error: "Invalid master key",
          csrf_token: Plug.CSRFProtection.get_csrf_token()
        )
    end
  end

  def delete(conn, _params) do
    conn
    |> configure_session(drop: true)
    |> redirect(to: "/login")
  end
end
