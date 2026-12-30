defmodule Ontic.Repo.Sqlite.Migrations.LetMergesTravel do
  # The twin of the Postgres migration with this version (ontic.ontology.req.merges_travel).
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE "fact_sync_merges" (
      "project_id" TEXT NOT NULL,
      "kind_key" TEXT NOT NULL,
      "goes_key" TEXT NOT NULL,
      "domain" TEXT NOT NULL,
      "goes_name" TEXT NOT NULL,
      "stays_key" TEXT,
      "stays_name" TEXT,
      "elsewhere" BOOL NOT NULL DEFAULT 0,
      "rev" INTEGER NOT NULL,
      "acted" INTEGER NOT NULL DEFAULT 0,
      "goes_id" TEXT,
      "stays_id" TEXT,
      "added" TEXT,
      "secret" BOOL,
      CONSTRAINT "fact_sync_merges_pkey" PRIMARY KEY (project_id, kind_key, goes_key),
      CONSTRAINT "fact_sync_merges_project_id_fkey" FOREIGN KEY (project_id) REFERENCES projects(id),
      CONSTRAINT "fact_sync_merges_goes_id_fkey" FOREIGN KEY (goes_id) REFERENCES nodes(id),
      CONSTRAINT "fact_sync_merges_stays_id_fkey" FOREIGN KEY (stays_id) REFERENCES nodes(id)
    )
    """)

    execute(
      "CREATE INDEX fact_sync_merges_kind_key_goes_key_index ON fact_sync_merges (kind_key, goes_key)"
    )

    execute("""
    CREATE TABLE "fact_sync_landed" (
      "fact_id" TEXT NOT NULL,
      "side" TEXT NOT NULL,
      "kind_key" TEXT NOT NULL,
      "name_key" TEXT NOT NULL,
      "name" TEXT NOT NULL,
      CONSTRAINT "fact_sync_landed_pkey" PRIMARY KEY (fact_id, side),
      CONSTRAINT "fact_sync_landed_fact_id_fkey" FOREIGN KEY (fact_id) REFERENCES facts(id)
    )
    """)

    execute(
      "CREATE INDEX fact_sync_landed_kind_key_name_key_index ON fact_sync_landed (kind_key, name_key)"
    )

    execute("""
    INSERT INTO fact_sync_merges
      (project_id, kind_key, goes_key, domain, goes_name, stays_key, stays_name, elsewhere,
       rev, acted, goes_id, stays_id)
    SELECT p.id, n.kind_key, n.name_key, n.domain, n.name,
           CASE WHEN p.node_id = s.id THEN NULL ELSE s.name_key END,
           CASE WHEN p.node_id = s.id THEN NULL ELSE s.name END,
           (EXISTS (SELECT 1 FROM projects q WHERE q.node_id = s.id AND q.id <> p.id)), 1, 1, n.id, s.id
    FROM nodes n
    JOIN nodes s ON s.id = n.merged_into_id
    JOIN projects p ON p.domain = n.domain
    WHERE n.kind_key <> 'decision'
      AND (p.node_id = s.id OR EXISTS (
        SELECT 1 FROM facts f
        WHERE f.project_id = p.id AND (f.subject_id = n.id OR f.object_node_id = n.id)))
      AND NOT EXISTS (
        SELECT 1 FROM nodes o
        WHERE o.kind_key = n.kind_key AND o.domain = n.domain AND o.name_key = n.name_key
          AND (o.retired_at IS NULL OR (o.merged_into_id IS NOT NULL
            AND (o.retired_at > n.retired_at OR (o.retired_at = n.retired_at AND o.id > n.id)))))
    """)
  end

  def down, do: :ok
end
