defmodule Ontic.Repo.Migrations.AddArtifactMembershipsAndTruthRevisions do
  use Ecto.Migration

  def change do
    create table(:artifact_memberships) do
      add :artifact_id, references(:nodes, on_delete: :delete_all), null: false
      add :session_id, :binary_id
      add :agent_id, :binary_id
      add :project_id, :binary_id
      add :turn, :integer
    end

    create unique_index(:artifact_memberships, [:artifact_id, :session_id])
    create index(:artifact_memberships, [:session_id])
    create index(:artifact_memberships, [:agent_id])
    create index(:artifact_memberships, [:project_id])

    execute(
      """
      INSERT INTO artifact_memberships (id, artifact_id, session_id, agent_id, project_id, turn)
      SELECT gen_random_uuid(), f.subject_id, s.id, a.id, p.id,
             max(CASE WHEN src.locator->>'turn' ~ '^[0-9]{1,9}$' THEN (src.locator->>'turn')::integer END)
      FROM facts f
      JOIN nodes n ON n.id = f.subject_id AND n.kind_key = 'artifact'
      JOIN nodes o ON o.id = f.object_node_id
      LEFT JOIN sessions s ON f.predicate = 'made_in' AND s.id::text = o.props->>'session_id'
      LEFT JOIN agents a ON f.predicate = 'made_by' AND lower(a.name) = o.name_key
      LEFT JOIN projects p ON f.predicate = 'belongs_to' AND p.node_id = o.id
      LEFT JOIN fact_sources fs ON fs.fact_id = f.id
      LEFT JOIN sources src ON src.id = fs.source_id AND src.kind = 'harness_turn'
      WHERE f.retired_at IS NULL AND (s.id IS NOT NULL OR a.id IS NOT NULL OR p.id IS NOT NULL)
      GROUP BY f.subject_id, s.id, a.id, p.id
      """,
      "SELECT 1"
    )

    create table(:truth_revisions) do
      add :project_id, references(:projects, on_delete: :delete_all), null: false
      add :channel, :text, null: false
      add :revision, :bigint, null: false
      add :digest, :text, null: false
      add :acknowledged, :boolean, default: false, null: false
    end

    create unique_index(:truth_revisions, [:project_id, :channel])

    alter table(:workers) do
      add :policy_peer, :text
    end
  end
end
