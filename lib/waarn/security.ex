defmodule Waarn.Security do
  import Bitwise

  @audio_content_type_regex ~r/\Aaudio\/[a-z0-9.+-]+\z/i
  @host_segment_regex ~r/\A[a-zA-Z0-9][a-zA-Z0-9-]*\z/
  @model_segment_regex ~r/\A[a-zA-Z0-9._:\/-]+\z/
  @max_symlink_depth 40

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
    case resolve_upstream_url(url) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  def validate_upstream_url(_), do: {:error, :invalid_upstream_url}

  def resolve_upstream_url(url, opts \\ []) when is_binary(url) do
    uri = URI.parse(String.trim(url))
    allow_private = Keyword.get(opts, :allow_private, allow_private_upstreams?())
    resolver = Keyword.get(opts, :resolver, &default_resolve/1)

    with :ok <- validate_scheme(uri.scheme, allow_private),
         :ok <- validate_userinfo(uri.userinfo),
         {:ok, host} <- extract_host(uri.host),
         {:ok, pinned_ip} <- validate_and_resolve_host(host, allow_private, resolver) do
      {:ok, %{uri: uri, host: host, ip: pinned_ip}}
    end
  end

  def prepare_pinned_request(url, req_opts, opts \\ [])
      when is_binary(url) and is_list(req_opts) do
    force_pin = Keyword.get(opts, :force_pin, false)

    with {:ok, %{uri: uri, host: host, ip: pinned_ip}} <- resolve_upstream_url(url, opts) do
      if is_nil(pinned_ip) or (not force_pin and ip_literal?(host)) do
        {:ok, url, req_opts}
      else
        ip_str = pinned_ip |> :inet.ntoa() |> List.to_string()
        pinned_uri = %{uri | host: format_uri_host(ip_str, pinned_ip)}
        host_header = format_host_header(host, uri.scheme, uri.port)

        headers =
          req_opts
          |> Keyword.get(:headers, [])
          |> ensure_host_header(host_header)

        connect_opts =
          req_opts
          |> Keyword.get(:connect_options, [])
          |> Keyword.put(:hostname, host)

        pinned_opts =
          req_opts
          |> Keyword.delete(:finch)
          |> Keyword.put(:headers, headers)
          |> Keyword.put(:connect_options, connect_opts)
          |> maybe_put_inet6(pinned_ip)

        {:ok, URI.to_string(pinned_uri), pinned_opts}
      end
    end
  end

  def pinned_post(url, req_opts) do
    case prepare_pinned_request(url, req_opts) do
      {:ok, target_url, pinned_opts} -> Req.post(target_url, pinned_opts)
      {:error, reason} -> {:error, reason}
    end
  end

  def validate_credentials_path(nil), do: :ok
  def validate_credentials_path(""), do: :ok

  def validate_credentials_path(path) when is_binary(path) do
    if String.contains?(path, <<0>>) do
      {:error, :invalid_credentials_path}
    else
      with {:ok, base_dir} <- resolve_realpath(Path.expand(secrets_dir()), 0),
           {:ok, resolved} <- resolve_realpath(Path.expand(path), 0) do
        if resolved == base_dir or String.starts_with?(resolved, base_dir <> "/") do
          {:ok, resolved}
        else
          {:error, :invalid_credentials_path}
        end
      else
        _ -> {:error, :invalid_credentials_path}
      end
    end
  end

  def validate_credentials_path(_), do: {:error, :invalid_credentials_path}

  def validate_host_segment(value) when is_binary(value) do
    if Regex.match?(@host_segment_regex, value) do
      :ok
    else
      {:error, :invalid_upstream_url}
    end
  end

  def validate_host_segment(_), do: {:error, :invalid_upstream_url}

  def validate_model_segment(value) when is_binary(value) do
    if Regex.match?(@model_segment_regex, value) and not String.contains?(value, "..") do
      :ok
    else
      {:error, :invalid_upstream_url}
    end
  end

  def validate_model_segment(_), do: {:error, :invalid_upstream_url}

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

  defp validate_and_resolve_host(_host, true, _resolver), do: {:ok, nil}

  defp validate_and_resolve_host(host, false, resolver) do
    lower = String.downcase(host)

    if lower in ["localhost", "metadata.google.internal", "metadata"] or
         String.ends_with?(lower, ".localhost") or
         String.ends_with?(lower, ".internal") do
      {:error, :blocked_upstream_host}
    else
      host_charlist = String.to_charlist(host)

      case :inet.parse_address(host_charlist) do
        {:ok, ip} ->
          with :ok <- validate_ip(ip), do: {:ok, ip}

        {:error, _} ->
          resolve_and_validate(host_charlist, resolver)
      end
    end
  end

  defp resolve_and_validate(host_charlist, resolver) do
    case resolver.(host_charlist) do
      [] ->
        {:error, :unresolvable_upstream_host}

      addrs when is_list(addrs) ->
        if Enum.all?(addrs, &(validate_ip(&1) == :ok)) do
          {:ok, hd(addrs)}
        else
          {:error, :blocked_upstream_host}
        end

      _ ->
        {:error, :unresolvable_upstream_host}
    end
  end

  defp default_resolve(host_charlist) do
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

    v4 ++ v6
  end

  defp ip_literal?(host) do
    match?({:ok, _}, :inet.parse_address(String.to_charlist(host)))
  end

  defp format_uri_host(ip_str, _ip), do: ip_str

  defp format_host_header(host, "https", 443), do: host
  defp format_host_header(host, "http", 80), do: host
  defp format_host_header(host, _scheme, nil), do: host
  defp format_host_header(host, _scheme, port), do: "#{host}:#{port}"

  defp ensure_host_header(headers, host_header) do
    has_host? =
      Enum.any?(headers, fn {k, _} ->
        String.downcase(to_string(k)) == "host"
      end)

    if has_host?, do: headers, else: [{"host", host_header} | headers]
  end

  defp maybe_put_inet6(req_opts, ip) when tuple_size(ip) == 8 do
    Keyword.put(req_opts, :inet6, true)
  end

  defp maybe_put_inet6(req_opts, _ip), do: req_opts

  defp resolve_realpath(_path, depth) when depth > @max_symlink_depth do
    {:error, :symlink_loop}
  end

  defp resolve_realpath(path, depth) do
    case Path.split(path) do
      [root | segments] ->
        resolve_segments(segments, root, depth)

      [] ->
        {:error, :invalid_credentials_path}
    end
  end

  defp resolve_segments([], current, _depth), do: {:ok, current}

  defp resolve_segments([segment | rest], current, depth) do
    next = Path.join(current, segment)

    case File.read_link(next) do
      {:ok, target} ->
        expanded_target = Path.expand(target, current)

        with {:ok, resolved_target} <- resolve_realpath(expanded_target, depth + 1) do
          resolve_segments(rest, resolved_target, depth + 1)
        end

      {:error, reason} when reason in [:einval, :enoent, :enotdir] ->
        resolve_segments(rest, next, depth)

      {:error, _} ->
        {:error, :invalid_credentials_path}
    end
  end

  defp validate_ip({0, _, _, _}), do: {:error, :blocked_upstream_host}
  defp validate_ip({10, _, _, _}), do: {:error, :blocked_upstream_host}
  defp validate_ip({100, b, _, _}) when b in 64..127, do: {:error, :blocked_upstream_host}
  defp validate_ip({127, _, _, _}), do: {:error, :blocked_upstream_host}
  defp validate_ip({169, 254, _, _}), do: {:error, :blocked_upstream_host}
  defp validate_ip({172, b, _, _}) when b in 16..31, do: {:error, :blocked_upstream_host}
  defp validate_ip({192, 0, 0, _}), do: {:error, :blocked_upstream_host}
  defp validate_ip({192, 0, 2, _}), do: {:error, :blocked_upstream_host}
  defp validate_ip({192, 168, _, _}), do: {:error, :blocked_upstream_host}
  defp validate_ip({198, b, _, _}) when b in 18..19, do: {:error, :blocked_upstream_host}
  defp validate_ip({198, 51, 100, _}), do: {:error, :blocked_upstream_host}
  defp validate_ip({203, 0, 113, _}), do: {:error, :blocked_upstream_host}
  defp validate_ip({a, _, _, _}) when a >= 224, do: {:error, :blocked_upstream_host}
  defp validate_ip({_, _, _, _}), do: :ok

  defp validate_ip({0, 0, 0, 0, 0, 0, 0, 0}), do: {:error, :blocked_upstream_host}
  defp validate_ip({0, 0, 0, 0, 0, 0, 0, 1}), do: {:error, :blocked_upstream_host}

  defp validate_ip({0, 0, 0, 0, 0, 0xFFFF, hi, lo}) do
    validate_ip({hi >>> 8, hi &&& 0xFF, lo >>> 8, lo &&& 0xFF})
  end

  defp validate_ip({0x0064, 0xFF9B, 0, 0, 0, 0, _, _}), do: {:error, :blocked_upstream_host}
  defp validate_ip({0x0064, 0xFF9B, 1, _, _, _, _, _}), do: {:error, :blocked_upstream_host}
  defp validate_ip({0x2001, 0x0000, _, _, _, _, _, _}), do: {:error, :blocked_upstream_host}
  defp validate_ip({0x2002, _, _, _, _, _, _, _}), do: {:error, :blocked_upstream_host}

  defp validate_ip({a, _, _, _, _, _, _, _}) when (a &&& 0xFE00) == 0xFC00,
    do: {:error, :blocked_upstream_host}

  defp validate_ip({a, _, _, _, _, _, _, _}) when (a &&& 0xFFC0) == 0xFE80,
    do: {:error, :blocked_upstream_host}

  defp validate_ip({a, _, _, _, _, _, _, _}) when (a &&& 0xFFC0) == 0xFEC0,
    do: {:error, :blocked_upstream_host}

  defp validate_ip({a, _, _, _, _, _, _, _}) when (a &&& 0xFF00) == 0xFF00,
    do: {:error, :blocked_upstream_host}

  defp validate_ip({_, _, _, _, _, _, _, _}), do: :ok
end
