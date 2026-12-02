defmodule Waarn.RuntimeTLSTest do
  use ExUnit.Case, async: false

  @config_dir Path.expand("../../config", __DIR__)
  @endpoints [{WaarnWeb.Endpoint, 14_000}, {WaarnWeb.OpsEndpoint, 14_001}]

  setup do
    overrides = %{
      "PORT" => "14000",
      "OPS_PORT" => "14001",
      "TLS_CERT_FILE" => nil,
      "TLS_KEY_FILE" => nil
    }

    previous = Map.new(overrides, fn {name, _} -> {name, System.get_env(name)} end)
    System.put_env(overrides)
    on_exit(fn -> System.put_env(previous) end)
  end

  test "both endpoints keep their HTTP listeners when TLS settings are absent" do
    config = dev_config()

    for {endpoint, port} <- @endpoints do
      assert config[endpoint][:http] == [ip: {0, 0, 0, 0}, port: port]
      refute config[endpoint][:https]
    end
  end

  @tag :tmp_dir
  test "both endpoints replace HTTP with HTTPS on their configured ports", %{tmp_dir: dir} do
    {certfile, keyfile, cacerts} = write_tls_files(dir)
    System.put_env(%{"TLS_CERT_FILE" => certfile, "TLS_KEY_FILE" => keyfile})
    config = dev_config()

    endpoints =
      for {endpoint, port} <- @endpoints do
        opts = config[endpoint]
        assert opts[:http] == false
        assert opts[:https][:port] == port
        {endpoint, put_in(opts[:https][:port], 0)}
      end

    peer = start_waarn_peer!(endpoints)

    for {endpoint, port} <- @endpoints do
      assert %URI{scheme: "https", port: ^port} = :peer.call(peer, endpoint, :struct_url, [])
      assert {:error, :no_server_found} = :peer.call(peer, endpoint, :server_info, [:http])
      assert {:ok, {_, bound_port}} = :peer.call(peer, endpoint, :server_info, [:https])

      assert %{status: 200, body: %{"status" => "ok"}} =
               Req.get!("https://localhost:#{bound_port}/health",
                 connect_options: [transport_opts: [cacerts: cacerts]],
                 retry: false
               )
    end
  end

  test "runtime configuration rejects either TLS file without its counterpart" do
    for overrides <- [
          %{"TLS_CERT_FILE" => "cert.pem", "TLS_KEY_FILE" => nil},
          %{"TLS_CERT_FILE" => nil, "TLS_KEY_FILE" => "key.pem"},
          %{"TLS_CERT_FILE" => "cert.pem", "TLS_KEY_FILE" => ""}
        ] do
      System.put_env(overrides)

      assert_raise RuntimeError,
                   "TLS_CERT_FILE and TLS_KEY_FILE must be set together to enable HTTPS",
                   fn ->
                     dev_config()
                   end
    end
  end

  defp dev_config do
    base = Config.Reader.read!(Path.join(@config_dir, "config.exs"), env: :dev)
    runtime = Config.Reader.read!(Path.join(@config_dir, "runtime.exs"), env: :dev)
    Config.Reader.merge(base, runtime)[:waarn]
  end

  defp start_waarn_peer!(endpoints) do
    {:ok, peer, _} = :peer.start(%{connection: :standard_io, args: [~c"+S", ~c"2"]})
    on_exit(fn -> :peer.stop(peer) end)

    assert :ok = :peer.call(peer, :code, :add_paths, [:code.get_path()])
    assert :ok = :peer.call(peer, Application, :load, [:waarn])
    assert :ok = :peer.call(peer, Application, :put_all_env, [[waarn: endpoints]])
    assert {:ok, _} = :peer.call(peer, Application, :ensure_all_started, [:waarn])
    peer
  end

  defp write_tls_files(dir) do
    key_opts = [digest: :sha256, key: {:namedCurve, :secp256r1}]

    config =
      :public_key.pkix_test_data(%{
        root: key_opts,
        intermediates: [],
        peer:
          key_opts ++
            [extensions: [{:Extension, {2, 5, 29, 17}, false, [dNSName: ~c"localhost"]}]]
      })

    certfile = Path.join(dir, "cert.pem")
    keyfile = Path.join(dir, "key.pem")
    {key_type, key_der} = config[:key]
    File.write!(certfile, :public_key.pem_encode([{:Certificate, config[:cert], :not_encrypted}]))
    File.write!(keyfile, :public_key.pem_encode([{key_type, key_der, :not_encrypted}]))
    {certfile, keyfile, config[:cacerts]}
  end
end
