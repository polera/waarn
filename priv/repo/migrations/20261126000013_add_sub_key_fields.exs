defmodule Waarn.Repo.Migrations.AddSubKeyFields do
  use Ecto.Migration

  def change do
    alter table(:organizations) do
      add :max_sub_key_ttl_seconds, :integer
    end

    alter table(:teams) do
      add :max_sub_key_ttl_seconds, :integer
    end

    alter table(:api_keys) do
      add :is_sub_key, :boolean, null: false, default: false
    end

    create constraint(:organizations, :organizations_max_sub_key_ttl_seconds_positive,
             check: "max_sub_key_ttl_seconds > 0"
           )

    create constraint(:teams, :teams_max_sub_key_ttl_seconds_positive,
             check: "max_sub_key_ttl_seconds > 0"
           )

    create constraint(:api_keys, :api_keys_sub_key_requirements,
             check:
               "NOT is_sub_key OR (max_budget_usd IS NOT NULL AND max_budget_usd >= 0 AND max_budget_usd < 'Infinity'::numeric AND expires_at IS NOT NULL AND inserted_at IS NOT NULL AND expires_at > inserted_at)"
           )
  end
end
