defmodule Waarn.Repo.Migrations.CreateKeySnapshotManifest do
  use Ecto.Migration

  def change do
    create table(:key_snapshot_manifests, primary_key: false) do
      add :id, :integer, primary_key: true
      add :revision, :bigint, null: false
      add :digests, {:array, :binary}, null: false
    end
  end
end
