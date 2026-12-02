defmodule WaarnWeb.Plugs.OpsAuthPlug do
  import Plug.Conn

  alias Waarn.Auth

  def init(opts), do: opts

  def call(conn, opts) do
    if Auth.auth_required?() do
      allow_metrics_token = Keyword.get(opts, :allow_metrics_token, false)

      if valid_session?(conn) or valid_bearer?(conn, allow_metrics_token) do
        conn
      else
        conn
        |> put_resp_content_type("application/json")
        |> send_resp(
          401,
          Jason.encode!(%{
            error: %{type: "authentication_error", message: "authentication required"}
          })
        )
        |> halt()
      end
    else
      conn
    end
  end

  defp valid_session?(conn) do
    conn = fetch_session(conn)
    WaarnWeb.AdminAuth.valid_session?(get_session(conn))
  end

  defp valid_bearer?(conn, allow_metrics_token) do
    case extract_bearer(conn) do
      nil ->
        false

      token ->
        case Auth.authenticate_admin(token) do
          {:ok, _} ->
            true

          _ ->
            allow_metrics_token and valid_metrics_token?(token)
        end
    end
  end

  defp valid_metrics_token?(token) do
    case Application.get_env(:waarn, :ops_metrics_token) do
      expected when is_binary(expected) and expected != "" ->
        Plug.Crypto.secure_compare(
          :crypto.hash(:sha256, token),
          :crypto.hash(:sha256, expected)
        )

      _ ->
        false
    end
  end

  defp extract_bearer(conn) do
    case get_req_header(conn, "authorization") do
      ["Bearer " <> token | _] -> String.trim(token)
      ["bearer " <> token | _] -> String.trim(token)
      _ -> nil
    end
  end
end
