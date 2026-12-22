defmodule Ontic.Repo.Migrations.Ont2ConstraintsBackfill do
  # ONT2. Marks the seeded blocked_by and part_of acyclic and irreflexive, in
  # one ledgered change by {:system, :migrations}: the seeds only insert
  # missing keys, so an existing row needs this. A loop the data already
  # holds does not fail the migration. Each predicate that holds one opens a
  # report item naming the facts on it, so the owner can retract one.
  #
  # Plain queries, not the app's schemas, so a later column never breaks it.
  # Down writes nothing: Ont2TypedPredicates' down drops the columns.
  use Ecto.Migration

  @reason "Marked blocked_by and part_of as never looping back"
  @constrained ~w(blocked_by part_of)
  @depth 256

  def up do
    ledgered(@reason, fn ->
      repo().query!(
        "UPDATE link_kinds SET acyclic = true, irreflexive = true WHERE key = ANY($1)",
        [@constrained]
      )

      %{rows: rows} =
        repo().query!("SELECT key, label FROM link_kinds WHERE key = ANY($1) ORDER BY key", [
          @constrained
        ])

      for [key, label] <- rows, refs = loop_refs(key), refs != [], do: report!(label, refs)
    end)
  end

  def down, do: :ok

  # The refs of the standing links of `key` whose object reaches back to
  # their subject: every link on a loop, a link to itself included.
  defp loop_refs(key) do
    %{rows: rows} =
      repo().query!(
        """
        WITH RECURSIVE edges AS (
          SELECT id, ref, subject_id, object_node_id FROM facts
          WHERE predicate = $1 AND retired_at IS NULL AND status <> 'replaced'
            AND object_node_id IS NOT NULL
        ),
        reach(start_id, node_id, depth) AS (
          SELECT id, object_node_id, 0 FROM edges
          UNION
          SELECT r.start_id, e.object_node_id, r.depth + 1
          FROM reach r JOIN edges e ON e.subject_id = r.node_id
          WHERE r.depth < $2
        )
        SELECT DISTINCT e.ref FROM edges e
        JOIN reach r ON r.start_id = e.id AND r.node_id = e.subject_id
        ORDER BY e.ref
        """,
        [key, @depth]
      )

    List.flatten(rows)
  end

  defp report!(label, refs) do
    now = NaiveDateTime.utc_now()

    repo().query!(
      """
      INSERT INTO pending_items (id, kind, status, summary, refs, offers, inserted_at, updated_at)
      VALUES ($1, 'report', 'open', $2, $3, '{}', $4, $4)
      """,
      [
        Ecto.UUID.bingenerate(version: 7),
        "Some #{label} links form a loop: #{Enum.join(refs, ", ")}. Retract one of them to break it.",
        %{"about" => "loop", "fact_refs" => refs},
        now
      ]
    )
  end

  defp ledgered(reason, fun) do
    change_id = Ecto.UUID.bingenerate(version: 7)

    repo().insert_all("changes", [
      %{
        id: change_id,
        actor_kind: "system",
        actor_id: "migrations",
        reason: reason,
        at: NaiveDateTime.utc_now()
      }
    ])

    repo().query!("SELECT set_config('ontic.change_id', $1, true)", [Ecto.UUID.load!(change_id)])
    fun.()
    repo().query!("SELECT set_config('ontic.change_id', '', true)")
  end
end
