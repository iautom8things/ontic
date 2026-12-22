defmodule Ontic.Repo.Migrations.ChangeNoticeCustomPlan do
  # The commit notice reads its change's rows with a plan made for that
  # change id. As a SQL function, ontic_change_notice planned
  # its body once with the id as an unknown parameter, so the row estimate
  # came from n_distinct(change_rows.change_id). After one large change on a
  # young database, ANALYZE put that at 2, the plan seq-scanned change_rows
  # twice per commit, and a one-row commit went from 1.2 ms to 141 ms.
  #
  # PL/pgSQL with plan_cache_mode = force_custom_plan plans each call with
  # the actual id, which the statistics place as a new change of a few rows,
  # so the index on change_id answers it. One pass over the rows builds both
  # lists. Same signature and same notice text; down restores the SQL body.
  use Ecto.Migration

  def change do
    execute(
      """
      CREATE OR REPLACE FUNCTION ontic_change_notice(change_uuid uuid) RETURNS text
      LANGUAGE plpgsql STABLE
      SET plan_cache_mode = force_custom_plan
      AS $$
      DECLARE
        notice text;
      BEGIN
        SELECT json_build_object(
                 'change_id', change_uuid,
                 'tables', coalesce(json_agg(DISTINCT r.table_name ORDER BY r.table_name), '[]'::json),
                 'project_ids', coalesce(json_agg(DISTINCT r.project_id ORDER BY r.project_id)
                                           FILTER (WHERE r.project_id IS NOT NULL), '[]'::json)
               )::text
          INTO notice
          FROM change_rows r
         WHERE r.change_id = change_uuid;

        IF octet_length(notice) <= 7900 THEN
          RETURN notice;
        END IF;

        RETURN json_build_object('change_id', change_uuid, 'truncated', true)::text;
      END $$
      """,
      """
      CREATE OR REPLACE FUNCTION ontic_change_notice(change_uuid uuid) RETURNS text LANGUAGE sql STABLE AS $$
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
      """
    )
  end
end
