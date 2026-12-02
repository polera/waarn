defmodule Waarn.Repo.Migrations.CreateBootstrapMarker do
  use Ecto.Migration

  def change do
    create table(:bootstrap_marker, primary_key: false) do
      add :id, :integer, primary_key: true
      add :organization_id, :uuid
      add :team_id, :uuid
      add :user_id, :uuid
      add :key_id, :uuid
      add :bootstrapped_at, :utc_datetime_usec, null: false
    end

    create constraint(:bootstrap_marker, :bootstrap_marker_singleton, check: "id = 1")
  end
end
