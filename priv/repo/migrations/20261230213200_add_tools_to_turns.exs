defmodule Ontic.Repo.Migrations.AddToolsToTurns do
  # What each tool did in a turn, in counts and milliseconds. A turn from before this, or one
  # that a restart cut, has none. An older release ignores it.
  use Ecto.Migration

  def change do
    alter table(:turns) do
      add :tools, :map
    end
  end
end
