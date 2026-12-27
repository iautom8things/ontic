defmodule Ontic.Repo.Migrations.AddToolsOffToAgentVersions do
  # The tools every agent has that were switched off for this one. Null on the
  # versions before this, which cannot change: their history tells.
  use Ecto.Migration

  def change do
    alter table(:agent_versions) do
      add :tools_off, {:array, :text}
    end
  end
end
