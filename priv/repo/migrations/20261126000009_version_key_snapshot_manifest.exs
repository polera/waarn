defmodule Waarn.Repo.Migrations.VersionKeySnapshotManifest do
  use Ecto.Migration

  def change do
    alter table(:key_snapshot_manifests) do
      add :format_version, :integer, null: false, default: 1
    end
  end
end
