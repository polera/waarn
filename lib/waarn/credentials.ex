defmodule Waarn.Credentials do
  use GenServer

  require Logger

  alias Waarn.{Audit, Security}
  alias Waarn.Queries.Credentials, as: CredentialQueries

  @table :waarn_provider_credentials
  @aad "warn_provider_credentials_v1"
  @kdf_salt "warn_credentials_kdf_v1"
  @kdf_iterations 100_000

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    :ets.new(@table, [
      :named_table,
      :public,
      :set,
      read_concurrency: true,
      write_concurrency: true
    ])

    {:ok, %{}, {:continue, :hydrate}}
  end

  @impl true
  def handle_continue(:hydrate, state) do
    hydrate_from_repo()
    {:noreply, state}
  end

  def reset do
    :ets.delete_all_objects(@table)
    :ok
  end

  def put_credential(name, provider, secrets)
      when is_binary(name) and name != "" and is_map(secrets) do
    GenServer.call(__MODULE__, {:put_credential, name, provider, secrets})
  end

  def update_credential(name, provider, secrets)
      when is_binary(name) and name != "" and is_map(secrets) do
    GenServer.call(__MODULE__, {:update_credential, name, provider, secrets})
  end

  def get_credential(name) when is_binary(name) do
    case credential(name) do
      {:ok, record} -> {:ok, public_view(record)}
      :error -> {:error, :not_found}
    end
  end

  def delete_credential(name) when is_binary(name) do
    GenServer.call(__MODULE__, {:delete_credential, name})
  end

  @impl true
  def handle_call({:put_credential, name, provider, secrets}, _from, state) do
    {:reply, do_put_credential(name, provider, secrets), state}
  end

  def handle_call({:update_credential, name, provider, secrets}, _from, state) do
    {:reply, do_update_credential(name, provider, secrets), state}
  end

  def handle_call({:delete_credential, name}, _from, state) do
    {:reply, do_delete_credential(name), state}
  end

  defp do_put_credential(name, provider, secrets) do
    clean_secrets = finalize_secrets(%{}, normalize_secrets(secrets))

    with :ok <- validate_secret_paths(clean_secrets) do
      now = DateTime.utc_now()
      id = Ecto.UUID.generate()
      preview = build_preview(clean_secrets)
      encrypted = encrypt(Jason.encode!(clean_secrets))

      record = %{
        id: id,
        name: name,
        provider: to_string(provider),
        secrets: clean_secrets,
        key_preview: preview,
        inserted_at: now,
        updated_at: now
      }

      with :ok <-
             persist_sync(fn ->
               CredentialQueries.upsert_credential(%{
                 id: Ecto.UUID.dump!(id),
                 name: name,
                 provider: to_string(provider),
                 encrypted_payload: encrypted,
                 key_preview: preview,
                 inserted_at: now,
                 updated_at: now
               })
             end) do
        apply_remote_upsert(record)

        Waarn.Cluster.broadcast(
          {:credential_upsert, encrypted_broadcast_record(record, encrypted)}
        )

        Audit.log("credential.put", %{name: name, provider: record.provider})
        {:ok, public_view(record)}
      end
    end
  end

  defp do_update_credential(name, provider, secrets) do
    case credential(name) do
      {:ok, existing} ->
        incoming = normalize_secrets(secrets)

        with :ok <- validate_secret_paths(incoming) do
          merged_secrets = finalize_secrets(existing.secrets, incoming)
          now = DateTime.utc_now()
          preview = build_preview(merged_secrets)
          encrypted = encrypt(Jason.encode!(merged_secrets))

          record = %{
            existing
            | provider: to_string(provider),
              secrets: merged_secrets,
              key_preview: preview,
              updated_at: now
          }

          with :ok <-
                 persist_sync(fn ->
                   CredentialQueries.upsert_credential(%{
                     id: Ecto.UUID.dump!(record.id),
                     name: record.name,
                     provider: record.provider,
                     encrypted_payload: encrypted,
                     key_preview: preview,
                     inserted_at: record.inserted_at,
                     updated_at: now
                   })
                 end) do
            apply_remote_upsert(record)

            Waarn.Cluster.broadcast(
              {:credential_upsert, encrypted_broadcast_record(record, encrypted)}
            )

            Audit.log("credential.update", %{name: name, provider: record.provider})
            {:ok, public_view(record)}
          end
        end

      :error ->
        {:error, :not_found}
    end
  end

  defp do_delete_credential(name) do
    with :ok <- persist_sync(fn -> CredentialQueries.delete_credential_by_name(name: name) end) do
      apply_remote_delete(name)
      Waarn.Cluster.broadcast({:credential_delete, name})
      Audit.log("credential.delete", %{name: name})
      :ok
    end
  end

  defp encrypted_broadcast_record(record, encrypted) do
    record
    |> Map.delete(:secrets)
    |> Map.put(:encrypted_payload, encrypted)
  end

  @provider_types ["openai", "vertex", "anthropic", "bedrock", "openrouter", "jev", "gemini"]
  @sink_types ["kafka"]

  def provider_types, do: @provider_types

  def sink_types, do: @sink_types

  def sink_provider?(provider) when is_binary(provider), do: provider in @sink_types
  def sink_provider?(provider) when is_atom(provider), do: Atom.to_string(provider) in @sink_types
  def sink_provider?(_), do: false

  def list_credentials do
    Waarn.StateSync.get(:credentials, fn -> Map.new(:ets.tab2list(@table)) end)
    |> Map.values()
    |> Enum.map(&public_view/1)
    |> Enum.sort_by(& &1.name)
  end

  def list_provider_credentials do
    list_credentials()
    |> Enum.reject(&sink_provider?(&1.provider))
  end

  def list_sink_credentials do
    list_credentials()
    |> Enum.filter(&sink_provider?(&1.provider))
  end

  def fetch_secrets(nil), do: :error
  def fetch_secrets(""), do: :error

  def fetch_secrets(name) when is_binary(name) do
    case credential(name) do
      {:ok, %{secrets: secrets}} -> {:ok, secrets}
      :error -> :error
    end
  end

  defp credential(name) do
    case Waarn.StateSync.get(:credentials, fn -> nil end) do
      nil ->
        case :ets.lookup(@table, name) do
          [{^name, record}] -> {:ok, record}
          [] -> :error
        end

      records ->
        Map.fetch(records, name)
    end
  end

  def attach_to_deployment(deployment) do
    cred_name = deployment[:credential_name] || to_string(deployment[:provider])

    case fetch_secrets(cred_name) do
      {:ok, secrets} ->
        merge_missing_secrets(deployment, secrets)

      :error ->
        deployment
    end
  end

  def resolve_classifier_api_key(settings) do
    provider = normalize_classifier_provider(settings[:provider])
    cred_name = settings[:credential_name] || default_classifier_credential(provider)
    expected_provider = Atom.to_string(provider)

    stored_key =
      case credential(cred_name) do
        {:ok, %{provider: ^expected_provider, secrets: %{api_key: key}}}
        when is_binary(key) and key != "" ->
          key

        _ ->
          nil
      end

    env_keys = classifier_env_keys(provider)

    Enum.find([stored_key, settings[:api_key] | Enum.map(env_keys, &System.get_env/1)], fn key ->
      is_binary(key) and key != ""
    end)
  end

  defp normalize_classifier_provider(provider) when provider in [:gemini, "gemini"], do: :gemini

  defp normalize_classifier_provider(provider) when provider in [:openrouter, "openrouter"],
    do: :openrouter

  defp normalize_classifier_provider(_), do: :jev

  defp default_classifier_credential(:gemini), do: "gemini-default"
  defp default_classifier_credential(:openrouter), do: "openrouter-default"
  defp default_classifier_credential(:jev), do: "jev-default"

  defp classifier_env_keys(:gemini), do: ["GEMINI_API_KEY", "GOOGLE_API_KEY"]
  defp classifier_env_keys(:openrouter), do: ["OPENROUTER_API_KEY"]
  defp classifier_env_keys(:jev), do: ["TYPESAFE_API_KEY"]

  def apply_remote_upsert(%{encrypted_payload: encrypted} = payload) when is_binary(encrypted) do
    with {:ok, json} <- decrypt(encrypted),
         {:ok, decoded} <- Jason.decode(json) do
      record =
        payload
        |> Map.delete(:encrypted_payload)
        |> Map.put(:secrets, normalize_secrets(decoded))

      :ets.insert(@table, {record.name, record})
      :ok
    else
      {:error, reason} ->
        Logger.error("remote credential decrypt failed for #{payload.name}: #{inspect(reason)}")
        :ok
    end
  end

  def apply_remote_upsert(record) do
    :ets.insert(@table, {record.name, record})
    :ok
  end

  def apply_remote_delete(name) do
    :ets.delete(@table, name)
    :ok
  end

  def hydrate_from_repo do
    if repo_started?() do
      case CredentialQueries.list_credentials([]) do
        {:ok, rows} ->
          Enum.each(rows, fn row ->
            with {:ok, record} <- decode_record(row) do
              :ets.insert(@table, {record.name, record})
            else
              {:error, reason} ->
                Logger.error("credential decrypt failed for #{row.name}: #{inspect(reason)}")
            end
          end)

        {:error, reason} ->
          Logger.error("credential hydration failed: #{inspect(reason)}")
      end
    end

    :ok
  end

  def state_snapshot do
    with {:ok, rows} <- CredentialQueries.list_credentials([]) do
      Enum.reduce_while(rows, {:ok, %{}}, fn row, {:ok, records} ->
        case decode_record(row) do
          {:ok, record} -> {:cont, {:ok, Map.put(records, record.name, record)}}
          {:error, _} = error -> {:halt, error}
        end
      end)
    end
  end

  defp decode_record(row) do
    with {:ok, json} <- decrypt(row.encrypted_payload),
         {:ok, decoded} <- Jason.decode(json) do
      {:ok,
       %{
         id: Ecto.UUID.load!(row.id),
         name: row.name,
         provider: row.provider,
         secrets: normalize_secrets(decoded),
         key_preview: row.key_preview,
         inserted_at: normalize_datetime(row.inserted_at),
         updated_at: normalize_datetime(row.updated_at)
       }}
    end
  end

  defp validate_secret_paths(%{credentials_file: path}) when is_binary(path) and path != "" do
    case Security.validate_credentials_path(path) do
      {:ok, _} -> :ok
      {:error, _} = err -> err
    end
  end

  defp validate_secret_paths(_), do: :ok

  defp merge_missing_secrets(deployment, secrets) do
    Enum.reduce(
      [
        :api_key,
        :aws_access_key_id,
        :aws_secret_access_key,
        :aws_session_token,
        :credentials_file,
        :access_token
      ],
      deployment,
      fn field, acc ->
        current = Map.get(acc, field)
        replacement = Map.get(secrets, field)

        if (is_nil(current) or current == "") and is_binary(replacement) and replacement != "" do
          Map.put(acc, field, replacement)
        else
          acc
        end
      end
    )
  end

  defp normalize_secrets(map) when is_map(map) do
    allowed = %{
      "api_key" => :api_key,
      "aws_access_key_id" => :aws_access_key_id,
      "aws_secret_access_key" => :aws_secret_access_key,
      "aws_session_token" => :aws_session_token,
      "credentials_file" => :credentials_file,
      "access_token" => :access_token,
      "auth_mode" => :auth_mode,
      "sasl_mechanism" => :sasl_mechanism,
      "sasl_username" => :sasl_username,
      "sasl_password" => :sasl_password
    }

    Enum.reduce(map, %{}, fn {k, v}, acc ->
      key_str = to_string(k)

      case Map.fetch(allowed, key_str) do
        {:ok, :auth_mode} when v in ["sts", "wif", "static"] ->
          Map.put(acc, :auth_mode, v)

        {:ok, atom_key} when atom_key != :auth_mode and is_binary(v) and v != "" ->
          Map.put(acc, atom_key, v)

        _ ->
          acc
      end
    end)
  end

  defp finalize_secrets(_existing, %{auth_mode: mode}) when mode in ["sts", "wif"] do
    %{auth_mode: mode}
  end

  defp finalize_secrets(existing, %{auth_mode: "static"} = incoming) do
    existing
    |> Map.delete(:auth_mode)
    |> Map.merge(Map.delete(incoming, :auth_mode))
  end

  defp finalize_secrets(existing, incoming) do
    if map_size(incoming) > 0 do
      existing
      |> Map.delete(:auth_mode)
      |> Map.merge(incoming)
    else
      existing
    end
  end

  defp build_preview(%{auth_mode: "sts"}), do: "AWS STS / IAM Role"
  defp build_preview(%{auth_mode: "wif"}), do: "GCP WIF / ADC"

  defp build_preview(secrets) do
    sample =
      secrets[:api_key] ||
        secrets[:aws_access_key_id] ||
        secrets[:access_token] ||
        secrets[:sasl_username] ||
        secrets[:credentials_file] ||
        ""

    cond do
      byte_size(sample) <= 8 -> "****"
      true -> String.slice(sample, 0, 4) <> "..." <> String.slice(sample, -4, 4)
    end
  end

  defp public_view(record) do
    %{
      id: record.id,
      name: record.name,
      provider: record.provider,
      auth_mode: Map.get(record.secrets, :auth_mode),
      key_preview: record.key_preview,
      updated_at: record.updated_at
    }
  end

  defp encrypt(plaintext) when is_binary(plaintext) do
    salt = :crypto.strong_rand_bytes(16)
    iv = :crypto.strong_rand_bytes(12)
    key = derive_record_key(encryption_key(), salt)
    {ciphertext, tag} = :crypto.crypto_one_time_aead(:aes_256_gcm, key, iv, plaintext, @aad, true)
    <<"w2", salt::binary-size(16), iv::binary-size(12), tag::binary-size(16), ciphertext::binary>>
  end

  defp decrypt(
         <<"w2", salt::binary-size(16), iv::binary-size(12), tag::binary-size(16),
           ciphertext::binary>>
       ) do
    key = derive_record_key(encryption_key(), salt)

    case decrypt_with_key(key, iv, tag, ciphertext) do
      {:ok, plaintext} -> {:ok, plaintext}
      :error -> {:error, :decryption_failed}
    end
  end

  defp decrypt(<<iv::binary-size(12), tag::binary-size(16), ciphertext::binary>>) do
    case decrypt_with_key(encryption_key(), iv, tag, ciphertext) do
      {:ok, plaintext} ->
        {:ok, plaintext}

      :error ->
        case decrypt_with_key(legacy_encryption_key(), iv, tag, ciphertext) do
          {:ok, plaintext} -> {:ok, plaintext}
          :error -> {:error, :decryption_failed}
        end
    end
  end

  defp decrypt(_), do: {:error, :invalid_ciphertext}

  defp derive_record_key(master_key, salt) do
    :crypto.mac(:hmac, :sha256, master_key, salt)
  end

  defp decrypt_with_key(key, iv, tag, ciphertext) do
    case :crypto.crypto_one_time_aead(:aes_256_gcm, key, iv, ciphertext, @aad, tag, false) do
      plaintext when is_binary(plaintext) -> {:ok, plaintext}
      :error -> :error
    end
  end

  defp encryption_key do
    raw = raw_encryption_secret()
    digest = :crypto.hash(:sha256, raw)
    cache_key = {__MODULE__, :kdf_key, digest}

    case :persistent_term.get(cache_key, nil) do
      nil ->
        derived = :crypto.pbkdf2_hmac(:sha256, raw, @kdf_salt, @kdf_iterations, 32)
        :persistent_term.put(cache_key, derived)
        derived

      derived ->
        derived
    end
  end

  defp legacy_encryption_key do
    :crypto.hash(:sha256, raw_encryption_secret())
  end

  defp raw_encryption_secret do
    secret =
      Application.get_env(:waarn, :encryption_key) ||
        System.get_env("WAARN_ENCRYPTION_KEY") ||
        System.get_env("SECRET_KEY_BASE")

    cond do
      is_binary(secret) and secret != "" ->
        secret

      Application.get_env(:waarn, :env) == :prod ->
        raise "WAARN_ENCRYPTION_KEY or SECRET_KEY_BASE must be set in production"

      true ->
        "waarn_local_dev_encryption_key"
    end
  end

  defp persist_sync(fun) do
    if repo_started?() do
      try do
        case fun.() do
          {:ok, _} ->
            :ok

          :ok ->
            :ok

          {:error, reason} ->
            Logger.error("credential persistence failed: #{inspect(reason)}")
            {:error, :persistence_failed}
        end
      rescue
        err ->
          Logger.error("credential persistence exception: #{Exception.message(err)}")
          {:error, :persistence_failed}
      end
    else
      :ok
    end
  end

  defp repo_started? do
    Process.whereis(Waarn.Repo) != nil
  end

  defp normalize_datetime(%NaiveDateTime{} = ndt), do: DateTime.from_naive!(ndt, "Etc/UTC")
  defp normalize_datetime(val), do: val
end
