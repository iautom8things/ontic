defmodule Ontic.Repo.Migrations.CreateLedger do
  # The ledger (ontic.ledger, ontic.decision.ledger_transact): changes,
  # change_rows, the trigger functions that audited tables attach through
  # Ontic.Ledger.Migration, and the commit notification.
  use Ecto.Migration

  import Ontic.Compat.LegacyOwner, only: [old: 1]

  import Ontic.Ledger.Migration, only: [append_only: 1]

  def change do
    create table(:changes, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :actor_kind, :text, null: false
      add :actor_id, :text, null: false
      add :session_id, :binary_id
      add :turn_seq, :integer
      add :reason, :text
      add :evidence_source_id, :binary_id
      add :undoes_change_id, references(:changes, type: :binary_id)
      add :restores_ref, :text
      add :redacted_fields, {:array, :text}, null: false, default: []
      add :unscreened_fields, {:array, :text}, null: false, default: []
      add :at, :utc_datetime_usec, null: false
    end

    create constraint(:changes, :changes_actor_kind,
             check: "actor_kind IN ('#{old("owner")}', 'agent', 'system', 'backfill')"
           )

    create constraint(:changes, :changes_agent_session,
             check: "actor_kind <> 'agent' OR (session_id IS NOT NULL AND turn_seq IS NOT NULL)"
           )

    create index(:changes, [:at])

    # Written only by the ontic_change_rows trigger, so the key and the time
    # come from Postgres.
    create table(:change_rows, primary_key: false) do
      add :id, :binary_id, primary_key: true, default: fragment("gen_random_uuid()")
      add :change_id, references(:changes, type: :binary_id), null: false
      add :table_name, :text, null: false
      add :row_id, :text, null: false
      add :op, :text, null: false
      add :old, :map
      add :project_id, :binary_id
      add :at, :utc_datetime_usec, null: false, default: fragment("clock_timestamp()")
    end

    create constraint(:change_rows, :change_rows_op, check: "op IN ('INSERT', 'UPDATE')")
    create index(:change_rows, [:change_id])
    create index(:change_rows, [:table_name, :row_id])
    create index(:change_rows, [:project_id], where: "project_id IS NOT NULL")

    execute(
      """
      CREATE FUNCTION ontic_require_change() RETURNS trigger LANGUAGE plpgsql AS $$
      BEGIN
        IF TG_OP = 'DELETE' THEN
          RAISE EXCEPTION 'ontic: % is append-only, DELETE refused', TG_TABLE_NAME;
        END IF;
        IF coalesce(current_setting('ontic.change_id', true), '') = '' THEN
          RAISE EXCEPTION 'ontic: write to % without a change record', TG_TABLE_NAME
            USING HINT = 'Write audited tables through Ontic.Ledger.transact/4.';
        END IF;
        RETURN NEW;
      END $$
      """,
      "DROP FUNCTION ontic_require_change()"
    )

    # TG_ARGV[0] names the key column; the rest are left out of the old row.
    execute(
      """
      CREATE FUNCTION ontic_change_rows() RETURNS trigger LANGUAGE plpgsql AS $$
      DECLARE
        new_row jsonb := to_jsonb(NEW);
        old_row jsonb;
      BEGIN
        IF TG_OP = 'UPDATE' THEN
          old_row := to_jsonb(OLD) - TG_ARGV[1:TG_NARGS - 1];
        END IF;
        INSERT INTO change_rows (change_id, table_name, row_id, op, old, project_id)
        VALUES (current_setting('ontic.change_id')::uuid, TG_TABLE_NAME, new_row ->> TG_ARGV[0],
                TG_OP, old_row, (new_row ->> 'project_id')::uuid);
        RETURN NULL;
      END $$
      """,
      "DROP FUNCTION ontic_change_rows()"
    )

    execute(
      """
      CREATE FUNCTION ontic_refuse_write() RETURNS trigger LANGUAGE plpgsql AS $$
      BEGIN
        RAISE EXCEPTION 'ontic: % is append-only, % refused', TG_TABLE_NAME, TG_OP;
      END $$
      """,
      "DROP FUNCTION ontic_refuse_write()"
    )

    # What the commit notification carries. pg_notify takes under 8000 bytes,
    # so a longer notice carries only the change id and the listener reads
    # the rest.
    execute(
      """
      CREATE FUNCTION ontic_change_notice(change_uuid uuid) RETURNS text LANGUAGE sql STABLE AS $$
        SELECT CASE WHEN octet_length(notice) <= 7900 THEN notice
                    ELSE json_build_object('change_id', change_uuid, 'truncated', true)::text END
        FROM (
          SELECT json_build_object(
            'change_id', change_uuid,
            'tables', coalesce((SELECT json_agg(DISTINCT r.table_name ORDER BY r.table_name)
                                FROM change_rows r WHERE r.change_id = change_uuid), '[]'::json),
            'project_ids', coalesce((SELECT json_agg(DISTINCT r.project_id ORDER BY r.project_id)
                                     FROM change_rows r
                                     WHERE r.change_id = change_uuid AND r.project_id IS NOT NULL), '[]'::json)
          )::text AS notice
        ) AS n
      $$
      """,
      "DROP FUNCTION ontic_change_notice(uuid)"
    )

    execute(
      """
      CREATE FUNCTION ontic_notify_change() RETURNS trigger LANGUAGE plpgsql AS $$
      BEGIN
        PERFORM pg_notify('ontic_changes', ontic_change_notice(NEW.id));
        RETURN NULL;
      END $$
      """,
      "DROP FUNCTION ontic_notify_change()"
    )

    # Deferred to commit, when every change_rows row of the change exists.
    # Postgres delivers the notification only if the transaction commits.
    execute(
      """
      CREATE CONSTRAINT TRIGGER ontic_notify_change AFTER INSERT ON changes
      DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION ontic_notify_change()
      """,
      "DROP TRIGGER ontic_notify_change ON changes"
    )

    append_only(:changes)
    append_only(:change_rows)
  end
end
