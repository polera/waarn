defmodule Waarn.Repo.Migrations.BoundKeyChangeLog do
  use Ecto.Migration

  def up do
    execute("""
    CREATE FUNCTION prune_key_changes() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      DELETE FROM key_changes WHERE revision <= NEW.revision - 10000;
      RETURN NULL;
    END;
    $$;
    """)

    execute("""
    CREATE TRIGGER prune_key_changes
    AFTER INSERT ON key_changes
    FOR EACH ROW WHEN (NEW.revision > 10000 AND NEW.revision % 1000 = 0)
    EXECUTE FUNCTION prune_key_changes();
    """)

    execute("""
    DELETE FROM key_changes
    WHERE revision <= (SELECT revision - 10000 FROM key_sync_head WHERE id = 1);
    """)
  end

  def down do
    execute("DROP TRIGGER prune_key_changes ON key_changes")
    execute("DROP FUNCTION prune_key_changes()")
  end
end
