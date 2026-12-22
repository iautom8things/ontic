defmodule Ontic.Repo.Migrations.AddShellAndHomePerfIndexes do
  use Ecto.Migration

  def change do
    create index(:sessions, [:agent_id, :thread_id, "inserted_at DESC"],
             name: :sessions_chat_agent_thread_inserted_idx,
             where: "kind = 'chat'"
           )

    create index(:sessions, [:ticket_ref, "inserted_at DESC"],
             name: :sessions_worker_ticket_inserted_idx,
             where: "kind = 'worker' AND ticket_ref IS NOT NULL"
           )

    create index(:sessions, [:ticket_ref],
             name: :sessions_worker_active_or_stuck_idx,
             where:
               "kind = 'worker' AND ticket_ref IS NOT NULL AND (status <> 'ended' OR end_reason IN ('crashed','hung','host_restarted','quota','login_expired'))"
           )

    create index(:sessions, [:ended_at],
             name: :sessions_worker_ended_at_idx,
             where: "kind = 'worker' AND status = 'ended'"
           )

    create index(:sessions, [:kind, :status],
             name: :sessions_live_kind_status_idx,
             where: "status <> 'ended'"
           )

    create index(:sessions, [:ended_at],
             name: :sessions_chat_quota_ended_idx,
             where:
               "kind = 'chat' AND status = 'ended' AND end_reason IN ('quota','login_expired')"
           )

    create index(:holds, [:session_id, :kind],
             name: :holds_waiting_session_idx,
             where:
               "status = 'pending' OR (kind = 'draft' AND backend <> 'mcpd' AND status = 'withdrawn' AND result IS NULL)"
           )

    create index(:turns, [:session_id, "ended_at DESC NULLS LAST", "started_at DESC"],
             name: :turns_session_activity_idx
           )

    create index(:turns, [:session_id, :inserted_at],
             name: :turns_uncited_idx,
             where: "uncited = true"
           )

    create index(:turns, [:ended_at],
             name: :turns_quota_ended_idx,
             where: "stop_reason = 'quota'"
           )

    create index(:pending_items, ["(refs->>'thread_id')"],
             name: :pending_items_open_thread_move_idx,
             where: "kind = 'thread_move' AND status = 'open'"
           )
  end
end
