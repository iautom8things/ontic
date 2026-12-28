defmodule Ontic.Repo.Migrations.IndexMergedLiveWorkers do
  # A worker whose change merged goes on, so the lists of live workers read merged rows too.
  # workers_active_project_idx and workers_active_starter_idx leave those out. They can go
  # one release after this one.
  use Ecto.Migration

  def change do
    create index(:workers, [:project_id, :status],
             where: "stopped_at IS NULL",
             name: :workers_unstopped_project_idx
           )

    create index(:workers, [:started_by_agent_id, :status],
             where: "stopped_at IS NULL",
             name: :workers_unstopped_starter_idx
           )
  end
end
