defmodule Waarn.SSRFPinningTest do
  use ExUnit.Case, async: true

  alias Waarn.Security

  test "pins resolved public IPv4 address and sets hostname connect_option and Host header" do
    resolver = fn ~c"api.openai.com" -> [{104, 18, 7, 192}] end

    assert {:ok, pinned_url, pinned_opts} =
             Security.prepare_pinned_request(
               "https://api.openai.com/v1/chat/completions",
               [finch: [name: Waarn.Finch], headers: [{"authorization", "Bearer sk-test"}]],
               allow_private: false,
               resolver: resolver
             )

    assert pinned_url == "https://104.18.7.192/v1/chat/completions"
    refute Keyword.has_key?(pinned_opts, :finch)
    assert pinned_opts[:connect_options] == [hostname: "api.openai.com"]
    assert {"host", "api.openai.com"} in pinned_opts[:headers]
    refute Keyword.has_key?(pinned_opts, :inet6)
  end

  test "pins resolved public IPv6 address with inet6 option and preserves non-default port in Host header" do
    resolver = fn ~c"api.example.com" -> [{0x2606, 0x4700, 0x4700, 0, 0, 0, 0, 0x1111}] end

    assert {:ok, pinned_url, pinned_opts} =
             Security.prepare_pinned_request(
               "https://api.example.com:8443/v1/messages",
               [finch: [name: Waarn.Finch], headers: []],
               allow_private: false,
               resolver: resolver
             )

    assert pinned_url == "https://[2606:4700:4700::1111]:8443/v1/messages"
    assert pinned_opts[:connect_options] == [hostname: "api.example.com"]
    assert pinned_opts[:inet6] == true
    assert {"host", "api.example.com:8443"} in pinned_opts[:headers]
  end

  test "preserves existing signed Host header and rejects mixed public/private DNS responses" do
    resolver = fn ~c"bedrock-runtime.us-east-1.amazonaws.com" -> [{52, 94, 236, 248}] end

    assert {:ok, _url, pinned_opts} =
             Security.prepare_pinned_request(
               "https://bedrock-runtime.us-east-1.amazonaws.com/model/test/invoke",
               [headers: [{"host", "bedrock-runtime.us-east-1.amazonaws.com"}]],
               allow_private: false,
               resolver: resolver
             )

    host_headers =
      Enum.filter(pinned_opts[:headers], fn {k, _} -> String.downcase(k) == "host" end)

    assert host_headers == [{"host", "bedrock-runtime.us-east-1.amazonaws.com"}]

    rebinding_resolver = fn ~c"rebind.example.com" ->
      [{104, 18, 7, 192}, {169, 254, 169, 254}]
    end

    assert {:error, :blocked_upstream_host} =
             Security.prepare_pinned_request(
               "https://rebind.example.com/v1",
               [],
               allow_private: false,
               resolver: rebinding_resolver
             )
  end
end
