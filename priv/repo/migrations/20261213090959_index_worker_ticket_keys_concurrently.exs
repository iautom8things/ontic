defmodule Ontic.Repo.Migrations.IndexWorkerTicketKeysConcurrently do
  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  def up do
    create unique_index(:workers, [:ticket_key_id], concurrently: true)
  end

  def down do
    drop index(:workers, [:ticket_key_id], concurrently: true)
  end
end
