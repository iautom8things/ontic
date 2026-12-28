defmodule Ontic.Repo.Migrations.AddSnoozedUntilToHolds do
  # Until when the owner put a question away. An older release ignores it.
  use Ecto.Migration

  def change do
    alter table(:holds) do
      add :snoozed_until, :utc_datetime_usec
    end
  end
end
