defmodule Ontic.Repo.Migrations.CreateSessionCheckpoints do
  use Ecto.Migration

  def change do
    create table(:session_checkpoints, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :session_id, references(:sessions, type: :uuid, on_delete: :nilify_all)
      add :thread_id, references(:threads, type: :uuid, on_delete: :nilify_all)
      add :agent_id, references(:agents, type: :uuid, on_delete: :nilify_all)
      add :project_id, references(:projects, type: :uuid, on_delete: :nilify_all)
      add :domain, :text, null: false, default: "work"
      add :trigger, :text, null: false
      add :summary, :text
      add :open_loops, {:array, :text}, null: false, default: []
      add :watch_findings, {:array, :text}, null: false, default: []
      add :carried_stats, :map, null: false, default: %{}
      timestamps(type: :utc_datetime_usec)
    end

    create constraint(:session_checkpoints, :session_checkpoints_domain,
             check: "domain IN ('work', 'personal')"
           )

    create constraint(:session_checkpoints, :session_checkpoints_trigger,
             check: "trigger IN ('rotate', 'idle', 'ended', 'pre_compact')"
           )

    create index(:session_checkpoints, [:thread_id])
    create index(:session_checkpoints, [:session_id])
    create index(:session_checkpoints, [:inserted_at])
    create index(:session_checkpoints, [:project_id, :inserted_at])
  end
end
