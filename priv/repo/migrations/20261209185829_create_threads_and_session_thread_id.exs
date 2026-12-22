defmodule Ontic.Repo.Migrations.CreateThreadsAndSessionThreadId do
  # MT1a (ontic.runtime.session.req.project_threads). A project thread is
  # one more chat with a project's PM, beside its canonical chat: its own
  # runtime key, cwd and resume chain, with its own harness, profile, model,
  # effort and permission picks. Threads are unaudited, like sessions: the
  # table holds picks and a title, no history. The canonical chat keeps
  # thread_id nil, so nothing is backfilled.
  # Reversible: rolling back drops the column, its indexes and the table.
  use Ecto.Migration

  def change do
    create table(:threads) do
      add :project_id, references(:projects), null: false
      add :agent_id, references(:agents), null: false
      add :title, :text
      add :harness, :text, null: false
      add :profile, :text, null: false
      add :model, :text
      add :effort, :text
      add :permission, :text, null: false
      add :archived_at, :utc_datetime_usec
      timestamps()
    end

    create constraint(:threads, :threads_harness,
             check: "harness IN ('claude', 'codex', 'antigravity', 'grok')"
           )

    create constraint(:threads, :threads_effort,
             check: "effort IN ('low', 'medium', 'high', 'xhigh', 'max')"
           )

    create constraint(:threads, :threads_permission, check: "permission IN ('run_free', 'ask')")
    create constraint(:threads, :threads_title_length, check: "char_length(title) <= 120")

    create index(:threads, ["project_id", "archived_at", "inserted_at DESC"])
    create index(:threads, [:agent_id, :archived_at])

    alter table(:sessions) do
      add :thread_id, references(:threads, on_delete: :restrict)
    end

    create index(:sessions, ["thread_id", "inserted_at DESC"],
             name: :sessions_thread_id_inserted_at_index,
             where: "thread_id IS NOT NULL"
           )

    create index(:sessions, [:thread_id],
             name: :sessions_live_thread_id_index,
             where: "thread_id IS NOT NULL AND status != 'ended'"
           )
  end
end
