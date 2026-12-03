defmodule WaarnWeb.RemoteIp do
  import Bitwise

  def client_ip(%Plug.Conn{remote_ip: remote_ip} = conn) when is_tuple(remote_ip) do
    trusted_cidrs =
      :waarn
      |> Application.get_env(:trusted_proxy_cidrs, [])
      |> parse_cidrs()

    if trusted_cidrs != [] and in_cidrs?(remote_ip, trusted_cidrs) do
      conn
      |> forwarded_ips()
      |> resolve_untrusted(trusted_cidrs, remote_ip)
      |> format_ip()
    else
      format_ip(remote_ip)
    end
  end

  def client_ip(_conn), do: "unknown"

  def parse_cidrs(cidrs) when is_binary(cidrs) do
    cidrs
    |> String.split(",", trim: true)
    |> parse_cidrs()
  end

  def parse_cidrs(cidrs) when is_list(cidrs) do
    Enum.flat_map(cidrs, fn entry ->
      case parse_cidr(entry) do
        {:ok, cidr} -> [cidr]
        :error -> []
      end
    end)
  end

  def parse_cidrs(_), do: []

  defp parse_cidr({ip, prefix}) when is_tuple(ip) and is_integer(prefix) do
    cond do
      valid_ipv4?(ip) and prefix >= 0 and prefix <= 32 -> {:ok, {ip, prefix}}
      valid_ipv6?(ip) and prefix >= 0 and prefix <= 128 -> {:ok, {ip, prefix}}
      true -> :error
    end
  end

  defp parse_cidr(cidr) when is_binary(cidr) do
    case String.split(String.trim(cidr), "/") do
      [""] ->
        :error

      [ip_str] ->
        case parse_ip(ip_str) do
          {:ok, ip} when tuple_size(ip) == 4 -> {:ok, {ip, 32}}
          {:ok, ip} when tuple_size(ip) == 8 -> {:ok, {ip, 128}}
          :error -> :error
        end

      [ip_str, prefix_str] ->
        with {:ok, ip} <- parse_ip(ip_str),
             {prefix, ""} <- Integer.parse(String.trim(prefix_str)) do
          parse_cidr({ip, prefix})
        else
          _ -> :error
        end

      _ ->
        :error
    end
  end

  defp parse_cidr(_), do: :error

  defp forwarded_ips(conn) do
    conn
    |> Plug.Conn.get_req_header("x-forwarded-for")
    |> Enum.flat_map(&String.split(&1, ","))
    |> Enum.map(&String.trim/1)
    |> Enum.reverse()
  end

  defp resolve_untrusted([], _trusted_cidrs, fallback), do: fallback

  defp resolve_untrusted([raw | rest], trusted_cidrs, fallback) do
    case parse_ip(raw) do
      {:ok, ip} ->
        if in_cidrs?(ip, trusted_cidrs) do
          resolve_untrusted(rest, trusted_cidrs, fallback)
        else
          ip
        end

      :error ->
        fallback
    end
  end

  defp in_cidrs?(ip, cidrs) do
    normalized = normalize_ip(ip)
    Enum.any?(cidrs, &in_cidr?(normalized, &1))
  end

  defp in_cidr?(ip, {net_ip, prefix}) when tuple_size(ip) == 4 and tuple_size(net_ip) == 4 do
    match_prefix?(ipv4_to_int(ip), ipv4_to_int(net_ip), 32, prefix)
  end

  defp in_cidr?(ip, {net_ip, prefix}) when tuple_size(ip) == 8 and tuple_size(net_ip) == 8 do
    match_prefix?(ipv6_to_int(ip), ipv6_to_int(net_ip), 128, prefix)
  end

  defp in_cidr?(_, _), do: false

  defp match_prefix?(_ip_int, _net_int, _bits, 0), do: true

  defp match_prefix?(ip_int, net_int, bits, prefix) do
    shift = bits - prefix
    ip_int >>> shift == net_int >>> shift
  end

  defp normalize_ip({0, 0, 0, 0, 0, 0xFFFF, hi, lo}) do
    {hi >>> 8, hi &&& 0xFF, lo >>> 8, lo &&& 0xFF}
  end

  defp normalize_ip(ip), do: ip

  defp ipv4_to_int({a, b, c, d}) do
    a <<< 24 ||| b <<< 16 ||| c <<< 8 ||| d
  end

  defp ipv6_to_int({a, b, c, d, e, f, g, h}) do
    a <<< 112 ||| b <<< 96 ||| c <<< 80 ||| d <<< 64 |||
      e <<< 48 ||| f <<< 32 ||| g <<< 16 ||| h
  end

  defp parse_ip(""), do: :error

  defp parse_ip(str) when is_binary(str) do
    case :inet.parse_strict_address(String.to_charlist(String.trim(str))) do
      {:ok, ip} -> {:ok, ip}
      {:error, _} -> :error
    end
  end

  defp valid_ipv4?({a, b, c, d}) do
    Enum.all?([a, b, c, d], &(is_integer(&1) and &1 >= 0 and &1 <= 255))
  end

  defp valid_ipv4?(_), do: false

  defp valid_ipv6?({a, b, c, d, e, f, g, h}) do
    Enum.all?([a, b, c, d, e, f, g, h], &(is_integer(&1) and &1 >= 0 and &1 <= 65_535))
  end

  defp valid_ipv6?(_), do: false

  defp format_ip(ip) when is_tuple(ip), do: ip |> :inet.ntoa() |> to_string()
  defp format_ip(_), do: "unknown"
end
