defmodule Ontic.Repo.Migrations.AddPickedAtToThreads do
  use Ecto.Migration

  # When the owner last changed what the thread runs on. Nobody kept it before, so an older
  # thread has none until its next pick.
  def change do
    alter table(:threads) do
      add :picked_at, :utc_datetime_usec
    end
  end
end
