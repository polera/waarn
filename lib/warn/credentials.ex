defmodule Warn.Credentials do
  use GenServer

  alias Warn.Queries.Credentials, as: CredentialQueries

  @table :warn_provider_credentials
  @aad "warn_provider_credentials_v1"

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

    {:ok, %{}}
  end

  def reset do
    :ets.delete_all_objects(@table)
    :ok
  end

  def put_credential(name, provider, secrets)
      when is_binary(name) and name != "" and is_map(secrets) do
    now = DateTime.utc_now()
    id = Ecto.UUID.generate()
    clean_secrets = normalize_secrets(secrets)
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

    apply_remote_upsert(record)
    Warn.Cluster.broadcast({:credential_upsert, record})

    persist_async(fn ->
      CredentialQueries.upsert_credential(%{
        id: Ecto.UUID.dump!(id),
        name: name,
        provider: to_string(provider),
        encrypted_payload: encrypted,
        key_preview: preview,
        inserted_at: now,
        updated_at: now
      })
    end)

    {:ok, public_view(record)}
  end

  def update_credential(name, provider, secrets)
      when is_binary(name) and name != "" and is_map(secrets) do
    case :ets.lookup(@table, name) do
      [{^name, existing}] ->
        merged_secrets = Map.merge(existing.secrets, normalize_secrets(secrets))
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

        apply_remote_upsert(record)
        Warn.Cluster.broadcast({:credential_upsert, record})

        persist_async(fn ->
          CredentialQueries.upsert_credential(%{
            id: Ecto.UUID.dump!(record.id),
            name: record.name,
            provider: record.provider,
            encrypted_payload: encrypted,
            key_preview: preview,
            inserted_at: record.inserted_at,
            updated_at: now
          })
        end)

        {:ok, public_view(record)}

      [] ->
        {:error, :not_found}
    end
  end

  def get_credential(name) when is_binary(name) do
    case :ets.lookup(@table, name) do
      [{^name, record}] -> {:ok, public_view(record)}
      [] -> {:error, :not_found}
    end
  end

  def delete_credential(name) when is_binary(name) do
    apply_remote_delete(name)
    Warn.Cluster.broadcast({:credential_delete, name})
    persist_async(fn -> CredentialQueries.delete_credential_by_name(name: name) end)
    :ok
  end

  def list_credentials do
    :ets.tab2list(@table)
    |> Enum.map(fn {_name, record} -> public_view(record) end)
    |> Enum.sort_by(& &1.name)
  end

  def fetch_secrets(nil), do: :error
  def fetch_secrets(""), do: :error

  def fetch_secrets(name) when is_binary(name) do
    case :ets.lookup(@table, name) do
      [{^name, %{secrets: secrets}}] -> {:ok, secrets}
      [] -> :error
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
    cred_name = settings[:credential_name] || "jev-default"

    case fetch_secrets(cred_name) do
      {:ok, %{api_key: key}} when is_binary(key) and key != "" ->
        key

      _ ->
        settings[:api_key] || System.get_env("TYPESAFE_API_KEY")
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
            with {:ok, json} <- decrypt(row.encrypted_payload),
                 {:ok, decoded} <- Jason.decode(json) do
              record = %{
                id: Ecto.UUID.load!(row.id),
                name: row.name,
                provider: row.provider,
                secrets: normalize_secrets(decoded),
                key_preview: row.key_preview,
                inserted_at: row.inserted_at,
                updated_at: row.updated_at
              }

              :ets.insert(@table, {record.name, record})
            end
          end)

        _ ->
          :ok
      end
    end

    :ok
  end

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
      "access_token" => :access_token
    }

    Enum.reduce(map, %{}, fn {k, v}, acc ->
      key_str = to_string(k)

      case Map.fetch(allowed, key_str) do
        {:ok, atom_key} when is_binary(v) and v != "" -> Map.put(acc, atom_key, v)
        _ -> acc
      end
    end)
  end

  defp build_preview(secrets) do
    sample =
      secrets[:api_key] ||
        secrets[:aws_access_key_id] ||
        secrets[:access_token] ||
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
      key_preview: record.key_preview,
      updated_at: record.updated_at
    }
  end

  defp encrypt(plaintext) when is_binary(plaintext) do
    iv = :crypto.strong_rand_bytes(12)
    key = encryption_key()
    {ciphertext, tag} = :crypto.crypto_one_time_aead(:aes_256_gcm, key, iv, plaintext, @aad, true)
    <<iv::binary-size(12), tag::binary-size(16), ciphertext::binary>>
  end

  defp decrypt(<<iv::binary-size(12), tag::binary-size(16), ciphertext::binary>>) do
    key = encryption_key()

    case :crypto.crypto_one_time_aead(:aes_256_gcm, key, iv, ciphertext, @aad, tag, false) do
      plaintext when is_binary(plaintext) -> {:ok, plaintext}
      :error -> {:error, :decryption_failed}
    end
  end

  defp decrypt(_), do: {:error, :invalid_ciphertext}

  defp encryption_key do
    raw =
      Application.get_env(:warn, :encryption_key) ||
        System.get_env("WARN_ENCRYPTION_KEY") ||
        System.get_env("SECRET_KEY_BASE") ||
        "warn_local_dev_encryption_key"

    :crypto.hash(:sha256, raw)
  end

  defp persist_async(fun) do
    if repo_started?() do
      Task.start(fn ->
        try do
          fun.()
        rescue
          _ -> :ok
        end
      end)
    end
  end

  defp repo_started? do
    Process.whereis(Warn.Repo) != nil
  end
end
