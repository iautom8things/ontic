defmodule Ontic.Repo.Migrations.LedgerFollowUps do
  # Follow-ups from the A2 review (ontic.ledger):
  #
  #   * change_rows.at is stored in UTC whatever the session's TimeZone
  #     is;
  #   * ontic_change_rows() takes the project key column as its second
  #     argument, so the projects table records its own id as
  #     project_id. Arguments are now (key, project key, excluded...). A
  #     trigger attached with the key alone, as look_tokens and look_versions
  #     were, reads project_id as before.
  use Ecto.Migration

  def change do
    execute(
      "ALTER TABLE change_rows ALTER COLUMN at SET DEFAULT (clock_timestamp() AT TIME ZONE 'UTC')",
      "ALTER TABLE change_rows ALTER COLUMN at SET DEFAULT clock_timestamp()"
    )

    execute(
      """
      CREATE OR REPLACE FUNCTION ontic_change_rows() RETURNS trigger LANGUAGE plpgsql AS $$
      DECLARE
        new_row jsonb := to_jsonb(NEW);
        project_key text := coalesce(TG_ARGV[1], 'project_id');
        old_row jsonb;
      BEGIN
        IF TG_OP = 'UPDATE' THEN
          old_row := to_jsonb(OLD) - coalesce(TG_ARGV[2:TG_NARGS - 1], '{}'::text[]);
        END IF;
        INSERT INTO change_rows (change_id, table_name, row_id, op, old, project_id)
        VALUES (current_setting('ontic.change_id')::uuid, TG_TABLE_NAME, new_row ->> TG_ARGV[0],
                TG_OP, old_row, (new_row ->> project_key)::uuid);
        RETURN NULL;
      END $$
      """,
      """
      CREATE OR REPLACE FUNCTION ontic_change_rows() RETURNS trigger LANGUAGE plpgsql AS $$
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
      """
    )
  end
end
