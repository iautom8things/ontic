defmodule Ontic.Repo.Migrations.DropOldWorkerIndexes do
  # These two leave out merged workers. Since 0.2.402 the lists of live workers read those too,
  # through workers_unstopped_project_idx and workers_unstopped_starter_idx.
  use Ecto.Migration

  # Persisted, so the compiler keeps it without a reader.
  Module.register_attribute(__MODULE__, :delayed_drop, persist: true)
  @delayed_drop "0.2.402"

  def change do
    drop index(:workers, [:project_id, :status],
           where: "stopped_at IS NULL AND merged_at IS NULL",
           name: :workers_active_project_idx
         )

    drop index(:workers, [:started_by_agent_id, :status],
           where: "stopped_at IS NULL AND merged_at IS NULL",
           name: :workers_active_starter_idx
         )
  end
end
