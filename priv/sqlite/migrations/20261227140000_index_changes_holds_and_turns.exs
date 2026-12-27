defmodule Ontic.Repo.Sqlite.Migrations.IndexChangesHoldsAndTurns do
  # The twin of the Postgres migration with this version.
  use Ecto.Migration

  def change do
    create index(:changes, [:session_id, :turn_seq])
    create index(:holds, [:status])
    create index(:turns, [:project_id])
  end
end
