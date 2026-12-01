defmodule Waarn.Repo.Migrations.AddSpendLogFilterIndexes do
  use Ecto.Migration

  def change do
    create index(:spend_logs, [:inserted_at])
    create index(:spend_logs, [:user_id, :inserted_at])
  end
end
