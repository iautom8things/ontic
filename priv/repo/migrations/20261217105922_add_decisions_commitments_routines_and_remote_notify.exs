defmodule Ontic.Repo.Migrations.AddDecisionsCommitmentsRoutinesAndRemoteNotify do
  use Ecto.Migration

  @old_holds_kind "kind IN ('draft', 'tool', 'ask', 'field_change', 'cross_domain', 'question')"
  @new_holds_kind "kind IN ('draft', 'tool', 'ask', 'field_change', 'cross_domain', 'question', 'decision_ask', 'routine_proposal')"

  def up do
    execute "SET LOCAL lock_timeout = '2s'"

    drop constraint(:holds, :holds_kind)
    create constraint(:holds, :holds_kind, check: @new_holds_kind)

    alter table(:watches) do
      add :prompt, :text
    end

    create table(:agent_promises, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :project_id, references(:projects, type: :uuid, on_delete: :nilify_all)
      add :thread_id, references(:threads, type: :uuid, on_delete: :nilify_all)
      add :session_id, references(:sessions, type: :uuid, on_delete: :nilify_all)
      add :agent_id, references(:agents, type: :uuid, on_delete: :nilify_all)
      add :domain, :text, null: false, default: "work"
      add :summary, :text, null: false
      add :next_action, :text
      add :wake_trigger, :text, null: false, default: "manual"
      add :status, :text, null: false, default: "open"
      add :resolution, :text
      add :due_at, :utc_datetime_usec
      add :resolved_at, :utc_datetime_usec
      timestamps(type: :utc_datetime_usec)
    end

    create constraint(:agent_promises, :agent_promises_wake_trigger,
             check:
               "wake_trigger IN ('worker_done', 'pr_event', 'decision_answered', 'watch', 'manual')"
           )

    create constraint(:agent_promises, :agent_promises_status,
             check: "status IN ('open', 'blocked', 'done', 'cancelled')"
           )

    create index(:agent_promises, [:project_id, :status])
    create index(:agent_promises, [:thread_id, :status])
    create index(:agent_promises, [:session_id, :status])
    create index(:agent_promises, [:agent_id, :status])

    create table(:remote_worker_watches, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :peer, :text, null: false
      add :ticket_ref, :text, null: false

      add :starter_session_id, references(:sessions, type: :uuid, on_delete: :delete_all),
        null: false

      add :starter_agent_id, references(:agents, type: :uuid, on_delete: :delete_all), null: false
      add :starter_thread_id, references(:threads, type: :uuid, on_delete: :nilify_all)
      add :project_id, references(:projects, type: :uuid, on_delete: :nilify_all)
      add :domain, :text, null: false, default: "work"
      add :last_state, :text
      add :status, :text, null: false, default: "active"
      add :notified_at, :utc_datetime_usec
      timestamps(type: :utc_datetime_usec)
    end

    create constraint(:remote_worker_watches, :remote_worker_watches_status,
             check: "status IN ('active', 'notified', 'cancelled')"
           )

    create index(:remote_worker_watches, [:peer, :status])
    create index(:remote_worker_watches, [:starter_session_id, :status])
  end

  def down do
    execute "SET LOCAL lock_timeout = '2s'"

    drop table(:remote_worker_watches)
    drop table(:agent_promises)

    alter table(:watches) do
      remove :prompt
    end

    drop constraint(:holds, :holds_kind)
    create constraint(:holds, :holds_kind, check: @old_holds_kind)
  end
end
