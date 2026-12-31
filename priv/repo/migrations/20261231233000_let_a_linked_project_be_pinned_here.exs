defmodule Ontic.Repo.Migrations.LetALinkedProjectBePinnedHere do
  use Ecto.Migration

  # A row says what the owner chose here. Those from before are all unpinned.
  def change do
    alter table(:unpinned_linked_projects) do
      add :pinned, :boolean, null: false, default: false
    end
  end
end
