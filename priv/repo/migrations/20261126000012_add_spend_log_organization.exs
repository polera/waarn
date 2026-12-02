defmodule Waarn.Repo.Migrations.AddSpendLogOrganization do
  use Ecto.Migration

  def change do
    alter table(:spend_logs) do
      add :organization_id, :uuid
    end

    create index(:spend_logs, [:organization_id, :inserted_at])
  end
end
