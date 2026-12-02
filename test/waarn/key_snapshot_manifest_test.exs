defmodule Waarn.KeySnapshotManifestTest do
  use ExUnit.Case, async: true

  alias Waarn.KeySnapshotManifest, as: Manifest

  test "accepts verified chunks in any arrival order but rejects mismatched content and positions" do
    manifest = Manifest.build(42, ["first chunk", "second chunk"])
    newer = Manifest.build(43, ["first chunk", "updated second chunk"])

    assert manifest.revision == 42
    assert Manifest.count(manifest) == 2
    assert :ok = Manifest.verify_chunk(manifest, 1, "second chunk")
    assert :ok = Manifest.verify_chunk(manifest, 0, "first chunk")
    assert {:error, :checksum_mismatch} = Manifest.verify_chunk(manifest, 0, "second chunk")
    assert {:error, :checksum_mismatch} = Manifest.verify_chunk(newer, 1, "second chunk")
    assert {:error, :invalid_chunk} = Manifest.verify_chunk(manifest, 2, "third chunk")

    assert {:error, :unsupported_version} =
             Manifest.verify_chunk(
               %{manifest | version: Manifest.version() + 1},
               0,
               "first chunk"
             )
  end
end
