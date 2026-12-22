defmodule Ontic.Repo.Migrations.IndexWatchBudgetConcurrently do
  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  def up do
    create index(:watches, [:budget_until], concurrently: true)
  end

  def down do
    drop_if_exists index(:watches, [:budget_until], concurrently: true)
  end
end
