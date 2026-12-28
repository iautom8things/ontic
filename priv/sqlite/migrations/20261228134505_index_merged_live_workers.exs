defmodule Ontic.Repo.Sqlite.Migrations.IndexMergedLiveWorkers do
  # The twin of the Postgres migration with this version.
  use Ecto.Migration

  def up do
    execute(
      "CREATE INDEX workers_unstopped_project_idx ON workers (project_id, status) WHERE (stopped_at IS NULL)"
    )

    execute(
      "CREATE INDEX workers_unstopped_starter_idx ON workers (started_by_agent_id, status) WHERE (stopped_at IS NULL)"
    )
  end

  def down do
    execute("DROP INDEX workers_unstopped_project_idx")
    execute("DROP INDEX workers_unstopped_starter_idx")
  end
end
