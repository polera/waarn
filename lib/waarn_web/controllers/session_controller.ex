defmodule WaarnWeb.SessionController do
  use Phoenix.Controller, formats: [:html]

  alias Waarn.{Audit, Auth, RateLimit}

  def new(conn, _params) do
    if not Auth.auth_required?() or valid_admin_session?(conn) do
      redirect(conn, to: "/")
    else
      conn
      |> put_view(html: WaarnWeb.SessionHTML)
      |> render(:new, error: nil, csrf_token: Plug.CSRFProtection.get_csrf_token())
    end
  end

  def create(conn, %{"master_key" => key}) do
    client_ip = format_ip(conn.remote_ip)

    case RateLimit.check_login_rate(client_ip) do
      {:error, {:rate_limited, :login, retry_after}} ->
        Audit.warn("admin.login_rate_limited", %{ip: client_ip})

        conn
        |> put_resp_header("retry-after", Integer.to_string(retry_after))
        |> put_status(429)
        |> put_view(html: WaarnWeb.SessionHTML)
        |> render(:new,
          error: "Too many login attempts. Please wait and try again.",
          csrf_token: Plug.CSRFProtection.get_csrf_token()
        )

      :ok ->
        case Auth.authenticate_admin(String.trim(key)) do
          {:ok, _principal} ->
            Audit.log("admin.login_success", %{ip: client_ip})

            conn
            |> configure_session(renew: true)
            |> put_session(:admin_authenticated, true)
            |> put_session(:admin_key_fp, Auth.master_key_fingerprint())
            |> put_session(:admin_auth_at, System.system_time(:second))
            |> redirect(to: "/")

          {:error, _} ->
            Audit.warn("admin.login_failed", %{ip: client_ip})

            conn
            |> put_status(401)
            |> put_view(html: WaarnWeb.SessionHTML)
            |> render(:new,
              error: "Invalid master key",
              csrf_token: Plug.CSRFProtection.get_csrf_token()
            )
        end
    end
  end

  def create(conn, _params) do
    conn
    |> put_status(400)
    |> put_view(html: WaarnWeb.SessionHTML)
    |> render(:new,
      error: "Master key is required",
      csrf_token: Plug.CSRFProtection.get_csrf_token()
    )
  end

  def delete(conn, _params) do
    Audit.log("admin.logout", %{ip: format_ip(conn.remote_ip)})

    conn
    |> configure_session(drop: true)
    |> redirect(to: "/login")
  end

  defp valid_admin_session?(conn) do
    expected_fp = Auth.master_key_fingerprint()
    fp = get_session(conn, :admin_key_fp)
    auth_at = get_session(conn, :admin_auth_at)

    get_session(conn, :admin_authenticated) == true and
      is_binary(expected_fp) and
      is_binary(fp) and
      Plug.Crypto.secure_compare(fp, expected_fp) and
      is_integer(auth_at) and
      System.system_time(:second) - auth_at <= 86_400
  end

  defp format_ip(ip) when is_tuple(ip), do: ip |> :inet.ntoa() |> to_string()
  defp format_ip(_), do: "unknown"
end
