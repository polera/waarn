defmodule Waarn.Security do
  import Bitwise

  @audio_content_type_regex ~r/\Aaudio\/[a-z0-9.+-]+\z/i

  def allow_private_upstreams? do
    Application.get_env(:waarn, :allow_private_upstreams, false)
  end

  def put_allow_private_upstreams(val) when is_boolean(val) do
    Application.put_env(:waarn, :allow_private_upstreams, val)
  end

  def secrets_dir do
    Application.get_env(:waarn, :secrets_dir, "/secrets")
  end

  def validate_upstream_url(nil), do: :ok
  def validate_upstream_url(""), do: :ok

  def validate_upstream_url(url) when is_binary(url) do
    uri = URI.parse(String.trim(url))
    allow_private = allow_private_upstreams?()

    with :ok <- validate_scheme(uri.scheme, allow_private),
         :ok <- validate_userinfo(uri.userinfo),
         {:ok, host} <- extract_host(uri.host),
         :ok <- validate_host(host, allow_private) do
      :ok
    end
  end

  def validate_upstream_url(_), do: {:error, :invalid_upstream_url}

  def validate_credentials_path(nil), do: :ok
  def validate_credentials_path(""), do: :ok

  def validate_credentials_path(path) when is_binary(path) do
    if String.contains?(path, <<0>>) do
      {:error, :invalid_credentials_path}
    else
      base_dir = Path.expand(secrets_dir())
      expanded = Path.expand(path)

      if expanded == base_dir or String.starts_with?(expanded, base_dir <> "/") do
        {:ok, expanded}
      else
        {:error, :invalid_credentials_path}
      end
    end
  end

  def validate_credentials_path(_), do: {:error, :invalid_credentials_path}

  def sanitize_audio_content_type(ct, fallback \\ "audio/mpeg")

  def sanitize_audio_content_type(ct, fallback) when is_binary(ct) do
    base = ct |> String.split(";", parts: 2) |> List.first() |> String.trim()

    if Regex.match?(@audio_content_type_regex, base) do
      base
    else
      fallback
    end
  end

  def sanitize_audio_content_type(_, fallback), do: fallback

  defp validate_scheme("https", _allow_private), do: :ok
  defp validate_scheme("http", true), do: :ok
  defp validate_scheme(_, _), do: {:error, :insecure_upstream_scheme}

  defp validate_userinfo(nil), do: :ok
  defp validate_userinfo(""), do: :ok
  defp validate_userinfo(_), do: {:error, :invalid_upstream_url}

  defp extract_host(host) when is_binary(host) and host != "", do: {:ok, host}
  defp extract_host(_), do: {:error, :invalid_upstream_url}

  defp validate_host(_host, true), do: :ok

  defp validate_host(host, false) do
    lower = String.downcase(host)

    if lower in ["localhost", "metadata.google.internal", "metadata"] or
         String.ends_with?(lower, ".localhost") or
         String.ends_with?(lower, ".internal") do
      {:error, :blocked_upstream_host}
    else
      host_charlist = String.to_charlist(host)

      case :inet.parse_address(host_charlist) do
        {:ok, ip} ->
          validate_ip(ip)

        {:error, _} ->
          resolve_and_validate(host_charlist)
      end
    end
  end

  defp resolve_and_validate(host_charlist) do
    v4 =
      case :inet.getaddrs(host_charlist, :inet) do
        {:ok, addrs} -> addrs
        _ -> []
      end

    v6 =
      case :inet.getaddrs(host_charlist, :inet6) do
        {:ok, addrs} -> addrs
        _ -> []
      end

    case v4 ++ v6 do
      [] ->
        :ok

      addrs ->
        if Enum.all?(addrs, &(validate_ip(&1) == :ok)) do
          :ok
        else
          {:error, :blocked_upstream_host}
        end
    end
  end

  defp validate_ip({0, _, _, _}), do: {:error, :blocked_upstream_host}
  defp validate_ip({10, _, _, _}), do: {:error, :blocked_upstream_host}
  defp validate_ip({100, b, _, _}) when b in 64..127, do: {:error, :blocked_upstream_host}
  defp validate_ip({127, _, _, _}), do: {:error, :blocked_upstream_host}
  defp validate_ip({169, 254, _, _}), do: {:error, :blocked_upstream_host}
  defp validate_ip({172, b, _, _}) when b in 16..31, do: {:error, :blocked_upstream_host}
  defp validate_ip({192, 168, _, _}), do: {:error, :blocked_upstream_host}
  defp validate_ip({a, _, _, _}) when a >= 224, do: {:error, :blocked_upstream_host}
  defp validate_ip({_, _, _, _}), do: :ok

  defp validate_ip({0, 0, 0, 0, 0, 0, 0, 0}), do: {:error, :blocked_upstream_host}
  defp validate_ip({0, 0, 0, 0, 0, 0, 0, 1}), do: {:error, :blocked_upstream_host}

  defp validate_ip({0, 0, 0, 0, 0, 0xFFFF, hi, lo}) do
    validate_ip({hi >>> 8, hi &&& 0xFF, lo >>> 8, lo &&& 0xFF})
  end

  defp validate_ip({a, _, _, _, _, _, _, _}) when (a &&& 0xFE00) == 0xFC00,
    do: {:error, :blocked_upstream_host}

  defp validate_ip({a, _, _, _, _, _, _, _}) when (a &&& 0xFFC0) == 0xFE80,
    do: {:error, :blocked_upstream_host}

  defp validate_ip({a, _, _, _, _, _, _, _}) when (a &&& 0xFF00) == 0xFF00,
    do: {:error, :blocked_upstream_host}

  defp validate_ip({_, _, _, _, _, _, _, _}), do: :ok
end
