defmodule Ontic.Repo.Migrations.AddPlanToolToSessions do
  # Whether Claude listed its plan tool when the session started
  # (ontic.runtime.session.req.plan_nudge). Null where nobody asked for it.
  use Ecto.Migration

  def change do
    alter table(:sessions) do
      add :plan_tool, :boolean
    end
  end
end
