defmodule Ontic.Repo.Migrations.AddEffortToAgentVersions do
  # Stage UX2 (ontic.agents): a definition names the effort level its
  # sessions run at, as a thread's picks already do. Additive and nullable,
  # so versions from before read as the harness's own default.
  use Ecto.Migration

  def change do
    alter table(:agent_versions) do
      add :effort, :text
    end

    create constraint(:agent_versions, :agent_versions_effort,
             check: "effort IN ('low', 'medium', 'high', 'xhigh', 'max')"
           )
  end
end
