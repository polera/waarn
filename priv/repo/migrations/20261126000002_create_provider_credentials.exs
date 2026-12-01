defmodule Waarn.Repo.Migrations.CreateProviderCredentials do
  use Ecto.Migration

  def change do
    create table(:provider_credentials, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :name, :text, null: false
      add :provider, :text, null: false
      add :encrypted_payload, :binary, null: false
      add :key_preview, :text, null: false, default: ""
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:provider_credentials, [:name])
  end
end
