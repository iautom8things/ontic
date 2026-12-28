defmodule Ontic.Repo.Sqlite.Migrations.DropOldWorkerIndexes do
  # The twin of the Postgres migration with this version.
  use Ecto.Migration

  # Persisted, so the compiler keeps it without a reader.
  Module.register_attribute(__MODULE__, :delayed_drop, persist: true)
  @delayed_drop "0.2.402"

  def up do
    execute("DROP INDEX workers_active_project_idx")
    execute("DROP INDEX workers_active_starter_idx")
  end

  def down do
    execute(
      "CREATE INDEX workers_active_project_idx ON workers (project_id, status) WHERE ((stopped_at IS NULL) AND (merged_at IS NULL))"
    )

    execute(
      "CREATE INDEX workers_active_starter_idx ON workers (started_by_agent_id, status) WHERE ((stopped_at IS NULL) AND (merged_at IS NULL))"
    )
  end
end
