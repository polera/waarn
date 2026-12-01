defmodule Waarn.Repo.Migrations.CreateKeyChangeLog do
  use Ecto.Migration

  def up do
    create table(:key_sync_head, primary_key: false) do
      add :id, :integer, primary_key: true
      add :revision, :bigint, null: false
    end

    create table(:key_changes, primary_key: false) do
      add :revision, :bigint, primary_key: true
      add :key_id, :uuid, null: false
      add :operation, :text, null: false
    end

    execute("INSERT INTO key_sync_head (id, revision) VALUES (1, 0)")

    execute("""
    CREATE FUNCTION record_key_change() RETURNS trigger LANGUAGE plpgsql AS $$
    DECLARE
      next_revision bigint;
    BEGIN
      UPDATE key_sync_head SET revision = revision + 1 WHERE id = 1
      RETURNING revision INTO STRICT next_revision;

      IF TG_OP = 'DELETE' THEN
        INSERT INTO key_changes (revision, key_id, operation)
        VALUES (next_revision, OLD.id, 'delete');
      ELSE
        INSERT INTO key_changes (revision, key_id, operation)
        VALUES (next_revision, NEW.id, 'upsert');
      END IF;

      RETURN NULL;
    END;
    $$;
    """)

    execute("""
    CREATE TRIGGER record_key_change
    AFTER INSERT OR UPDATE OR DELETE ON api_keys
    FOR EACH ROW EXECUTE FUNCTION record_key_change();
    """)
  end

  def down do
    execute("DROP TRIGGER record_key_change ON api_keys")
    execute("DROP FUNCTION record_key_change()")
    drop table(:key_changes)
    drop table(:key_sync_head)
  end
end
