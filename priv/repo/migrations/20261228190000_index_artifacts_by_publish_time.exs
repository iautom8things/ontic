defmodule Ontic.Repo.Migrations.IndexArtifactsByPublishTime do
  # The artifact library filters by provider and content type and sorts by publish
  # time in the database. Nodes from before those facts were kept get them here, as
  # Ontic.Artifacts.facts/1 read them at the time, in one ledgered change. A fact a
  # node already holds stays.
  use Ecto.Migration

  @reason "Filled in where older artifacts live and when they were made"

  @unfilled """
  kind_key = 'artifact' AND props->'hold' IS NULL AND
    (props->'provider' IS NULL OR props->'content_type' IS NULL
      OR props->'last_published_at' IS NULL)
  """

  def up do
    fill()

    create index(
             :nodes,
             ["(coalesce(props->>'last_published_at', '')) DESC", "name_key", "domain"],
             name: :nodes_active_artifacts_published_idx,
             where: "kind_key = 'artifact' AND retired_at IS NULL"
           )
  end

  def down, do: drop(index(:nodes, [:id], name: :nodes_active_artifacts_published_idx))

  defp fill do
    %{rows: [[unfilled]]} = repo().query!("SELECT count(*) FROM nodes WHERE #{@unfilled}")

    if unfilled > 0 do
      ledgered("""
      UPDATE nodes SET props = jsonb_build_object(
        'provider',
        CASE
          WHEN url_host = 'claude.ai' THEN 'claude_artifact'
          WHEN url_host LIKE '%exoterm%' THEN 'exoterm'
          WHEN path IS NULL OR (url_host IS NOT NULL AND path NOT LIKE '/%') THEN 'link'
          WHEN path LIKE '%.md' THEN 'field_note'
          ELSE 'file'
        END,
        'content_type',
        CASE
          WHEN url_host = 'claude.ai' OR url_host LIKE '%exoterm%' THEN 'html'
          WHEN path IS NULL OR (url_host IS NOT NULL AND path NOT LIKE '/%') THEN 'file'
          WHEN path LIKE '%.md' THEN 'markdown'
          WHEN path LIKE '%.html' OR path LIKE '%.htm' THEN 'html'
          WHEN path LIKE '%.png' OR path LIKE '%.jpg' OR path LIKE '%.jpeg'
            OR path LIKE '%.gif' OR path LIKE '%.webp' THEN 'image'
          ELSE 'file'
        END,
        'last_published_at', to_char(nodes.inserted_at, 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"')
      ) || nodes.props
      FROM (
        SELECT id AS node_id, lower(props->>'path') AS path,
          lower(split_part(split_part(props->>'url', '://', 2), '/', 1)) AS url_host
        FROM nodes WHERE #{@unfilled}
      ) f
      WHERE f.node_id = nodes.id
      """)
    end
  end

  defp ledgered(sql) do
    change_id = Ecto.UUID.bingenerate(version: 7)

    repo().insert_all("changes", [
      %{
        id: change_id,
        actor_kind: "system",
        actor_id: "migrations",
        reason: @reason,
        at: NaiveDateTime.utc_now()
      }
    ])

    repo().query!("SELECT set_config('ontic.change_id', $1, true)", [Ecto.UUID.load!(change_id)])
    repo().query!(sql)
    repo().query!("SELECT set_config('ontic.change_id', '', true)")
  end
end
