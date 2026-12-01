defmodule Waarn.Repo.Migrations.CreateCoreTables do
  use Ecto.Migration

  def change do
    create table(:organizations, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :name, :text, null: false
      add :max_budget_usd, :numeric
      add :budget_reset_at, :utc_datetime_usec
      timestamps(type: :utc_datetime_usec)
    end

    create table(:teams, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :organization_id, references(:organizations, type: :uuid, on_delete: :delete_all)
      add :name, :text, null: false
      add :max_budget_usd, :numeric
      add :rpm_limit, :integer
      add :tpm_limit, :integer
      timestamps(type: :utc_datetime_usec)
    end

    create table(:users, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :team_id, references(:teams, type: :uuid, on_delete: :nilify_all)
      add :email, :text, null: false
      add :role, :text, null: false, default: "member"
      add :max_budget_usd, :numeric
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:users, [:email])

    create table(:api_keys, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :key_prefix, :text, null: false
      add :key_hash, :text, null: false
      add :organization_id, references(:organizations, type: :uuid, on_delete: :nilify_all)
      add :team_id, references(:teams, type: :uuid, on_delete: :nilify_all)
      add :user_id, references(:users, type: :uuid, on_delete: :nilify_all)
      add :allowed_models, {:array, :text}, null: false, default: []
      add :max_budget_usd, :numeric
      add :rpm_limit, :integer
      add :tpm_limit, :integer
      add :expires_at, :utc_datetime_usec
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:api_keys, [:key_hash])
    create index(:api_keys, [:key_prefix])

    create table(:model_deployments, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :model_name, :text, null: false
      add :provider, :text, null: false
      add :provider_model, :text, null: false
      add :config, :map, null: false, default: %{}
      add :weight, :integer, null: false, default: 1
      add :priority, :integer, null: false, default: 0
      add :rpm_limit, :integer
      add :tpm_limit, :integer
      add :enabled, :boolean, null: false, default: true
      timestamps(type: :utc_datetime_usec)
    end

    create index(:model_deployments, [:model_name, :enabled])

    create table(:spend_logs, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :request_id, :text, null: false
      add :api_key_id, references(:api_keys, type: :uuid, on_delete: :nilify_all)
      add :team_id, references(:teams, type: :uuid, on_delete: :nilify_all)
      add :user_id, references(:users, type: :uuid, on_delete: :nilify_all)
      add :model_name, :text, null: false
      add :provider, :text, null: false
      add :prompt_tokens, :integer, null: false, default: 0
      add :completion_tokens, :integer, null: false, default: 0
      add :total_tokens, :integer, null: false, default: 0
      add :spend_usd, :numeric, null: false, default: 0
      add :latency_ms, :integer, null: false, default: 0
      add :status, :text, null: false
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create index(:spend_logs, [:api_key_id, :inserted_at])
    create index(:spend_logs, [:model_name, :inserted_at])
  end
end
