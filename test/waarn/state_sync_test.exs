defmodule Waarn.StateSyncTest do
  use ExUnit.Case, async: false

  alias Waarn.{Repo, StateSync, Telemetry}

  @tag skip: if(is_nil(System.get_env("WAARN_TEST_DATABASE_URL")), do: "No test database URL")
  test "exports snapshot and unchanged refreshes and the applied revision of each domain" do
    start_supervised!({Repo, url: System.fetch_env!("WAARN_TEST_DATABASE_URL")})
    Ecto.Migrator.run(Repo, :up, all: true)

    %{rows: heads} = Repo.query!("SELECT domain, revision FROM cluster_state_heads")
    start_supervised!(StateSync)

    on_exit(fn ->
      for domain <- [:identities, :credentials, :deployments, :settings] do
        :persistent_term.erase({StateSync, domain})
      end
    end)

    assert :ok = StateSync.changed()
    metrics = Telemetry.scrape()

    for result <- ["snapshot", "unchanged"] do
      assert metrics =~ ~s(waarn_state_sync_refresh_count{result="#{result}"})

      assert metrics =~
               ~s(waarn_state_sync_refresh_duration_milliseconds_count{result="#{result}"})
    end

    assert length(heads) == 4

    for [domain, revision] <- heads do
      assert metrics =~
               ~r/waarn_state_sync_applied_revision\{domain="#{domain}"\} #{revision}(?:\.0)?$/m
    end
  end
end
