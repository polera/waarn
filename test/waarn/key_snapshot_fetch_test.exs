defmodule Waarn.KeySnapshotFetchTest do
  use ExUnit.Case, async: true

  alias Waarn.{KeySnapshotFetch, KeySnapshotManifest}

  test "distributes chunks across peers and falls back for a slow or corrupt peer" do
    manifest = KeySnapshotManifest.build(42, ["one", "two", "three"])
    caller = self()

    peer = fn
      :first, ^manifest, 0 ->
        send(caller, {:requested, :first, 0})
        {:ok, "one"}

      :second, ^manifest, 1 ->
        send(caller, {:requested, :second, 1})
        Process.sleep(:infinity)

      :first, ^manifest, 2 ->
        {:ok, "corrupt"}
    end

    source = fn ^manifest, index ->
      send(caller, {:fallback, index})
      {:ok, Enum.at(["one", "two", "three"], index)}
    end

    assert {:ok, ["one", "two", "three"]} =
             KeySnapshotFetch.fetch(manifest, [:first, :second], peer, source, peer_timeout: 100)

    assert_received {:requested, :first, 0}
    assert_received {:requested, :second, 1}
    assert_received {:fallback, 1}
    assert_received {:fallback, 2}
    refute_received {:fallback, 0}
  end

  test "rejects a snapshot when neither source supplies a verified chunk" do
    manifest = KeySnapshotManifest.build(42, ["one"])

    assert {:error, {:chunk_unavailable, 0}} =
             KeySnapshotFetch.fetch(
               manifest,
               [:peer],
               fn _, _, _ -> exit(:noconnection) end,
               fn _, _ -> {:ok, "wrong"} end
             )
  end

  test "falls back to source when peer task crashes unexpectedly" do
    manifest = KeySnapshotManifest.build(42, ["one"])

    assert {:ok, ["one"]} =
             KeySnapshotFetch.fetch(
               manifest,
               [:peer],
               fn _, _, _ -> Process.exit(self(), :kill) end,
               fn _, 0 -> {:ok, "one"} end
             )
  end
end
