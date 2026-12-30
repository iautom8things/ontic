defmodule Ontic.Repo.Migrations.LetFactsTravel do
  @moduledoc """
  What keeps a project's facts the same on linked machines (ontic.ontology.req.fact_sync).

  Each fact gets two counters. A trigger raises them, so every place that writes a fact is
  covered, and an older release that runs on this schema too. The columns have a constant
  default, so Postgres rewrites no row.

  While `ontic.fact_sync` is `new`, history leaves out the rows an import adds: its receipt
  names them. While it is set at all, the counters stay as the import writes them.
  """
  use Ecto.Migration

  def up do
    alter table(:facts) do
      add :life_rev, :bigint, null: false, default: 1
      add :review_rev, :bigint, null: false, default: 1
      add :written_by, :text
    end

    create table(:fact_sync_receipts) do
      add :project_id, references(:projects), null: false
      add :machine, :text, null: false
      add :change_id, references(:changes), null: false
      add :fact_ids, {:array, :uuid}, null: false
      add :changed, :integer, null: false
      timestamps(updated_at: false)
    end

    create index(:fact_sync_receipts, [:project_id])
    Ontic.Ledger.Migration.audit_table(:fact_sync_receipts)
    Ontic.Ledger.Migration.refuse_updates(:fact_sync_receipts)

    create table(:fact_sync_waiting) do
      add :fact_id, references(:facts), null: false
      add :link, :text, null: false
      add :target_id, :uuid, null: false
      add :life_rev, :bigint
      add :settled_at, :utc_datetime_usec
      add :retired_at, :utc_datetime_usec
    end

    create unique_index(:fact_sync_waiting, [:fact_id, :link, :target_id])
    create index(:fact_sync_waiting, [:target_id])

    create table(:fact_sync_refused, primary_key: false) do
      add :fact_id, :uuid, primary_key: true
      add :machine, :text, primary_key: true
      add :project_id, references(:projects), null: false
      add :mark, :text, null: false
      add :here, :text
      add :reason, :text, null: false
      add :at, :utc_datetime_usec, null: false
    end

    create index(:fact_sync_refused, [:project_id])

    create table(:fact_sync_held, primary_key: false) do
      add :fact_id, references(:facts), primary_key: true
      add :mark, :text, null: false
    end

    execute("""
    CREATE FUNCTION ontic_fact_counters() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      IF coalesce(current_setting('ontic.fact_sync', true), '') <> '' THEN
        RETURN NEW;
      END IF;
      NEW.life_rev := OLD.life_rev;
      NEW.review_rev := OLD.review_rev;
      IF (NEW.status = 'replaced', NEW.retired_at, NEW.end_reason, NEW.valid_from, NEW.valid_to,
          NEW.replaced_by_id, NEW.qualifiers) IS DISTINCT FROM
         (OLD.status = 'replaced', OLD.retired_at, OLD.end_reason, OLD.valid_from, OLD.valid_to,
          OLD.replaced_by_id, OLD.qualifiers) THEN
        NEW.life_rev := OLD.life_rev + 1;
      END IF;
      IF (NEW.review, NEW.agent_changed) IS DISTINCT FROM (OLD.review, OLD.agent_changed) THEN
        NEW.review_rev := OLD.review_rev + 1;
      END IF;
      RETURN NEW;
    END $$
    """)

    execute("""
    CREATE TRIGGER ontic_fact_counters BEFORE UPDATE ON facts
    FOR EACH ROW EXECUTE FUNCTION ontic_fact_counters()
    """)

    execute(
      change_rows("""
        IF current_setting('ontic.fact_sync', true) = 'new' THEN
          RETURN NULL;
        END IF;
      """)
    )
  end

  def down do
    execute(change_rows(""))
    execute("DROP TRIGGER ontic_fact_counters ON facts")
    execute("DROP FUNCTION ontic_fact_counters()")
    drop table(:fact_sync_refused)
    drop table(:fact_sync_held)
    drop table(:fact_sync_waiting)
    drop table(:fact_sync_receipts)

    alter table(:facts) do
      remove :life_rev
      remove :review_rev
      remove :written_by
    end
  end

  # As in 20261205090000, with `first` before it writes.
  defp change_rows(first) do
    """
    CREATE OR REPLACE FUNCTION ontic_change_rows() RETURNS trigger LANGUAGE plpgsql AS $$
    DECLARE
      new_row jsonb := to_jsonb(NEW);
      project_key text := coalesce(TG_ARGV[1], 'project_id');
      old_row jsonb;
    BEGIN
    #{first}  IF TG_OP = 'UPDATE' THEN
        old_row := to_jsonb(OLD) - coalesce(TG_ARGV[2:TG_NARGS - 1], '{}'::text[]);
      END IF;
      INSERT INTO change_rows (change_id, table_name, row_id, op, old, project_id)
      VALUES (current_setting('ontic.change_id')::uuid, TG_TABLE_NAME, new_row ->> TG_ARGV[0],
              TG_OP, old_row, (new_row ->> project_key)::uuid);
      RETURN NULL;
    END $$
    """
  end
end
