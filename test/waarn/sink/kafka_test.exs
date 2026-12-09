defmodule Waarn.Sink.KafkaTest do
  use ExUnit.Case, async: false

  alias Waarn.Credentials
  alias Waarn.Sink.Kafka

  setup do
    Credentials.reset()
    on_exit(fn -> Credentials.reset() end)
    :ok
  end

  test "parses valid broker lists and rejects malformed entries" do
    assert {:ok, [{~c"kafka1", 9092}, {~c"kafka2", 9093}]} =
             Kafka.parse_brokers(["kafka1:9092", "kafka2:9093"])

    assert {:ok, [{~c"localhost", 19092}]} = Kafka.parse_brokers("localhost:19092")
    assert {:error, :missing_brokers} = Kafka.parse_brokers([])
    assert {:error, {:invalid_broker, "bad-host"}} = Kafka.parse_brokers(["bad-host"])
    assert {:error, {:invalid_broker, "host:99999"}} = Kafka.parse_brokers(["host:99999"])
  end

  test "builds brod client config with compression, acks, TLS, and SASL from Credentials" do
    {:ok, _} =
      Credentials.put_credential("kafka-prod", "kafka", %{
        "sasl_mechanism" => "scram_sha_512",
        "sasl_username" => "waarn-writer",
        "sasl_password" => "super-secret"
      })

    {:ok, client_cfg} =
      Kafka.build_client_config(%{
        compression: :lz4,
        required_acks: -1,
        credential_name: "kafka-prod",
        tls: %{enabled: true, ca_cert_file: "/secrets/ca.pem"}
      })

    assert client_cfg[:auto_start_producers] == true
    assert client_cfg[:default_producer_config][:compression] == :lz4
    assert client_cfg[:default_producer_config][:required_acks] == -1
    assert client_cfg[:sasl] == {:scram_sha_512, "waarn-writer", "super-secret"}
    assert client_cfg[:ssl][:verify] == :verify_peer
    assert client_cfg[:ssl][:cacertfile] == ~c"/secrets/ca.pem"
  end

  test "rejects unsupported SASL mechanisms" do
    assert {:error, :unsupported_sasl_mechanism} =
             Kafka.build_client_config(%{
               sasl: %{mechanism: "kerberos", username: "u", password: "p"}
             })
  end

  test "partitions deterministically for non-empty keys" do
    p1 = Kafka.choose_partition("org-123", 12)
    p2 = Kafka.choose_partition("org-123", 12)
    assert p1 == p2
    assert p1 in 0..11
  end
end
