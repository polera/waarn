defmodule Waarn.KeySyncTest do
  use ExUnit.Case, async: false

  alias Waarn.{
    Auth,
    KeySnapshotManifest,
    KeySnapshotPeers,
    KeySnapshotTrace,
    KeySync,
    Repo,
    Telemetry
  }

  @tag skip: if(is_nil(System.get_env("WAARN_TEST_DATABASE_URL")), do: "No test database URL")
  test "bootstraps virtual keys and catches up after a delete without PubSub" do
    start_supervised!({Repo, url: System.fetch_env!("WAARN_TEST_DATABASE_URL")})
    Ecto.Migrator.run(Repo, :up, all: true)

    assert {:ok, key} = Auth.generate_key()

    try do
      worker = start_supervised!(KeySync)
      {_, table} = :sys.get_state(worker)
      assert {:ok, %{id: id}} = KeySync.lookup(key.key_hash)
      assert id == key.id

      revision = revision!()

      assert {:error, :test_rollback} =
               Repo.transaction(fn ->
                 delete_key!(id)
                 assert revision!() == revision + 1
                 Repo.rollback(:test_rollback)
               end)

      assert revision!() == revision
      assert {:ok, %{id: ^id}} = KeySync.lookup(key.key_hash)

      delete_key!(id)
      assert revision!() == revision + 1
      assert :ok = await_revocation(key.key_hash, System.monotonic_time(:millisecond) + 5_000)
      assert {_, ^table} = :sys.get_state(worker)
      assert Waarn.Telemetry.scrape() =~ ~s(waarn_key_sync_refresh_count{result="delta"})
    after
      delete_key!(key.id)
      Auth.apply_remote_key_delete(key.key_hash, key.id)
    end
  end

  @tag skip: if(is_nil(System.get_env("WAARN_TEST_DATABASE_URL")), do: "No test database URL")
  test "rebuilds when the missed revocation is no longer in the change log" do
    start_supervised!({Repo, url: System.fetch_env!("WAARN_TEST_DATABASE_URL")})
    Ecto.Migrator.run(Repo, :up, all: true)
    assert {:ok, key} = Auth.generate_key()

    try do
      worker = start_supervised!(KeySync)
      {revision, original_table} = :sys.get_state(worker)
      assert {:ok, _} = KeySync.lookup(key.key_hash)

      assert {:ok, _} =
               Repo.transaction(fn ->
                 delete_key!(key.id)
                 Repo.query!("DELETE FROM key_changes WHERE revision = $1", [revision + 1])
               end)

      assert :ok = await_revocation(key.key_hash, System.monotonic_time(:millisecond) + 5_000)
      assert {next_revision, replacement_table} = :sys.get_state(worker)
      assert next_revision == revision + 1
      refute replacement_table == original_table
    after
      delete_key!(key.id)
      Auth.apply_remote_key_delete(key.key_hash, key.id)
    end
  end

  @tag skip: if(is_nil(System.get_env("WAARN_TEST_DATABASE_URL")), do: "No test database URL")
  test "a disconnected BEAM peer catches a revocation from Postgres" do
    url = System.fetch_env!("WAARN_TEST_DATABASE_URL")
    start_supervised!({Repo, url: url})
    Ecto.Migrator.run(Repo, :up, all: true)
    ensure_distribution!()

    name = :peer.random_name(~c"waarn_key_sync")

    {:ok, peer, remote} =
      :peer.start_link(%{
        name: name,
        connection: :standard_io,
        args: [~c"-setcookie", Atom.to_charlist(Node.get_cookie())]
      })

    try do
      assert :ok = :peer.call(peer, :code, :add_paths, [:code.get_path()])
      assert :ok = :peer.call(peer, Application, :put_env, [:waarn, Repo, [url: url]])
      assert :ok = :peer.call(peer, Application, :put_env, [:waarn, :start_repo, true])

      assert :ok =
               :peer.call(peer, Application, :put_env, [
                 :waarn,
                 :cluster_topologies,
                 [test: [strategy: Cluster.Strategy.Epmd, config: [hosts: []]]]
               ])

      assert :ok = :peer.call(peer, Application, :put_env, [:waarn, :key_snapshot_peers, true])
      assert Node.connect(remote)
      assert {:ok, key} = Auth.generate_key()
      assert {:ok, org} = Auth.create_organization(%{"name" => "partition test"})
      credential = "partition-" <> key.id
      assert {:ok, _} = Waarn.Credentials.put_credential(credential, :openai, %{api_key: "test"})

      Application.put_env(:waarn, :key_snapshot_peers, true)
      on_exit(fn -> Application.delete_env(:waarn, :key_snapshot_peers) end)

      try do
        worker = start_supervised!(KeySync)
        :sys.get_state(worker)
        assert {:ok, _} = :peer.call(peer, Application, :ensure_all_started, [:waarn])

        assert :ok =
                 await(fn ->
                   match?({:ok, %{id: _}}, :peer.call(peer, Auth, :authenticate, [key.key]))
                 end)

        assert :peer.call(peer, Waarn.Telemetry, :scrape, []) =~
                 ~s(waarn_key_sync_refresh_count{result="peer_snapshot"})

        assert :ok = await(fn -> :peer.call(peer, Waarn.StateSync, :ready?, []) end)
        assert %{id: _} = :peer.call(peer, Auth, :get_organization, [org.id])

        assert {:ok, %{api_key: "test"}} =
                 :peer.call(peer, Waarn.Credentials, :fetch_secrets, [credential])

        assert Node.disconnect(remote)
        refute remote in Node.list()
        assert :ok = Auth.delete_key(key.id)
        assert :ok = Auth.delete_organization(org.id)
        assert :ok = Waarn.Credentials.delete_credential(credential)

        assert :ok =
                 await(fn ->
                   is_nil(:peer.call(peer, Auth, :get_organization, [org.id])) and
                     :peer.call(peer, Waarn.Credentials, :fetch_secrets, [credential]) == :error
                 end)

        assert :ok =
                 await(fn ->
                   :peer.call(peer, Auth, :authenticate, [key.key]) == {:error, :invalid_api_key}
                 end)

        assert Node.connect(remote)
        assert {:error, :invalid_api_key} = :peer.call(peer, Auth, :authenticate, [key.key])
        revision = revision!()

        assert :ok =
                 await(fn ->
                   match?(
                     %{rows: [[^revision]]},
                     Repo.query!("SELECT revision FROM key_snapshot_manifests WHERE id = 1")
                   )
                 end)
      after
        delete_key!(key.id)
        Auth.apply_remote_key_delete(key.key_hash, key.id)
        Waarn.Credentials.delete_credential(credential)
        Auth.delete_organization(org.id)
      end
    after
      :peer.stop(peer)
    end
  end

  @tag skip: if(is_nil(System.get_env("WAARN_TEST_DATABASE_URL")), do: "No test database URL")
  test "periodically prunes old revisions and retains the recent catch-up window" do
    start_supervised!({Repo, url: System.fetch_env!("WAARN_TEST_DATABASE_URL")})
    Ecto.Migrator.run(Repo, :up, all: true)

    assert {:error, :test_rollback} =
             Repo.transaction(fn ->
               last = (div(revision!(), 1_000) + 12) * 1_000
               id = Ecto.UUID.generate() |> Ecto.UUID.dump!()

               Repo.query!(
                 """
                 INSERT INTO key_changes (revision, key_id, operation)
                 SELECT revision, $3, 'upsert' FROM generate_series($1::bigint, $2::bigint) AS revision
                 ORDER BY revision
                 """,
                 [last - 10_000, last, id]
               )

               assert %{rows: [[10_000, first, ^last]]} =
                        Repo.query!(
                          "SELECT count(*), min(revision), max(revision) FROM key_changes WHERE key_id = $1",
                          [id]
                        )

               assert first == last - 9_999
               Repo.rollback(:test_rollback)
             end)
  end

  @tag skip: if(is_nil(System.get_env("WAARN_TEST_DATABASE_URL")), do: "No test database URL")
  test "virtual-key authentication fails closed when freshness checks stop" do
    start_supervised!({Repo, url: System.fetch_env!("WAARN_TEST_DATABASE_URL")})
    Ecto.Migrator.run(Repo, :up, all: true)
    assert {:ok, key} = Auth.generate_key()

    settings = [
      start_repo: true,
      cluster_topologies: [test: []],
      key_sync_max_staleness_ms: 1_000
    ]

    for {name, value} <- settings do
      old = Application.fetch_env(:waarn, name)
      Application.put_env(:waarn, name, value)

      on_exit(fn ->
        case old do
          {:ok, previous} -> Application.put_env(:waarn, name, previous)
          :error -> Application.delete_env(:waarn, name)
        end
      end)
    end

    try do
      refute KeySync.ready?()
      assert {:error, :key_sync_unavailable} = Auth.authenticate(key.key)

      worker = start_supervised!(KeySync)
      assert :ok = await(&KeySync.ready?/0)
      assert {:ok, %{type: :virtual_key}} = Auth.authenticate(key.key)

      :ok = :sys.suspend(worker)

      try do
        assert :ok = await(fn -> not KeySync.ready?() end)
        assert {:error, :key_sync_unavailable} = Auth.authenticate(key.key)
      after
        :sys.resume(worker)
      end

      send(worker, {:nodeup, :peer@host})
      assert :ok = await(&KeySync.ready?/0)
      assert {:ok, %{type: :virtual_key}} = Auth.authenticate(key.key)
    after
      delete_key!(key.id)
      Auth.apply_remote_key_delete(key.key_hash, key.id)
    end
  end

  @tag skip: if(is_nil(System.get_env("WAARN_TEST_DATABASE_URL")), do: "No test database URL")
  test "bootstraps verified multi-chunk virtual-key snapshots from two live BEAM peers" do
    url = System.fetch_env!("WAARN_TEST_DATABASE_URL")
    start_supervised!({Repo, url: url})
    Ecto.Migrator.run(Repo, :up, all: true)
    ensure_distribution!()
    put_env_on_exit(:key_snapshot_peers, true)

    keys = insert_bulk_keys!(502)
    keys_by_id = Map.new(keys, &{&1.id, &1})

    try do
      revision = revision!()
      start_supervised!(KeySync)

      assert :ok =
               await(fn ->
                 match?(
                   [
                     {:peer_snapshot, %KeySnapshotManifest{revision: ^revision, digests: digests},
                      _}
                   ]
                   when tuple_size(digests) >= 2,
                   :ets.lookup(KeySync, :peer_snapshot)
                 )
               end)

      [{:peer_snapshot, manifest, chunks}] = :ets.lookup(KeySync, :peer_snapshot)
      chunk_count = KeySnapshotManifest.count(manifest)
      assert chunk_count >= 2

      chunk_0_key = chunk_sample_key!(elem(chunks, 0), keys_by_id)
      chunk_1_key = chunk_sample_key!(elem(chunks, 1), keys_by_id)
      chunk_0_id = chunk_0_key.id
      chunk_1_id = chunk_1_key.id

      {seed_peer, seed_node} = start_waarn_peer!(url, ~c"waarn_seed")

      try do
        assert Node.connect(seed_node)

        assert {:ok, _} =
                 :peer.call(seed_peer, Application, :ensure_all_started, [:waarn], 30_000)

        assert :ok =
                 await(
                   fn -> :peer.call(seed_peer, KeySnapshotPeers, :available?, [manifest]) end,
                   System.monotonic_time(:millisecond) + 10_000
                 )

        {joiner_peer, joiner_node} = start_waarn_peer!(url, ~c"waarn_joiner")

        try do
          assert {:ok, _} = :peer.call(joiner_peer, KeySnapshotTrace, :start, [])
          assert Node.connect(joiner_node)
          assert :peer.call(joiner_peer, Node, :connect, [seed_node], 30_000)

          assert :ok =
                   await(
                     fn ->
                       peers = :peer.call(joiner_peer, Node, :list, [])
                       node() in peers and seed_node in peers
                     end,
                     System.monotonic_time(:millisecond) + 30_000
                   )

          assert {:ok, _} =
                   :peer.call(joiner_peer, Application, :ensure_all_started, [:waarn], 30_000)

          assert :ok =
                   await(
                     fn ->
                       :peer.call(joiner_peer, KeySync, :ready?, []) and
                         match?(
                           {:ok, %{id: ^chunk_0_id}},
                           :peer.call(joiner_peer, Auth, :authenticate, [chunk_0_key.key])
                         ) and
                         match?(
                           {:ok, %{id: ^chunk_1_id}},
                           :peer.call(joiner_peer, Auth, :authenticate, [chunk_1_key.key])
                         )
                     end,
                     System.monotonic_time(:millisecond) + 10_000
                   )

          assert {^revision, _} = :peer.call(joiner_peer, :sys, :get_state, [KeySync])

          metrics = :peer.call(joiner_peer, Telemetry, :scrape, [])
          assert metrics =~ ~s(waarn_key_sync_refresh_count{result="peer_snapshot"})
          refute metrics =~ ~s(waarn_key_sync_refresh_count{result="snapshot"})

          assert :ok =
                   await(fn ->
                     events = :peer.call(joiner_peer, KeySnapshotTrace, :events, [])

                     Enum.count(events.chunks, &(elem(&1, 1) == revision)) >= chunk_count and
                       Enum.count(events.verifications, &(elem(&1, 0) == revision)) >= chunk_count
                   end)

          events = :peer.call(joiner_peer, KeySnapshotTrace, :events, [])
          chunk_fetches = Enum.filter(events.chunks, &(elem(&1, 1) == revision))
          verifications = Enum.filter(events.verifications, &(elem(&1, 0) == revision))
          expected_indices = MapSet.new(0..(chunk_count - 1))

          assert Enum.all?(chunk_fetches, &(elem(&1, 3) == :ok))
          assert MapSet.new(chunk_fetches, &elem(&1, 0)) == MapSet.new([node(), seed_node])
          assert MapSet.new(chunk_fetches, &elem(&1, 2)) == expected_indices

          assert Enum.all?(verifications, &(elem(&1, 2) == :ok))
          assert MapSet.new(verifications, &elem(&1, 1)) == expected_indices
        after
          :peer.stop(joiner_peer)
        end
      after
        :peer.stop(seed_peer)
      end
    after
      stop_supervised(KeySync)
      delete_keys!(Enum.map(keys, & &1.id))
    end
  end

  @tag skip: if(is_nil(System.get_env("WAARN_TEST_DATABASE_URL")), do: "No test database URL")
  test "falls back to Postgres when live peers exist but the authoritative manifest uses an unsupported format" do
    url = System.fetch_env!("WAARN_TEST_DATABASE_URL")
    start_supervised!({Repo, url: url})
    Ecto.Migrator.run(Repo, :up, all: true)
    ensure_distribution!()
    put_env_on_exit(:key_snapshot_peers, true)

    assert {:ok, key} = Auth.generate_key()
    key_id = key.id

    try do
      revision = revision!()
      start_supervised!(KeySync)

      assert :ok =
               await(fn ->
                 match?(
                   [{:peer_snapshot, %KeySnapshotManifest{revision: ^revision}, _}],
                   :ets.lookup(KeySync, :peer_snapshot)
                 )
               end)

      [{:peer_snapshot, manifest, _}] = :ets.lookup(KeySync, :peer_snapshot)

      {seed_peer, seed_node} = start_waarn_peer!(url, ~c"waarn_mixed_seed")

      try do
        assert Node.connect(seed_node)

        assert {:ok, _} =
                 :peer.call(seed_peer, Application, :ensure_all_started, [:waarn], 30_000)

        assert :ok =
                 await(
                   fn -> :peer.call(seed_peer, KeySnapshotPeers, :available?, [manifest]) end,
                   System.monotonic_time(:millisecond) + 10_000
                 )

        unsupported_version = KeySnapshotManifest.version() + 1

        Repo.query!(
          """
          INSERT INTO key_snapshot_manifests (id, revision, digests, format_version)
          VALUES (1, $1, $2, $3)
          ON CONFLICT (id) DO UPDATE SET
            revision = EXCLUDED.revision,
            digests = EXCLUDED.digests,
            format_version = EXCLUDED.format_version
          """,
          [revision, Tuple.to_list(manifest.digests), unsupported_version]
        )

        {joiner_peer, joiner_node} = start_waarn_peer!(url, ~c"waarn_mixed_joiner")

        try do
          assert {:ok, _} = :peer.call(joiner_peer, KeySnapshotTrace, :start, [])
          assert Node.connect(joiner_node)
          assert :peer.call(joiner_peer, Node, :connect, [seed_node], 30_000)

          assert :ok =
                   await(
                     fn ->
                       peers = :peer.call(joiner_peer, Node, :list, [])
                       node() in peers and seed_node in peers
                     end,
                     System.monotonic_time(:millisecond) + 30_000
                   )

          assert {:ok, _} =
                   :peer.call(joiner_peer, Application, :ensure_all_started, [:waarn], 30_000)

          assert :ok =
                   await(
                     fn ->
                       :peer.call(joiner_peer, KeySync, :ready?, []) and
                         match?(
                           {:ok, %{id: ^key_id}},
                           :peer.call(joiner_peer, Auth, :authenticate, [key.key])
                         )
                     end,
                     System.monotonic_time(:millisecond) + 10_000
                   )

          assert {^revision, _} = :peer.call(joiner_peer, :sys, :get_state, [KeySync])

          metrics = :peer.call(joiner_peer, Telemetry, :scrape, [])
          assert metrics =~ ~s(waarn_key_snapshot_fallback_count{reason="incompatible_format"})
          assert metrics =~ ~s(waarn_key_sync_refresh_count{result="snapshot"})
          refute metrics =~ ~s(waarn_key_sync_refresh_count{result="peer_snapshot"})

          events = :peer.call(joiner_peer, KeySnapshotTrace, :events, [])
          assert events.chunks == []

          assert %{rows: [[^revision, ^unsupported_version]]} =
                   Repo.query!(
                     "SELECT revision, format_version FROM key_snapshot_manifests WHERE id = 1"
                   )
        after
          :peer.stop(joiner_peer)
        end
      after
        :peer.stop(seed_peer)
      end
    after
      stop_supervised(KeySync)
      delete_key!(key.id)
      Auth.apply_remote_key_delete(key.key_hash, key.id)
      Repo.query!("DELETE FROM key_snapshot_manifests WHERE id = 1")
    end
  end

  defp start_waarn_peer!(url, prefix) do
    {:ok, peer, node_name} =
      :peer.start_link(%{
        name: :peer.random_name(prefix),
        host: ~c"localhost",
        longnames: false,
        connection: :standard_io,
        args: [~c"-setcookie", Atom.to_charlist(Node.get_cookie())]
      })

    assert :ok = :peer.call(peer, :code, :add_paths, [:code.get_path()])
    assert :ok = :peer.call(peer, Application, :put_env, [:waarn, Repo, [url: url]])
    assert :ok = :peer.call(peer, Application, :put_env, [:waarn, :start_repo, true])

    assert :ok =
             :peer.call(peer, Application, :put_env, [
               :waarn,
               :cluster_topologies,
               [test: [strategy: Cluster.Strategy.Epmd, config: [hosts: []]]]
             ])

    assert :ok = :peer.call(peer, Application, :put_env, [:waarn, :key_snapshot_peers, true])

    {peer, node_name}
  end

  defp put_env_on_exit(name, value) do
    old = Application.fetch_env(:waarn, name)
    Application.put_env(:waarn, name, value)

    on_exit(fn ->
      case old do
        {:ok, previous} -> Application.put_env(:waarn, name, previous)
        :error -> Application.delete_env(:waarn, name)
      end
    end)
  end

  defp insert_bulk_keys!(count) do
    keys =
      for i <- 1..count do
        id = Ecto.UUID.generate()

        raw_key =
          "sk-waarn-bulk-#{i}-" <>
            (:crypto.strong_rand_bytes(16) |> Base.url_encode64(padding: false))

        %{
          id: id,
          key: raw_key,
          key_prefix: String.slice(raw_key, 0, 12),
          key_hash: Auth.hash_key(raw_key)
        }
      end

    Repo.query!(
      """
      INSERT INTO api_keys (id, key_prefix, key_hash, allowed_models, inserted_at, updated_at)
      SELECT id, key_prefix, key_hash, '{}'::text[], NOW(), NOW()
      FROM UNNEST($1::uuid[], $2::text[], $3::text[]) AS t(id, key_prefix, key_hash)
      """,
      [
        Enum.map(keys, &Ecto.UUID.dump!(&1.id)),
        Enum.map(keys, & &1.key_prefix),
        Enum.map(keys, & &1.key_hash)
      ]
    )

    keys
  end

  defp delete_keys!(ids) do
    Repo.query!("DELETE FROM api_keys WHERE id = ANY($1::uuid[])", [
      Enum.map(ids, &Ecto.UUID.dump!/1)
    ])
  end

  defp chunk_sample_key!(chunk_binary, keys_by_id) do
    chunk_binary
    |> :erlang.binary_to_term([:safe])
    |> Enum.find_value(fn record -> Map.get(keys_by_id, record.id) end)
    |> case do
      nil -> raise "no test key found in snapshot chunk"
      key -> key
    end
  end

  defp ensure_distribution! do
    unless Node.alive?() do
      {_, 0} = System.cmd("epmd", ["-daemon"])
      {:ok, _} = :net_kernel.start([:waarn_key_sync_test, :shortnames])
      on_exit(fn -> :net_kernel.stop() end)
    end
  end

  defp await(fun, deadline \\ System.monotonic_time(:millisecond) + 5_000) do
    cond do
      fun.() ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        {:error, :timeout}

      true ->
        Process.sleep(20)
        await(fun, deadline)
    end
  end

  defp revision! do
    %{rows: [[revision]]} = Repo.query!("SELECT revision FROM key_sync_head WHERE id = 1")
    revision
  end

  defp delete_key!(id) do
    Repo.query!("DELETE FROM api_keys WHERE id = $1", [Ecto.UUID.dump!(id)])
  end

  defp await_revocation(hash, deadline) do
    case KeySync.lookup(hash) do
      :error ->
        :ok

      result ->
        if System.monotonic_time(:millisecond) >= deadline do
          {:error, result}
        else
          Process.sleep(20)
          await_revocation(hash, deadline)
        end
    end
  end
end
