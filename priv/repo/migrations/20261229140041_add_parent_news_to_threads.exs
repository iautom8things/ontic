defmodule Ontic.Repo.Migrations.AddParentNewsToThreads do
  use Ecto.Migration

  # What a thread the owner opened from another one was asked, until that one has read it.
  def change do
    alter table(:threads) do
      add :parent_news, :text
    end
  end
end
