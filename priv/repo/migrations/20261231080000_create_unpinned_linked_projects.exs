defmodule Ontic.Repo.Migrations.CreateUnpinnedLinkedProjects do
  use Ecto.Migration

  # The projects of linked machines that the owner took out of this machine's sidebar.
  def change do
    create table(:unpinned_linked_projects, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :instance, :string, null: false
      add :slug, :string, null: false
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create unique_index(:unpinned_linked_projects, [:instance, :slug])
  end
end
