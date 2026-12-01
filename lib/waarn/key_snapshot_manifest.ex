defmodule Waarn.KeySnapshotManifest do
  @version 1

  @enforce_keys [:version, :revision, :digests]
  defstruct [:version, :revision, :digests]

  def version, do: @version

  def build(revision, chunks) when is_integer(revision) and revision >= 0 do
    %__MODULE__{
      version: @version,
      revision: revision,
      digests: chunks |> Enum.map(&digest/1) |> List.to_tuple()
    }
  end

  def count(%__MODULE__{digests: digests}), do: tuple_size(digests)

  def verify_chunk(%__MODULE__{version: @version, digests: digests}, index, bytes)
      when is_integer(index) and index >= 0 and index < tuple_size(digests) and is_binary(bytes) do
    if digest(bytes) == elem(digests, index), do: :ok, else: {:error, :checksum_mismatch}
  end

  def verify_chunk(%__MODULE__{version: @version}, _, _), do: {:error, :invalid_chunk}
  def verify_chunk(%__MODULE__{}, _, _), do: {:error, :unsupported_version}

  defp digest(bytes), do: :crypto.hash(:sha256, bytes)
end
