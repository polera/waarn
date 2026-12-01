defmodule Waarn.Repo.Migrations.CreateRoutingSettings do
  use Ecto.Migration

  def change do
    create table(:routing_settings, primary_key: false) do
      add :name, :text, primary_key: true
      add :settings, :map, null: false
    end
  end
end
