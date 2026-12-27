defmodule Ontic.Repo.Migrations.IndexChangesHoldsAndTurns do
  use Ecto.Migration

  # Built beside running writes, so Ontic waits for none of them. A build that
  # stopped half way goes on with the ones still missing.
  @disable_ddl_transaction true
  @disable_migration_lock true

  @indexes [changes: [:session_id, :turn_seq], holds: [:status], turns: [:project_id]]

  def up do
    for {table, columns} <- @indexes,
        do: create_if_not_exists(index(table, columns, concurrently: true))
  end

  def down do
    for {table, columns} <- @indexes,
        do: drop_if_exists(index(table, columns, concurrently: true))
  end
end
