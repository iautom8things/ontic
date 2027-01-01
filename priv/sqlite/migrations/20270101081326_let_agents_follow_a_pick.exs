defmodule Ontic.Repo.Sqlite.Migrations.LetAgentsFollowAPick do
  # The twin of the Postgres migration with this version.
  use Ecto.Migration

  def up do
    execute(~s(ALTER TABLE "job_models" ADD COLUMN "effort" TEXT))
    execute(~s(ALTER TABLE "agents" ADD COLUMN "follows_pick" BOOL NOT NULL DEFAULT 0))

    execute("""
    UPDATE agents SET follows_pick = TRUE
    WHERE kind IN ('chat', 'worker_template')
      AND EXISTS (
        SELECT 1 FROM agent_versions v JOIN changes c ON c.id = v.change_id
        WHERE v.agent_id = agents.id AND v.n = 1
          AND (c.actor_kind = 'system' OR c.reason LIKE 'Made a PM for %')
      )
      AND NOT EXISTS (
        SELECT 1 FROM agent_versions v
        JOIN agent_versions p ON p.agent_id = v.agent_id AND p.n = v.n - 1
        LEFT JOIN changes c ON c.id = v.change_id
        WHERE v.agent_id = agents.id AND COALESCE(c.actor_kind, '') <> 'system'
          AND (v.harness <> p.harness OR v.model <> p.model OR v.profile <> p.profile
            OR COALESCE(v.effort, '') <> COALESCE(p.effort, ''))
      )
    """)
  end

  def down do
    execute(~s(ALTER TABLE "agents" DROP COLUMN "follows_pick"))
    execute(~s(ALTER TABLE "job_models" DROP COLUMN "effort"))
  end
end
