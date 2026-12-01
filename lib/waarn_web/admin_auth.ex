defmodule WaarnWeb.AdminAuth do
  import Phoenix.Component
  import Phoenix.LiveView

  alias Waarn.Auth

  @session_max_age 86_400

  def on_mount(:ensure_authenticated, _params, session, socket) do
    cond do
      not Auth.auth_required?() ->
        {:cont, assign(socket, admin_authenticated: true, open_dev_mode: true)}

      valid_session?(session) ->
        {:cont, assign(socket, admin_authenticated: true, open_dev_mode: false)}

      true ->
        {:halt, redirect(socket, to: "/login")}
    end
  end

  defp valid_session?(session) do
    expected_fp = Auth.master_key_fingerprint()
    fp = session["admin_key_fp"]
    auth_at = session["admin_auth_at"]
    now = System.system_time(:second)

    session["admin_authenticated"] == true and
      is_binary(expected_fp) and
      is_binary(fp) and
      Plug.Crypto.secure_compare(fp, expected_fp) and
      is_integer(auth_at) and
      now - auth_at <= @session_max_age
  end
end
