defmodule Warn.KeySyncTest do
  use ExUnit.Case, async: false

  alias Warn.{Auth, KeySync, Repo}

  @tag skip: if(is_nil(System.get_env("WARN_TEST_DATABASE_URL")), do: "No test database URL")
  test "bootstraps virtual keys and catches up after a delete without PubSub" do
    start_supervised!({Repo, url: System.fetch_env!("WARN_TEST_DATABASE_URL")})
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
      assert Warn.Telemetry.scrape() =~ ~s(warn_key_sync_refresh_count{result="delta"})
    after
      delete_key!(key.id)
      Auth.apply_remote_key_delete(key.key_hash, key.id)
    end
  end

  @tag skip: if(is_nil(System.get_env("WARN_TEST_DATABASE_URL")), do: "No test database URL")
  test "rebuilds when the missed revocation is no longer in the change log" do
    start_supervised!({Repo, url: System.fetch_env!("WARN_TEST_DATABASE_URL")})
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

  @tag skip: if(is_nil(System.get_env("WARN_TEST_DATABASE_URL")), do: "No test database URL")
  test "a disconnected BEAM peer catches a revocation from Postgres" do
    url = System.fetch_env!("WARN_TEST_DATABASE_URL")
    start_supervised!({Repo, url: url})
    Ecto.Migrator.run(Repo, :up, all: true)
    ensure_distribution!()

    name = :peer.random_name(~c"warn_key_sync")

    {:ok, peer, remote} =
      :peer.start_link(%{
        name: name,
        connection: :standard_io,
        args: [~c"-setcookie", Atom.to_charlist(Node.get_cookie())]
      })

    try do
      assert :ok = :peer.call(peer, :code, :add_paths, [:code.get_path()])
      assert :ok = :peer.call(peer, Application, :put_env, [:warn, Repo, [url: url]])
      assert :ok = :peer.call(peer, Application, :put_env, [:warn, :start_repo, true])

      assert :ok =
               :peer.call(peer, Application, :put_env, [
                 :warn,
                 :cluster_topologies,
                 [test: [strategy: Cluster.Strategy.Epmd, config: [hosts: []]]]
               ])

      assert :ok = :peer.call(peer, Application, :put_env, [:warn, :key_snapshot_peers, true])
      assert Node.connect(remote)
      assert {:ok, key} = Auth.generate_key()
      assert {:ok, org} = Auth.create_organization(%{"name" => "partition test"})
      credential = "partition-" <> key.id
      assert {:ok, _} = Warn.Credentials.put_credential(credential, :openai, %{api_key: "test"})

      Application.put_env(:warn, :key_snapshot_peers, true)
      on_exit(fn -> Application.delete_env(:warn, :key_snapshot_peers) end)

      try do
        worker = start_supervised!(KeySync)
        :sys.get_state(worker)
        assert {:ok, _} = :peer.call(peer, Application, :ensure_all_started, [:warn])

        assert :ok =
                 await(fn ->
                   match?({:ok, %{id: _}}, :peer.call(peer, Auth, :authenticate, [key.key]))
                 end)

        assert :peer.call(peer, Warn.Telemetry, :scrape, []) =~
                 ~s(warn_key_sync_refresh_count{result="peer_snapshot"})

        assert :ok = await(fn -> :peer.call(peer, Warn.StateSync, :ready?, []) end)
        assert %{id: _} = :peer.call(peer, Auth, :get_organization, [org.id])

        assert {:ok, %{api_key: "test"}} =
                 :peer.call(peer, Warn.Credentials, :fetch_secrets, [credential])

        assert Node.disconnect(remote)
        refute remote in Node.list()
        assert :ok = Auth.delete_key(key.id)
        assert :ok = Auth.delete_organization(org.id)
        assert :ok = Warn.Credentials.delete_credential(credential)

        assert :ok =
                 await(fn ->
                   is_nil(:peer.call(peer, Auth, :get_organization, [org.id])) and
                     :peer.call(peer, Warn.Credentials, :fetch_secrets, [credential]) == :error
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
        Warn.Credentials.delete_credential(credential)
        Auth.delete_organization(org.id)
      end
    after
      :peer.stop(peer)
    end
  end

  @tag skip: if(is_nil(System.get_env("WARN_TEST_DATABASE_URL")), do: "No test database URL")
  test "periodically prunes old revisions and retains the recent catch-up window" do
    start_supervised!({Repo, url: System.fetch_env!("WARN_TEST_DATABASE_URL")})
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

  @tag skip: if(is_nil(System.get_env("WARN_TEST_DATABASE_URL")), do: "No test database URL")
  test "virtual-key authentication fails closed when freshness checks stop" do
    start_supervised!({Repo, url: System.fetch_env!("WARN_TEST_DATABASE_URL")})
    Ecto.Migrator.run(Repo, :up, all: true)
    assert {:ok, key} = Auth.generate_key()

    settings = [
      start_repo: true,
      cluster_topologies: [test: []],
      key_sync_max_staleness_ms: 1_000
    ]

    for {name, value} <- settings do
      old = Application.fetch_env(:warn, name)
      Application.put_env(:warn, name, value)

      on_exit(fn ->
        case old do
          {:ok, previous} -> Application.put_env(:warn, name, previous)
          :error -> Application.delete_env(:warn, name)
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

  defp ensure_distribution! do
    unless Node.alive?() do
      {_, 0} = System.cmd("epmd", ["-daemon"])
      {:ok, _} = :net_kernel.start([:warn_key_sync_test, :shortnames])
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
