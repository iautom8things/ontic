defmodule Ontic.Repo.Migrations.AddPlanToTurns do
  # The last step list of a turn, its words screened for secrets and cut. An older release
  # ignores it, and a turn from before it has none.
  use Ecto.Migration

  def change do
    alter table(:turns) do
      add :plan, {:array, :map}
    end
  end
end
