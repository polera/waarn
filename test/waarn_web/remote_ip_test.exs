defmodule WaarnWeb.RemoteIpTest do
  use ExUnit.Case, async: false

  @endpoint WaarnWeb.OpsEndpoint

  import Phoenix.ConnTest
  import Plug.Conn

  alias Waarn.{Auth, RateLimit}
  alias WaarnWeb.RemoteIp

  setup do
    previous_cidrs = Application.get_env(:waarn, :trusted_proxy_cidrs)
    Application.put_env(:waarn, :trusted_proxy_cidrs, [])
    RateLimit.reset()
    Auth.reset()
    Auth.put_master_key(nil)

    on_exit(fn ->
      if is_nil(previous_cidrs) do
        Application.delete_env(:waarn, :trusted_proxy_cidrs)
      else
        Application.put_env(:waarn, :trusted_proxy_cidrs, previous_cidrs)
      end

      RateLimit.reset()
      Auth.put_master_key(nil)
      Auth.reset()
    end)

    :ok
  end

  test "ignores spoofed x-forwarded-for when no trusted proxies are configured" do
    conn =
      build_conn()
      |> Map.put(:remote_ip, {203, 0, 113, 10})
      |> put_req_header("x-forwarded-for", "198.51.100.42")

    assert RemoteIp.client_ip(conn) == "203.0.113.10"
  end

  test "ignores spoofed x-forwarded-for when peer IP is outside trusted proxy CIDRs" do
    Application.put_env(:waarn, :trusted_proxy_cidrs, ["10.0.0.0/8", "127.0.0.1"])

    conn =
      build_conn()
      |> Map.put(:remote_ip, {198, 51, 100, 7})
      |> put_req_header("x-forwarded-for", "203.0.113.99")

    assert RemoteIp.client_ip(conn) == "198.51.100.7"
  end

  test "extracts client IP behind a single trusted proxy" do
    Application.put_env(:waarn, :trusted_proxy_cidrs, ["10.0.0.0/8"])

    conn =
      build_conn()
      |> Map.put(:remote_ip, {10, 0, 1, 25})
      |> put_req_header("x-forwarded-for", "203.0.113.55")

    assert RemoteIp.client_ip(conn) == "203.0.113.55"
  end

  test "walks x-forwarded-for right-to-left past multi-hop trusted proxies and ignores spoofed leftmost entries" do
    Application.put_env(:waarn, :trusted_proxy_cidrs, ["10.0.0.0/8", "172.16.0.0/12"])

    conn =
      build_conn()
      |> Map.put(:remote_ip, {10, 0, 0, 2})
      |> put_req_header("x-forwarded-for", "198.51.100.1, 203.0.113.5, 172.16.4.9, 10.0.0.1")

    assert RemoteIp.client_ip(conn) == "203.0.113.5"
  end

  test "supports IPv6 trusted proxy CIDRs and IPv6 client addresses" do
    Application.put_env(:waarn, :trusted_proxy_cidrs, ["fc00::/7", "::1"])

    conn =
      build_conn()
      |> Map.put(:remote_ip, {0xFD12, 0x3456, 0, 0, 0, 0, 0, 1})
      |> put_req_header("x-forwarded-for", "2001:0db8::0001, fd00::2")

    assert RemoteIp.client_ip(conn) == "2001:db8::1"
  end

  test "falls back to remote_ip when x-forwarded-for is missing, malformed, or all trusted" do
    Application.put_env(:waarn, :trusted_proxy_cidrs, ["10.0.0.0/8"])

    missing_conn = Map.put(build_conn(), :remote_ip, {10, 0, 0, 5})
    assert RemoteIp.client_ip(missing_conn) == "10.0.0.5"

    malformed_conn =
      build_conn()
      |> Map.put(:remote_ip, {10, 0, 0, 5})
      |> put_req_header("x-forwarded-for", "not-an-ip, 10.0.0.2")

    assert RemoteIp.client_ip(malformed_conn) == "10.0.0.5"

    all_trusted_conn =
      build_conn()
      |> Map.put(:remote_ip, {10, 0, 0, 5})
      |> put_req_header("x-forwarded-for", "10.0.0.1, 10.0.0.2")

    assert RemoteIp.client_ip(all_trusted_conn) == "10.0.0.5"
  end

  test "parse_cidrs handles IPv4, IPv6, bare IPs, tuples, and skips invalid entries" do
    parsed =
      RemoteIp.parse_cidrs([
        "10.0.0.0/8",
        "127.0.0.1",
        "fc00::/7",
        "::1",
        {{192, 168, 0, 0}, 16},
        "invalid/24",
        "10.0.0.0/33",
        ""
      ])

    assert parsed == [
             {{10, 0, 0, 0}, 8},
             {{127, 0, 0, 1}, 32},
             {{0xFC00, 0, 0, 0, 0, 0, 0, 0}, 7},
             {{0, 0, 0, 0, 0, 0, 0, 1}, 128},
             {{192, 168, 0, 0}, 16}
           ]
  end

  test "isolates login rate limits across distinct XFF client IPs behind a trusted proxy" do
    Auth.put_master_key("sk-admin-secret")
    Application.put_env(:waarn, :trusted_proxy_cidrs, ["10.0.0.0/8"])

    for _ <- 1..10 do
      conn =
        build_conn()
        |> Map.put(:remote_ip, {10, 0, 0, 10})
        |> put_req_header("x-forwarded-for", "198.51.100.10")
        |> post("/login", %{"master_key" => "wrong"})

      assert conn.status == 401
    end

    rate_limited_conn =
      build_conn()
      |> Map.put(:remote_ip, {10, 0, 0, 10})
      |> put_req_header("x-forwarded-for", "198.51.100.10")
      |> post("/login", %{"master_key" => "sk-admin-secret"})

    assert rate_limited_conn.status == 429

    other_admin_conn =
      build_conn()
      |> Map.put(:remote_ip, {10, 0, 0, 10})
      |> put_req_header("x-forwarded-for", "203.0.113.20")
      |> post("/login", %{"master_key" => "sk-admin-secret"})

    assert redirected_to(other_admin_conn) == "/"
  end
end
