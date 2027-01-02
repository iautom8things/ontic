defmodule Ontic.Repo.Migrations.KeepHowFullTheContextIs do
  use Ecto.Migration

  # How full a session's context window was at its last reply, and when its program compacted
  # it: numbers and times alone. Null where nobody said. An older release ignores all four.
  def change do
    alter table(:sessions) do
      add :fill, :map
      add :compactions, {:array, :map}
      add :compactions_total, :integer
      add :compactions_backfilled_at, :utc_datetime_usec
    end
  end
end
