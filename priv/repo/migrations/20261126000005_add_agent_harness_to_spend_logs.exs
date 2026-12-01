defmodule Waarn.Repo.Migrations.AddAgentHarnessToSpendLogs do
  use Ecto.Migration

  def change do
    alter table(:spend_logs) do
      add :agent_harness, :text
      add :agent_version, :text
    end
  end
end
