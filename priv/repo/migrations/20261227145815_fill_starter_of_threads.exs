defmodule Ontic.Repo.Migrations.FillStarterOfThreads do
  # Apart from the columns, so their table lock is not held while this reads the inbox.
  # updated_at stays, since the lists of settled threads sort by it.
  use Ecto.Migration

  import Ontic.Compat.LegacyOwner, only: [old: 1]

  def up do
    # The first message of a thread says who started it. A helper opens for the
    # conversation that asked it. Another machine's session has no row here.
    execute("""
    UPDATE threads SET
      started_by = 'agent',
      starter_name = f.sender_name,
      parent_thread_id = CASE WHEN f.kind = 'chat' AND f.parent <> threads.id THEN f.parent END,
      opener = CASE
        WHEN f.kind = 'worker' THEN 'worker:' || f.ticket_ref
        WHEN f.kind = 'chat' AND f.parent IS NULL THEN 'chat:' || f.agent_id
      END
    FROM (
      SELECT
        s.thread_id, i.via, i.sender_name, p.kind, p.thread_id AS parent, p.agent_id,
        p.ticket_ref,
        row_number() OVER (PARTITION BY s.thread_id ORDER BY i.inserted_at, i.id) AS place
      FROM sessions s
      JOIN session_inbox i ON i.session_id = s.id
      LEFT JOIN sessions o ON o.id = i.sender_session_id AND i.sender_instance IS NULL
      LEFT JOIN sessions p ON p.id = CASE
        WHEN o.kind = 'helper' THEN coalesce(o.root_session_id, o.parent_session_id)
        ELSE o.id
      END
      WHERE s.thread_id IS NOT NULL AND s.kind = 'chat'
    ) f
    WHERE f.thread_id = threads.id AND f.place = 1 AND f.via = 'thread.open'
    """)

    execute("""
    UPDATE threads SET owner_last_wrote_at = w.at
    FROM (
      SELECT s.thread_id, max(i.inserted_at) AS at
      FROM sessions s
      JOIN session_inbox i ON i.session_id = s.id
      WHERE s.thread_id IS NOT NULL AND s.kind = 'chat'
        AND i."by" IN ('owner', '#{old("owner")}')
      GROUP BY s.thread_id
    ) w
    WHERE w.thread_id = threads.id
    """)

    # A thread they started and no message is stored of. One an agent started, and they
    # never wrote in, has no such time.
    execute("""
    UPDATE threads SET owner_last_wrote_at = inserted_at
    WHERE owner_last_wrote_at IS NULL AND started_by = 'owner'
    """)
  end

  def down, do: :ok
end
