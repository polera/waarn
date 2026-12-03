defmodule Waarn.Repo.Migrations.AddErrorDetailToSpendLogs do
  use Ecto.Migration

  def change do
    alter table(:spend_logs) do
      add :error_detail, :text
    end
  end
end
