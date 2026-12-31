defmodule Ontic.Repo.Migrations.LetOldListsLeaveTheHistory do
  # Before December 27, 2026 the history of backfill_chunks copied the list of items each time.
  # The one change of an entry that is allowed takes that list out of such an old entry
  # (Ontic.Ledger.OldLists). Every other one is refused as before.
  use Ecto.Migration

  def up do
    execute("""
    CREATE OR REPLACE FUNCTION ontic_refuse_write() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      IF TG_TABLE_NAME = 'change_rows' AND TG_OP = 'UPDATE' THEN
        IF OLD.table_name = 'backfill_chunks' AND OLD.at < '2026-12-27' THEN
          OLD.old := OLD.old - 'items';
          IF NEW IS NOT DISTINCT FROM OLD THEN
            RETURN NEW;
          END IF;
        END IF;
      END IF;
      RAISE EXCEPTION 'ontic: % is append-only, % refused', TG_TABLE_NAME, TG_OP;
    END $$
    """)

    app("GRANT UPDATE (old) ON change_rows TO ontic_app")
  end

  def down do
    app("REVOKE UPDATE (old) ON change_rows FROM ontic_app")

    execute("""
    CREATE OR REPLACE FUNCTION ontic_refuse_write() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      RAISE EXCEPTION 'ontic: % is append-only, % refused', TG_TABLE_NAME, TG_OP;
    END $$
    """)
  end

  # A test database has no such role.
  defp app(sql) do
    execute("""
    DO $$ BEGIN
      IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'ontic_app') THEN #{sql}; END IF;
    END $$
    """)
  end
end
