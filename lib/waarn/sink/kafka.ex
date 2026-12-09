defmodule Waarn.Sink.Kafka do
  @behaviour Waarn.Sink

  alias Waarn.Credentials

  @impl true
  def init(config) when is_map(config) do
    with {:ok, endpoints} <- parse_brokers(Map.get(config, :brokers, [])),
         {:ok, topic} <- validate_topic(Map.get(config, :topic)),
         {:ok, client_config} <- build_client_config(config) do
      client_id = client_id_for(config.name)
      stop_existing_client(client_id)

      case :brod.start_client(endpoints, client_id, client_config) do
        :ok ->
          {:ok,
           %{
             client_id: client_id,
             topic: topic,
             endpoints: endpoints,
             partition_count: nil
           }}

        {:error, {:already_started, _pid}} ->
          {:ok,
           %{
             client_id: client_id,
             topic: topic,
             endpoints: endpoints,
             partition_count: nil
           }}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @impl true
  def publish_batch([], state), do: {:ok, state}

  def publish_batch(records, state) when is_list(records) do
    with {:ok, partition_count} <- resolve_partition_count(state) do
      grouped =
        Enum.group_by(records, fn record ->
          choose_partition(record.key, partition_count)
        end)

      result =
        Enum.reduce_while(grouped, :ok, fn {partition, part_records}, :ok ->
          messages =
            Enum.map(part_records, fn record ->
              %{
                key: record.key || <<>>,
                value: record.value,
                headers: record.headers
              }
            end)

          case :brod.produce_sync(state.client_id, state.topic, partition, <<>>, messages) do
            :ok -> {:cont, :ok}
            {:error, reason} -> {:halt, {:error, reason}}
          end
        end)

      case result do
        :ok -> {:ok, %{state | partition_count: partition_count}}
        {:error, reason} -> {:error, reason, %{state | partition_count: nil}}
      end
    else
      {:error, reason} ->
        {:error, reason, %{state | partition_count: nil}}
    end
  end

  @impl true
  def terminate(_reason, %{client_id: client_id}) do
    stop_existing_client(client_id)
    :ok
  end

  def terminate(_reason, _state), do: :ok

  def parse_brokers(brokers) when is_list(brokers) do
    parsed =
      brokers
      |> Enum.flat_map(&split_broker_entry/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.reduce_while([], fn entry, acc ->
        case parse_host_port(entry) do
          {:ok, hp} -> {:cont, [hp | acc]}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)

    case parsed do
      {:error, reason} -> {:error, reason}
      [] -> {:error, :missing_brokers}
      list -> {:ok, Enum.reverse(list)}
    end
  end

  def parse_brokers(brokers) when is_binary(brokers), do: parse_brokers([brokers])
  def parse_brokers(_), do: {:error, :missing_brokers}

  def build_client_config(config) when is_map(config) do
    with {:ok, sasl_opts} <- build_sasl_opts(config) do
      producer_config = [
        compression: compression_opt(Map.get(config, :compression, :lz4)),
        required_acks: required_acks_opt(Map.get(config, :required_acks, 1))
      ]

      base = [
        auto_start_producers: true,
        default_producer_config: producer_config,
        reconnect_cool_down_seconds: 5
      ]

      ssl_opts = build_ssl_opts(Map.get(config, :tls))

      {:ok, base ++ ssl_opts ++ sasl_opts}
    end
  end

  def choose_partition(nil, partition_count) when partition_count > 0 do
    :rand.uniform(partition_count) - 1
  end

  def choose_partition(<<>>, partition_count) when partition_count > 0 do
    :rand.uniform(partition_count) - 1
  end

  def choose_partition(key, partition_count) when is_binary(key) and partition_count > 0 do
    :erlang.phash2(key, partition_count)
  end

  defp resolve_partition_count(%{partition_count: count}) when is_integer(count) and count > 0 do
    {:ok, count}
  end

  defp resolve_partition_count(%{client_id: client_id, topic: topic}) do
    case :brod.get_partitions_count(client_id, topic) do
      {:ok, count} when is_integer(count) and count > 0 -> {:ok, count}
      {:ok, _} -> {:error, :no_partitions}
      {:error, reason} -> {:error, reason}
    end
  end

  defp build_ssl_opts(%{enabled: true} = tls) do
    ca_opts =
      case Map.get(tls, :ca_cert_file) do
        path when is_binary(path) and path != "" -> [cacertfile: String.to_charlist(path)]
        _ -> [cacerts: :public_key.cacerts_get()]
      end

    ssl_config =
      [
        verify: :verify_peer,
        customize_hostname_check: [
          match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
        ]
      ] ++ ca_opts

    [ssl: ssl_config]
  end

  defp build_ssl_opts(_), do: []

  defp build_sasl_opts(config) do
    resolved = resolve_sasl_secrets(config)

    case resolved do
      nil ->
        {:ok, []}

      %{mechanism: mech, username: user, password: pass}
      when is_binary(user) and user != "" and is_binary(pass) and pass != "" ->
        case parse_sasl_mechanism(mech) do
          {:ok, brod_mech} -> {:ok, [sasl: {brod_mech, user, pass}]}
          {:error, reason} -> {:error, reason}
        end

      _ ->
        {:ok, []}
    end
  end

  defp resolve_sasl_secrets(%{credential_name: cred_name} = config)
       when is_binary(cred_name) and cred_name != "" do
    case Credentials.fetch_secrets(cred_name) do
      {:ok, secrets} ->
        %{
          mechanism: secrets[:sasl_mechanism] || "scram_sha_512",
          username: secrets[:sasl_username],
          password: secrets[:sasl_password]
        }

      _ ->
        Map.get(config, :sasl)
    end
  end

  defp resolve_sasl_secrets(config), do: Map.get(config, :sasl)

  defp parse_sasl_mechanism(:plain), do: {:ok, :plain}
  defp parse_sasl_mechanism("plain"), do: {:ok, :plain}
  defp parse_sasl_mechanism("PLAIN"), do: {:ok, :plain}
  defp parse_sasl_mechanism(:scram_sha_256), do: {:ok, :scram_sha_256}
  defp parse_sasl_mechanism("scram_sha_256"), do: {:ok, :scram_sha_256}
  defp parse_sasl_mechanism("SCRAM-SHA-256"), do: {:ok, :scram_sha_256}
  defp parse_sasl_mechanism(:scram_sha_512), do: {:ok, :scram_sha_512}
  defp parse_sasl_mechanism("scram_sha_512"), do: {:ok, :scram_sha_512}
  defp parse_sasl_mechanism("SCRAM-SHA-512"), do: {:ok, :scram_sha_512}
  defp parse_sasl_mechanism(_), do: {:error, :unsupported_sasl_mechanism}

  defp compression_opt(:none), do: :no_compression
  defp compression_opt(:no_compression), do: :no_compression
  defp compression_opt(:gzip), do: :gzip
  defp compression_opt(:snappy), do: :snappy
  defp compression_opt(:lz4), do: :lz4
  defp compression_opt(_), do: :no_compression

  defp required_acks_opt(acks) when acks in [-1, 0, 1], do: acks
  defp required_acks_opt(_), do: 1

  defp validate_topic(topic) when is_binary(topic) do
    trimmed = String.trim(topic)
    if trimmed != "", do: {:ok, trimmed}, else: {:error, :missing_topic}
  end

  defp validate_topic(_), do: {:error, :missing_topic}

  defp split_broker_entry(entry) when is_binary(entry) do
    entry
    |> String.split(",")
    |> Enum.map(&String.trim/1)
  end

  defp split_broker_entry(_), do: []

  defp parse_host_port(entry) do
    case String.split(entry, ":") do
      [host, port_str] when host != "" ->
        case Integer.parse(port_str) do
          {port, ""} when port > 0 and port <= 65_535 ->
            {:ok, {String.to_charlist(host), port}}

          _ ->
            {:error, {:invalid_broker, entry}}
        end

      _ ->
        {:error, {:invalid_broker, entry}}
    end
  end

  defp client_id_for(name) do
    hash =
      :crypto.hash(:sha256, to_string(name))
      |> Base.encode16(case: :lower)
      |> binary_part(0, 16)

    String.to_atom("waarn_kafka_" <> hash)
  end

  defp stop_existing_client(client_id) do
    if Process.whereis(client_id) != nil do
      :brod.stop_client(client_id)
    end
  catch
    :exit, _ -> :ok
  end
end
