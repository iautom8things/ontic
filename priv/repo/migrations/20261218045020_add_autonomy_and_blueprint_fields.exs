defmodule Ontic.Repo.Migrations.AddAutonomyAndBlueprintFields do
  # Adds per-project default autonomy (`projects.autonomy`) and per-agent
  # override autonomy + blueprint metadata (`agent_versions.autonomy`,
  # `blueprint_role`, `default_instance`). Additive only.
  use Ecto.Migration

  def change do
    alter table(:projects) do
      add :autonomy, :map, null: false, default: %{}
    end

    alter table(:agent_versions) do
      add :autonomy, :map, null: false, default: %{}
      add :blueprint_role, :string
      add :default_instance, :string
    end
  end
end
