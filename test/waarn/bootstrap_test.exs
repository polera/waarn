defmodule Waarn.BootstrapTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Waarn.{Auth, Bootstrap, Repo}
  alias Waarn.Queries.Auth, as: AuthQueries

  @tag :tmp_dir
  test "validates config and rejects malformed inputs without leaking secrets", %{
    tmp_dir: tmp_dir
  } do
    secret_key = "sk-waarn-super-secret-value-never-log-this-1234"

    bad_json_path = Path.join(tmp_dir, "bad.json")
    File.write!(bad_json_path, ~s({"virtual_key": {"key": "#{secret_key}"}, invalid))

    log =
      capture_log(fn ->
        assert {:error, :invalid_json} = Bootstrap.apply_file(bad_json_path)

        error =
          assert_raise RuntimeError, fn ->
            Bootstrap.run(path: bad_json_path)
          end

        refute Exception.message(error) =~ secret_key
      end)

    refute log =~ secret_key

    assert {:error, :missing_bootstrap_path} = Bootstrap.apply_file(nil)
    assert {:error, :missing_bootstrap_path} = Bootstrap.apply_file("   ")

    assert {:error, {:read_failed, :enoent}} =
             Bootstrap.apply_file(Path.join(tmp_dir, "nope.json"))

    assert {:error, :empty_bootstrap_config} = Bootstrap.apply_config(%{})
    assert {:error, {:unknown_fields, ["extra"]}} = Bootstrap.apply_config(%{"extra" => true})

    assert {:error, :missing_virtual_key} =
             Bootstrap.apply_config(%{"virtual_key" => %{"allowed_models" => ["gpt-4o"]}})

    assert {:error, :virtual_key_too_short} =
             Bootstrap.apply_config(%{"virtual_key" => %{"key" => "short"}})

    assert {:error, :sub_key_prefix_not_allowed} =
             Bootstrap.apply_config(%{
               "virtual_key" => %{"key" => "sk-waarn-sub-12345678901234567890123456789012"}
             })

    assert {:error, :global_admin_requires_no_org} =
             Bootstrap.apply_config(%{
               "organization" => %{"name" => "Acme"},
               "team" => %{"name" => "Core"},
               "user" => %{"email" => "admin@acme.test", "role" => "global_admin"}
             })

    assert {:error, :invalid_role} =
             Bootstrap.apply_config(%{
               "user" => %{"email" => "admin@acme.test", "role" => "admin"}
             })

    assert {:error, :invalid_expires_at} =
             Bootstrap.apply_config(%{
               "virtual_key" => %{"key" => secret_key, "expires_at" => "not-a-timestamp"}
             })

    assert {:error, :database_not_configured} =
             Bootstrap.apply_config(%{"organization" => %{"name" => "Acme"}})
  end

  describe "database integration" do
    @describetag skip:
                   if(is_nil(System.get_env("WAARN_TEST_DATABASE_URL")),
                     do: "No test database URL"
                   )

    setup do
      db_url = System.fetch_env!("WAARN_TEST_DATABASE_URL")
      start_supervised!({Repo, url: db_url, pool_size: 10})
      Ecto.Migrator.run(Repo, :up, all: true)
      truncate_auth_tables()
      Auth.reset()

      on_exit(fn ->
        System.delete_env("WAARN_BOOTSTRAP_PATH")
        Auth.reset()
      end)

      :ok
    end

    @tag :tmp_dir
    test "bootstraps org, team, org_admin user, and explicit virtual key idempotently without overwriting or leaking secrets",
         %{tmp_dir: tmp_dir} do
      raw_key = "sk-waarn-bootstrap-secret-key-9876543210abcdef"
      config_path = Path.join(tmp_dir, "bootstrap.json")

      config = %{
        "organization" => %{
          "name" => "Acme Corp",
          "max_budget_usd" => 1000.0,
          "max_sub_key_ttl_seconds" => 86_400
        },
        "team" => %{
          "name" => "Platform",
          "max_budget_usd" => 500.0,
          "rpm_limit" => 120,
          "tpm_limit" => 100_000
        },
        "user" => %{
          "email" => "Admin@Acme.Test",
          "role" => "org_admin",
          "max_budget_usd" => 250.0
        },
        "virtual_key" => %{
          "key" => raw_key,
          "allowed_models" => ["gpt-4o", "claude-sonnet-4"],
          "max_budget_usd" => 100.0,
          "rpm_limit" => 60,
          "tpm_limit" => 50_000
        }
      }

      File.write!(config_path, Jason.encode!(config))
      System.put_env("WAARN_BOOTSTRAP_PATH", config_path)

      %{rows: [[initial_key_rev]]} =
        Repo.query!("SELECT revision FROM key_sync_head WHERE id = 1")

      %{rows: [[initial_id_rev]]} =
        Repo.query!("SELECT revision FROM cluster_state_heads WHERE domain = 'identities'")

      first_log =
        capture_log(fn ->
          assert {:ok, summary} = Bootstrap.run()
          assert summary.organization.status == :created
          assert summary.team.status == :created
          assert summary.user.status == :created
          assert summary.virtual_key.status == :created
          assert summary.virtual_key.key_prefix == "sk-waarn-boo"
          refute inspect(summary) =~ raw_key
          send(self(), {:first_summary, summary})
        end)

      assert_received {:first_summary, first_summary}
      refute first_log =~ raw_key

      %{rows: [[next_key_rev]]} = Repo.query!("SELECT revision FROM key_sync_head WHERE id = 1")

      %{rows: [[next_id_rev]]} =
        Repo.query!("SELECT revision FROM cluster_state_heads WHERE domain = 'identities'")

      assert next_key_rev > initial_key_rev
      assert next_id_rev > initial_id_rev

      Auth.hydrate_from_repo()
      assert {:ok, principal} = Auth.authenticate(raw_key)
      assert principal.id == first_summary.virtual_key.id
      assert principal.organization_id == first_summary.organization.id
      assert principal.team_id == first_summary.team.id
      assert principal.user_id == first_summary.user.id
      assert principal.allowed_models == ["gpt-4o", "claude-sonnet-4"]
      assert Auth.organization_admin_id(principal) == first_summary.organization.id

      Repo.query!(
        "UPDATE organizations SET max_budget_usd = 2500 WHERE id = $1",
        [Ecto.UUID.dump!(first_summary.organization.id)]
      )

      Repo.query!(
        "UPDATE api_keys SET allowed_models = $1, max_budget_usd = 777 WHERE id = $2",
        [["custom-model"], Ecto.UUID.dump!(first_summary.virtual_key.id)]
      )

      second_log =
        capture_log(fn ->
          assert {:ok, second_summary} = Bootstrap.run()
          assert second_summary.status == :already_bootstrapped
          assert second_summary.organization_id == first_summary.organization.id
          assert second_summary.team_id == first_summary.team.id
          assert second_summary.user_id == first_summary.user.id
          assert second_summary.key_id == first_summary.virtual_key.id
          refute inspect(second_summary) =~ raw_key
        end)

      refute second_log =~ raw_key

      assert table_count("organizations") == 1
      assert table_count("teams") == 1
      assert table_count("users") == 1
      assert table_count("api_keys") == 1

      {:ok, [key_row]} = AuthQueries.find_api_key_by_hash(key_hash: Auth.hash_key(raw_key))
      assert key_row.allowed_models == ["custom-model"]
      assert Decimal.to_float(key_row.max_budget_usd) == 777.0

      %{rows: [[org_budget]]} =
        Repo.query!(
          "SELECT max_budget_usd FROM organizations WHERE id = $1",
          [Ecto.UUID.dump!(first_summary.organization.id)]
        )

      assert Decimal.to_float(org_budget) == 2500.0

      {:ok, _} = AuthQueries.delete_api_key_by_hash(key_hash: Auth.hash_key(raw_key))
      assert table_count("api_keys") == 0

      assert {:ok, %{status: :already_bootstrapped}} = Bootstrap.run()
      assert table_count("api_keys") == 0
    end

    @tag :tmp_dir
    test "serializes concurrent bootstrap invocations safely", %{tmp_dir: tmp_dir} do
      raw_key = "sk-waarn-concurrent-secret-key-0123456789abcd"
      config_path = Path.join(tmp_dir, "bootstrap.json")

      File.write!(
        config_path,
        Jason.encode!(%{
          "organization" => %{"name" => "Concurrent Org"},
          "team" => %{"name" => "Core"},
          "user" => %{"email" => "concurrent@acme.test", "role" => "org_admin"},
          "virtual_key" => %{"key" => raw_key}
        })
      )

      results =
        1..8
        |> Enum.map(fn _ -> Task.async(fn -> Bootstrap.run(path: config_path) end) end)
        |> Task.await_many(15_000)

      summaries = Enum.map(results, fn {:ok, summary} -> summary end)

      created = Enum.filter(summaries, &(&1.status == :bootstrapped))
      skipped = Enum.filter(summaries, &(&1.status == :already_bootstrapped))

      assert length(created) == 1
      assert length(skipped) == 7

      [winner] = created

      for entry <- skipped do
        assert entry.organization_id == winner.organization.id
        assert entry.team_id == winner.team.id
        assert entry.user_id == winner.user.id
        assert entry.key_id == winner.virtual_key.id
      end

      assert table_count("organizations") == 1
      assert table_count("teams") == 1
      assert table_count("users") == 1
      assert table_count("api_keys") == 1
      assert table_count("bootstrap_marker") == 1
    end

    @tag :tmp_dir
    test "supports YAML config and global_admin bootstrap without a team", %{tmp_dir: tmp_dir} do
      raw_key = "sk-waarn-global-admin-yaml-key-abcdef1234567890"
      config_path = Path.join(tmp_dir, "bootstrap.yaml")

      File.write!(config_path, """
      organization:
        name: Default Org
      user:
        email: root@acme.test
        role: global_admin
      virtual_key:
        key: #{raw_key}
      """)

      assert {:ok, summary} = Bootstrap.run(path: config_path)
      assert summary.organization.status == :created
      assert summary.team == nil
      assert summary.user.status == :created
      assert summary.virtual_key.status == :created

      Auth.hydrate_from_repo()
      assert {:ok, principal} = Auth.authenticate(raw_key)
      assert Auth.global_admin?(principal)
    end

    test "rolls back atomically when existing data is ambiguous" do
      now = DateTime.utc_now()

      for _ <- 1..2 do
        {:ok, _} =
          AuthQueries.insert_organization(%{
            id: Ecto.UUID.dump!(Ecto.UUID.generate()),
            name: "Duplicate Org",
            max_budget_usd: nil,
            budget_reset_at: nil,
            max_sub_key_ttl_seconds: nil,
            inserted_at: now,
            updated_at: now
          })
      end

      assert {:error, {:ambiguous_organization, "Duplicate Org"}} =
               Bootstrap.apply_config(%{
                 "organization" => %{"name" => "Duplicate Org"},
                 "user" => %{"email" => "orphan@acme.test", "role" => "member"},
                 "virtual_key" => %{"key" => "sk-waarn-should-rollback-1234567890abcdef"}
               })

      assert table_count("users") == 0
      assert table_count("api_keys") == 0
    end
  end

  @tag :tmp_dir
  @tag skip: if(is_nil(System.get_env("WAARN_TEST_DATABASE_URL")), do: "No test database URL")
  test "runs via Ecto.Migrator.with_repo when Repo is not pre-started without starting endpoints",
       %{tmp_dir: tmp_dir} do
    db_url = System.fetch_env!("WAARN_TEST_DATABASE_URL")
    previous_repo_cfg = Application.get_env(:waarn, Repo)

    Application.put_env(:waarn, Repo, url: db_url, pool_size: 2)

    on_exit(fn ->
      System.delete_env("WAARN_BOOTSTRAP_PATH")

      if is_nil(previous_repo_cfg) do
        Application.delete_env(:waarn, Repo)
      else
        Application.put_env(:waarn, Repo, previous_repo_cfg)
      end
    end)

    {:ok, _, _} =
      Ecto.Migrator.with_repo(Repo, fn repo ->
        Ecto.Migrator.run(repo, :up, all: true)

        repo.query!(
          "TRUNCATE bootstrap_marker, api_keys, users, teams, organizations RESTART IDENTITY CASCADE"
        )
      end)

    assert Process.whereis(Repo) == nil

    config_path = Path.join(tmp_dir, "bootstrap.json")
    raw_key = "sk-waarn-standalone-eval-key-1234567890abcdef"

    File.write!(
      config_path,
      Jason.encode!(%{
        "organization" => %{"name" => "Standalone Org"},
        "user" => %{"email" => "standalone@acme.test", "role" => "global_admin"},
        "virtual_key" => %{"key" => raw_key}
      })
    )

    System.put_env("WAARN_BOOTSTRAP_PATH", config_path)

    assert {:ok, %{status: :bootstrapped} = summary} = Bootstrap.run()
    assert summary.organization.status == :created
    assert summary.user.status == :created
    assert summary.virtual_key.status == :created
    assert Process.whereis(Repo) == nil
    assert {:ok, %{status: :already_bootstrapped}} = Bootstrap.run()
    assert Process.whereis(Repo) == nil
  end

  defp truncate_auth_tables do
    Repo.query!(
      "TRUNCATE bootstrap_marker, api_keys, users, teams, organizations RESTART IDENTITY CASCADE"
    )
  end

  defp table_count(table) do
    %{rows: [[count]]} = Repo.query!("SELECT count(*) FROM #{table}")
    count
  end
end
