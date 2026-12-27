defmodule Ontic.Repo.Migrations.AddPlaceToThreads do
  use Ecto.Migration

  # The plain folder a thread was moved to, and the session whose
  # conversation the move takes along.
  def change do
    alter table(:threads) do
      add :folder, :text
      add :carry_from_id, :uuid
    end
  end
end
