defmodule Ontic.Repo.Migrations.AddRestToAgents do
  # Which machine's chief of staff the owner uses in place of this one, and what paused with it
  # (ontic.agents.chief_rest). An older release ignores it and shows the agent as archived.
  use Ecto.Migration

  def change do
    alter table(:agents) do
      add :rest, :map
    end
  end
end
