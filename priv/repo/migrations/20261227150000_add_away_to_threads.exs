defmodule Ontic.Repo.Migrations.AddAwayToThreads do
  use Ecto.Migration

  # Where a thread that was moved to another machine goes on, and how far that is.
  def change do
    alter table(:threads) do
      add :away, :map
    end
  end
end
