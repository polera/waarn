defmodule WaarnWeb.AdminAuth do
  import Phoenix.Component
  import Phoenix.LiveView

  alias Waarn.Auth

  @session_max_age 86_400

  def on_mount(mode, _params, session, socket) do
    cond do
      not Auth.auth_required?() ->
        {:cont,
         socket
         |> assign(admin_authenticated: true, open_dev_mode: true, access_org_id: nil)
         |> revalidation_hooks(session, :open)}

      valid_session?(session) ->
        {:cont,
         socket
         |> assign(admin_authenticated: true, open_dev_mode: false, access_org_id: nil)
         |> revalidation_hooks(session, :admin)}

      org_id = organization_id(session) ->
        if mode == :ensure_access_authenticated do
          {:cont,
           socket
           |> assign(admin_authenticated: false, open_dev_mode: false, access_org_id: org_id)
           |> revalidation_hooks(session, {:organization, org_id})}
        else
          {:halt, redirect(socket, to: "/access")}
        end

      true ->
        {:halt, redirect(socket, to: "/login")}
    end
  end

  def organization_id(%{
        "org_admin_identity" => [key_id, user_id, org_id],
        "admin_auth_at" => auth_at
      })
      when is_binary(key_id) and is_binary(user_id) and is_binary(org_id) do
    with true <- fresh?(auth_at),
         true <- Waarn.StateSync.ready?(),
         {:ok, %{id: ^key_id, user_id: ^user_id} = key} <- Auth.get_key_info(key_id),
         true <- unexpired?(key),
         ^org_id <- Auth.organization_admin_id(key) do
      org_id
    else
      _ -> nil
    end
  end

  def organization_id(_session), do: nil

  defp revalidation_hooks(socket, session, scope) do
    socket
    |> attach_hook(:admin_auth_params, :handle_params, fn _params, _uri, socket ->
      revalidate_access(socket, session, scope)
    end)
    |> attach_hook(:admin_auth_event, :handle_event, fn _event, _params, socket ->
      revalidate_access(socket, session, scope)
    end)
    |> attach_hook(:admin_auth_info, :handle_info, fn _message, socket ->
      revalidate_access(socket, session, scope)
    end)
  end

  defp revalidate_access(socket, session, scope) do
    valid =
      case scope do
        :open -> not Auth.auth_required?()
        :admin -> Auth.auth_required?() and valid_session?(session)
        {:organization, org_id} -> Auth.auth_required?() and organization_id(session) == org_id
      end

    if valid, do: {:cont, socket}, else: {:halt, redirect(socket, to: "/login")}
  end

  defp valid_global_session?(%{
         "global_admin_identity" => [key_id, user_id],
         "admin_auth_at" => auth_at
       })
       when is_binary(key_id) and is_binary(user_id) do
    with true <- fresh?(auth_at),
         true <- Waarn.StateSync.ready?(),
         {:ok, %{id: ^key_id, user_id: ^user_id} = key} <- Auth.get_key_info(key_id),
         true <- unexpired?(key),
         true <- Auth.global_admin?(key) do
      true
    else
      _ -> false
    end
  end

  defp valid_global_session?(_session), do: false

  defp unexpired?(%{expires_at: %DateTime{} = expires_at}),
    do: DateTime.compare(expires_at, DateTime.utc_now()) == :gt

  defp unexpired?(%{expires_at: nil}), do: true
  defp unexpired?(_), do: false

  def valid_session?(session) do
    valid_master_session?(session) or valid_global_session?(session)
  end

  defp valid_master_session?(session) do
    expected_fp = Auth.master_key_fingerprint()
    fp = session["admin_key_fp"]

    session["admin_authenticated"] == true and
      is_binary(expected_fp) and
      is_binary(fp) and
      Plug.Crypto.secure_compare(fp, expected_fp) and
      fresh?(session["admin_auth_at"])
  end

  defp fresh?(auth_at) when is_integer(auth_at),
    do: (System.system_time(:second) - auth_at) in 0..@session_max_age

  defp fresh?(_), do: false
end
