defmodule WaarnWeb.SessionController do
  use Phoenix.Controller, formats: [:html]

  alias Waarn.{Audit, Auth, RateLimit}

  def new(conn, _params) do
    cond do
      not Auth.auth_required?() or valid_admin_session?(conn) ->
        redirect(conn, to: "/")

      WaarnWeb.AdminAuth.organization_id(get_session(conn)) ->
        redirect(conn, to: "/access")

      true ->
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
        case login_scope(String.trim(key)) do
          {:ok, :master} ->
            Audit.log("admin.login_success", %{ip: client_ip})

            conn
            |> start_session()
            |> put_session(:admin_authenticated, true)
            |> put_session(:admin_key_fp, Auth.master_key_fingerprint())
            |> redirect(to: "/")

          {:ok, {:global, key_id, user_id}} ->
            Audit.log("admin.login_success", %{ip: client_ip})

            conn
            |> start_session()
            |> put_session(:global_admin_identity, [key_id, user_id])
            |> redirect(to: "/")

          {:ok, {:organization, key_id, user_id, org_id}} ->
            Audit.log("admin.login_success", %{ip: client_ip})

            conn
            |> start_session()
            |> put_session(:org_admin_identity, [key_id, user_id, org_id])
            |> redirect(to: "/access")

          {:error, _} ->
            Audit.warn("admin.login_failed", %{ip: client_ip})

            conn
            |> put_status(401)
            |> put_view(html: WaarnWeb.SessionHTML)
            |> render(:new,
              error: "Invalid master key or administrator API key",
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

  defp login_scope(key) do
    case Auth.authenticate(key) do
      {:ok, %{type: :master}} ->
        {:ok, :master}

      {:ok, %{id: id, user_id: user_id} = principal} ->
        cond do
          not Waarn.StateSync.ready?() ->
            {:error, :state_sync_unavailable}

          Auth.global_admin?(principal) ->
            {:ok, {:global, id, user_id}}

          org_id = Auth.organization_admin_id(principal) ->
            {:ok, {:organization, id, user_id, org_id}}

          true ->
            {:error, :forbidden}
        end

      error ->
        error
    end
  end

  defp start_session(conn) do
    conn
    |> configure_session(renew: true)
    |> clear_session()
    |> put_session(:admin_auth_at, System.system_time(:second))
  end

  defp valid_admin_session?(conn), do: WaarnWeb.AdminAuth.valid_session?(get_session(conn))

  defp format_ip(ip) when is_tuple(ip), do: ip |> :inet.ntoa() |> to_string()
  defp format_ip(_), do: "unknown"
end
