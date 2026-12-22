defmodule Ontic.Repo.Migrations.CreateRuntimeBindings do
  use Ecto.Migration

  def change do
    create table(:runtime_bindings) do
      add :operation, :text, null: false
      add :operation_id, :text, null: false
      add :project_id, :binary_id
      add :harness, :text
      add :profile, :text
      add :model, :text
      add :revisions, :map, null: false
      add :blocked, :boolean, null: false
      timestamps()
    end

    create unique_index(:runtime_bindings, [:operation, :operation_id])
    create index(:runtime_bindings, [:project_id])
    create index(:runtime_bindings, [:harness, :profile])
  end
end
