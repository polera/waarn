defmodule Waarn.Repo.Migrations.CreateClusterStateHeads do
  use Ecto.Migration

  @tables [
    organizations: :identities,
    teams: :identities,
    users: :identities,
    provider_credentials: :credentials,
    model_deployments: :deployments,
    routing_settings: :settings
  ]

  def up do
    create table(:cluster_state_heads, primary_key: false) do
      add :domain, :text, primary_key: true
      add :revision, :bigint, null: false
    end

    execute("""
    INSERT INTO cluster_state_heads (domain, revision)
    VALUES ('identities', 0), ('credentials', 0), ('deployments', 0), ('settings', 0);
    """)

    execute("""
    CREATE FUNCTION advance_cluster_state_head() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      UPDATE cluster_state_heads SET revision = revision + 1 WHERE domain = TG_ARGV[0];
      RETURN NULL;
    END;
    $$;
    """)

    for {table, domain} <- @tables do
      execute("""
      CREATE TRIGGER advance_cluster_state_head
      AFTER INSERT OR UPDATE OR DELETE OR TRUNCATE ON #{table}
      FOR EACH STATEMENT EXECUTE FUNCTION advance_cluster_state_head('#{domain}');
      """)
    end
  end

  def down do
    for {table, _} <- @tables do
      execute("DROP TRIGGER advance_cluster_state_head ON #{table}")
    end

    execute("DROP FUNCTION advance_cluster_state_head()")
    drop table(:cluster_state_heads)
  end
end
