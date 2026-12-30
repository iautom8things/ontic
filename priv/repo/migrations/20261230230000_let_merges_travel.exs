defmodule Ontic.Repo.Migrations.LetMergesTravel do
  @moduledoc """
  What the owner merged into one, for the other machines (ontic.ontology.req.merges_travel).
  The merges that exist come in with the counter 1. One whose name stands again as a thing of
  its own stays out, and of two with one name the newest counts.
  """
  use Ecto.Migration

  def up do
    create table(:fact_sync_merges, primary_key: false) do
      add :project_id, references(:projects), primary_key: true
      add :kind_key, :text, primary_key: true
      add :goes_key, :text, primary_key: true
      add :domain, :text, null: false
      add :goes_name, :text, null: false
      add :stays_key, :text
      add :stays_name, :text
      add :elsewhere, :boolean, null: false, default: false
      add :rev, :bigint, null: false
      add :acted, :bigint, null: false, default: 0
      add :goes_id, references(:nodes)
      add :stays_id, references(:nodes)
      add :added, :text
      add :secret, :boolean
    end

    create index(:fact_sync_merges, [:kind_key, :goes_key])

    create table(:fact_sync_landed, primary_key: false) do
      add :fact_id, references(:facts), primary_key: true
      add :side, :text, primary_key: true
      add :kind_key, :text, null: false
      add :name_key, :text, null: false
      add :name, :text, null: false
    end

    create index(:fact_sync_landed, [:kind_key, :name_key])
    flush()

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

  def down do
    drop table(:fact_sync_landed)
    drop table(:fact_sync_merges)
  end
end
