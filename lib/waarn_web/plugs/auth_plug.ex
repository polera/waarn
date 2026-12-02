defmodule WaarnWeb.Plugs.AuthPlug do
  import Plug.Conn

  alias Waarn.{Auth, Budget, RateLimit}

  def init(opts), do: opts

  def call(conn, opts) do
    mode = Keyword.get(opts, :mode, :proxy)
    token = extract_token(conn)

    case mode do
      :admin -> handle_admin(conn, token)
      :user_admin -> handle_user_admin(conn, token)
      :report -> handle_report(conn, token)
      :proxy -> handle_proxy(conn, token)
    end
  end

  defp handle_admin(conn, token) do
    case Auth.authenticate_admin(token) do
      {:ok, principal} ->
        assign(conn, :waarn_principal, principal)

      {:error, :forbidden} ->
        halt_json(conn, 403, "forbidden", "global administrator required")

      {:error, reason} when reason in [:state_sync_unavailable, :key_sync_unavailable] ->
        halt_json(conn, 503, "service_unavailable", "cluster state is unavailable")

      {:error, _} ->
        halt_json(conn, 401, "authentication_error", "invalid or missing api key")
    end
  end

  defp handle_user_admin(conn, token) do
    result =
      if Auth.auth_required?(), do: Auth.authenticate(token), else: Auth.authenticate_admin(token)

    case result do
      {:ok, %{type: :master} = principal} ->
        conn
        |> assign(:waarn_principal, principal)
        |> assign(:waarn_user_scope, :all)

      {:ok, principal} ->
        cond do
          not Waarn.StateSync.ready?() ->
            halt_json(conn, 503, "service_unavailable", "cluster state is unavailable")

          Auth.global_admin?(principal) ->
            conn
            |> assign(:waarn_principal, principal)
            |> assign(:waarn_user_scope, :all)

          id = Auth.organization_admin_id(principal) ->
            conn
            |> assign(:waarn_principal, principal)
            |> assign(:waarn_user_scope, {:organization, id})

          true ->
            halt_json(conn, 403, "forbidden", "organization administrator required")
        end

      {:error, :key_sync_unavailable} ->
        halt_json(conn, 503, "service_unavailable", "virtual key state is unavailable")

      {:error, _} ->
        halt_json(conn, 401, "authentication_error", "invalid or missing api key")
    end
  end

  defp handle_report(conn, token) do
    with true <- Waarn.StateSync.ready?(),
         {:ok, principal} <- Auth.authenticate(token) do
      assign(conn, :waarn_principal, principal)
    else
      false ->
        halt_json(conn, 503, "service_unavailable", "cluster state is unavailable")

      {:error, :key_sync_unavailable} ->
        halt_json(conn, 503, "service_unavailable", "virtual key state is unavailable")

      {:error, _} ->
        halt_json(conn, 401, "authentication_error", "invalid or missing api key")
    end
  end

  defp handle_proxy(conn, token) do
    if not Waarn.StateSync.ready?() do
      halt_json(conn, 503, "service_unavailable", "cluster state is unavailable")
    else
      with {:ok, principal} <- Auth.authenticate(token),
           :ok <- maybe_authorize_model(principal, conn.params["model"]),
           :ok <- Budget.check_budget(principal),
           :ok <- RateLimit.check_limits(principal) do
        assign(conn, :waarn_principal, principal)
      else
        {:error, :missing_api_key} ->
          halt_json(conn, 401, "authentication_error", "missing api key")

        {:error, :key_sync_unavailable} ->
          halt_json(conn, 503, "service_unavailable", "virtual key state is unavailable")

        {:error, :invalid_api_key} ->
          halt_json(conn, 401, "authentication_error", "invalid api key")

        {:error, :api_key_expired} ->
          halt_json(conn, 401, "authentication_error", "api key expired")

        {:error, :model_not_allowed} ->
          halt_json(conn, 403, "permission_error", "model not allowed for this api key")

        {:error, :budget_exceeded} ->
          halt_json(conn, 429, "budget_exceeded", "budget limit exceeded")

        {:error, {:rate_limited, limit_type, retry_after}} ->
          conn
          |> put_resp_header("retry-after", Integer.to_string(retry_after))
          |> halt_json(429, "rate_limit_error", "#{limit_type} rate limit exceeded")
      end
    end
  end

  defp maybe_authorize_model(_principal, nil), do: :ok
  defp maybe_authorize_model(principal, model), do: Auth.authorize_model(principal, model)

  defp extract_token(conn) do
    case get_req_header(conn, "authorization") do
      [header | _] ->
        extract_bearer_token(header) || extract_api_key_header(conn)

      _ ->
        extract_api_key_header(conn)
    end
  end

  defp extract_bearer_token(header) when is_binary(header) do
    case String.split(String.trim(header), ~r/\s+/, parts: 2) do
      [scheme, token] ->
        if String.downcase(scheme) == "bearer" do
          trimmed = String.trim(token)
          if trimmed == "", do: nil, else: trimmed
        else
          nil
        end

      _ ->
        nil
    end
  end

  defp extract_api_key_header(conn) do
    case get_req_header(conn, "x-api-key") do
      [token | _] ->
        trimmed = String.trim(token)
        if trimmed == "", do: nil, else: trimmed

      _ ->
        nil
    end
  end

  defp halt_json(conn, status, type, message) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(%{error: %{type: type, message: message}}))
    |> halt()
  end
end
