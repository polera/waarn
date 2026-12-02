defmodule Waarn.ApplicationMigrationsTest do
  use ExUnit.Case, async: false

  alias Waarn.{Auth, Repo}

  test "release migration requires a configured database" do
    previous = Application.fetch_env(:waarn, Repo)
    Application.delete_env(:waarn, Repo)
    on_exit(fn -> restore_repo_config(previous) end)

    assert_raise RuntimeError, ~r/Database is not configured.*DATABASE_URL/, fn ->
      Waarn.Release.migrate()
    end
  end

  @tag skip: if(is_nil(System.get_env("WAARN_TEST_DATABASE_URL")), do: "No test database URL")
  test "startup requires explicit migrations and hydrates an up-to-date database" do
    url = System.fetch_env!("WAARN_TEST_DATABASE_URL")
    schema = "waarn_migration_test_#{System.unique_integer([:positive])}"
    previous = Application.fetch_env(:waarn, Repo)
    Application.put_env(:waarn, Repo, url: url, parameters: [search_path: schema])

    on_exit(fn ->
      {:ok, repo} = Repo.start_link(url: url, parameters: [search_path: "public"])
      Ecto.Adapters.SQL.query!(Repo, "DROP SCHEMA IF EXISTS \"#{schema}\" CASCADE", [])
      Supervisor.stop(repo)
      restore_repo_config(previous)
    end)

    start_supervised!(Repo)
    Ecto.Adapters.SQL.query!(Repo, "CREATE SCHEMA \"#{schema}\"", [])

    assert {:error, {:database_migration_required, message}} = Waarn.Application.initialize_repo()
    assert message =~ "schema is not initialized"
    assert message =~ "Waarn.Release.migrate()"

    assert %{rows: [[nil]]} =
             Ecto.Adapters.SQL.query!(Repo, "SELECT to_regclass('schema_migrations')", [])

    assert [] = Ecto.Migrator.migrated_versions(Repo)
    assert {:error, {:database_migration_required, message}} = Waarn.Application.initialize_repo()
    assert message =~ "missing migration"
    assert message =~ "Waarn.Release.migrate()"

    assert [] =
             Ecto.Migrator.migrated_versions(Repo,
               skip_table_creation: true,
               migration_lock: false
             )

    stop_supervised!(Repo)
    assert [_] = Waarn.Release.migrate()
    refute Process.whereis(Repo)
    start_supervised!(Repo)

    assert {:ok, org} = Auth.create_organization(%{"name" => "Startup hydration"})
    on_exit(fn -> Auth.apply_remote_org_delete(org.id) end)
    Auth.apply_remote_org_delete(org.id)
    assert is_nil(Auth.get_organization(org.id))

    assert {:ok, :ignore} =
             Repo.transaction(fn ->
               Ecto.Adapters.SQL.query!(Repo, "SET TRANSACTION READ ONLY", [])
               Waarn.Application.initialize_repo()
             end)

    assert %{name: "Startup hydration"} = Auth.get_organization(org.id)
    assert [{:ok, [], _}] = Waarn.Release.migrate()
  end

  defp restore_repo_config({:ok, config}), do: Application.put_env(:waarn, Repo, config)
  defp restore_repo_config(:error), do: Application.delete_env(:waarn, Repo)
end
