defmodule Ontic.Repo.Sqlite.Migrations.IndexArtifactsByPublishTime do
  # The twin of the Postgres migration with this version.
  use Ecto.Migration

  @reason "Filled in where older artifacts live and when they were made"

  @unfilled """
  kind_key = 'artifact' AND props->'hold' IS NULL AND
    (props->'provider' IS NULL OR props->'content_type' IS NULL
      OR props->'last_published_at' IS NULL)
  """

  def up do
    fill()

    execute("""
    CREATE INDEX nodes_active_artifacts_published_idx
    ON nodes (COALESCE((props ->> 'last_published_at'), '') DESC, name_key, domain)
    WHERE ((kind_key = 'artifact') AND (retired_at IS NULL))
    """)
  end

  def down, do: execute("DROP INDEX nodes_active_artifacts_published_idx")

  defp fill do
    %{rows: [[unfilled]]} = repo().query!("SELECT count(*) FROM nodes WHERE #{@unfilled}")

    if unfilled > 0 do
      # json_insert keeps a key that is there. A time is stored in the form the facts use.
      ledgered("""
      UPDATE nodes SET props = json_insert(props,
        '$.provider',
        CASE
          WHEN url_host = 'claude.ai' THEN 'claude_artifact'
          WHEN url_host LIKE '%exoterm%' THEN 'exoterm'
          WHEN path IS NULL OR (url_host IS NOT NULL AND path NOT LIKE '/%') THEN 'link'
          WHEN path LIKE '%.md' THEN 'field_note'
          ELSE 'file'
        END,
        '$.content_type',
        CASE
          WHEN url_host = 'claude.ai' OR url_host LIKE '%exoterm%' THEN 'html'
          WHEN path IS NULL OR (url_host IS NOT NULL AND path NOT LIKE '/%') THEN 'file'
          WHEN path LIKE '%.md' THEN 'markdown'
          WHEN path LIKE '%.html' OR path LIKE '%.htm' THEN 'html'
          WHEN path LIKE '%.png' OR path LIKE '%.jpg' OR path LIKE '%.jpeg'
            OR path LIKE '%.gif' OR path LIKE '%.webp' THEN 'image'
          ELSE 'file'
        END,
        '$.last_published_at', inserted_at
      )
      FROM (
        SELECT node_id, path,
          substr(place, 1, instr(place || '/', '/') - 1) AS url_host
        FROM (
          SELECT id AS node_id, lower(props->>'path') AS path,
            lower(substr(props->>'url', instr(props->>'url', '://') + 3)) AS place
          FROM nodes WHERE #{@unfilled}
        )
      ) f
      WHERE f.node_id = nodes.id
      """)
    end
  end

  defp ledgered(sql) do
    id = Ecto.UUID.generate(version: 7)
    at = DateTime.to_iso8601(DateTime.utc_now())

    repo().query!(
      "INSERT INTO changes (id, actor_kind, actor_id, reason, at) VALUES (?, 'system', 'migrations', ?, ?)",
      [id, @reason, at]
    )

    repo().query!("UPDATE current_change SET change_id = ? WHERE one = 1", [id])
    repo().query!(sql)
    repo().query!("UPDATE current_change SET change_id = NULL WHERE one = 1")
  end
end
