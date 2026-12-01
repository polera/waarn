defmodule Waarn.KeySnapshotPeers do
  alias Waarn.{KeySnapshotFetch, KeySnapshotManifest, KeySync, Repo}
  alias Waarn.Queries.Auth, as: AuthQueries

  @chunk_size 500

  def enabled?, do: Application.get_env(:waarn, :key_snapshot_peers, false)

  def publish(revision, records) do
    chunks =
      records
      |> Enum.sort_by(& &1.id)
      |> Enum.chunk_every(@chunk_size)
      |> Enum.map(&:erlang.term_to_binary(&1, [:deterministic]))

    manifest = KeySnapshotManifest.build(revision, chunks)

    Repo.query!(
      """
      INSERT INTO key_snapshot_manifests (id, revision, digests, format_version) VALUES (1, $1, $2, $3)
      ON CONFLICT (id) DO UPDATE SET
        revision = EXCLUDED.revision, digests = EXCLUDED.digests, format_version = EXCLUDED.format_version
      WHERE (key_snapshot_manifests.revision, key_snapshot_manifests.format_version) <
        (EXCLUDED.revision, EXCLUDED.format_version)
      """,
      [revision, Tuple.to_list(manifest.digests), manifest.version]
    )

    {manifest, List.to_tuple(chunks)}
  end

  def fetch(revision) do
    with [_ | _] = peers <- Node.list(),
         {:ok, manifest} <- read_manifest(revision),
         {:ok, chunks} <- fetch_within_budget(peers, manifest) do
      records = Enum.flat_map(chunks, &Plug.Crypto.non_executable_binary_to_term(&1, [:safe]))
      {:ok, records, {manifest, List.to_tuple(chunks)}}
    else
      [] -> {:error, :no_peers}
      {:error, reason} -> {:error, reason}
    end
  rescue
    ArgumentError -> {:error, :invalid_snapshot}
  end

  defp read_manifest(revision) do
    version = KeySnapshotManifest.version()

    case AuthQueries.get_key_snapshot_manifest(revision: revision) do
      {:ok, [%{format_version: ^version, digests: digests}]} ->
        {:ok,
         %KeySnapshotManifest{
           revision: revision,
           version: version,
           digests: List.to_tuple(digests)
         }}

      {:ok, [_]} ->
        {:error, :incompatible_format}

      {:ok, []} ->
        {:error, :manifest_missing}

      {:error, reason} ->
        Repo.rollback(reason)
    end
  end

  def available?(manifest) do
    enabled?() and match?([{:peer_snapshot, ^manifest, _}], :ets.lookup(KeySync, :peer_snapshot))
  rescue
    ArgumentError -> false
  end

  def chunk(manifest, index) do
    with true <- enabled?(),
         [{:peer_snapshot, ^manifest, chunks}] <- :ets.lookup(KeySync, :peer_snapshot),
         true <- is_integer(index) and index >= 0 and index < tuple_size(chunks) do
      {:ok, elem(chunks, index)}
    else
      _ -> :error
    end
  rescue
    ArgumentError -> :error
  end

  defp fetch_within_budget(peers, manifest) do
    task =
      Task.async(fn ->
        case available_peers(peers, manifest) do
          [] ->
            {:error, :no_sources}

          sources ->
            case KeySnapshotFetch.fetch(manifest, sources, &request_chunk/3, fn _, _ -> :error end) do
              {:ok, chunks} -> {:ok, chunks}
              {:error, {:chunk_unavailable, _}} -> {:error, :chunk_unavailable}
              {:error, {:chunk_task_failed, _}} -> {:error, :chunk_task_failed}
            end
        end
      end)

    case Task.yield(task, 1_500) do
      {:ok, result} ->
        result

      nil ->
        Task.shutdown(task, :brutal_kill)
        {:error, :timeout}
    end
  end

  defp available_peers(peers, manifest) do
    results = :erpc.multicall(peers, __MODULE__, :available?, [manifest], 750)
    for {peer, {:ok, true}} <- Enum.zip(peers, results), do: peer
  end

  defp request_chunk(peer, manifest, index) do
    :erpc.call(peer, __MODULE__, :chunk, [manifest, index], 750)
  end
end
