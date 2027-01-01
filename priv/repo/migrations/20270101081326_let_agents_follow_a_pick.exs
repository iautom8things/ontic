defmodule Ontic.Repo.Migrations.LetAgentsFollowAPick do
  # Whether new threads and workers of an agent follow the owner's pick for them
  # (ontic.agents.follows_pick). Filled once: an agent follows when Ontic made it and nobody
  # changed its login, model or effort since. In doubt it has its own.
  use Ecto.Migration

  def up do
    alter table(:job_models), do: add(:effort, :text)
    alter table(:agents), do: add(:follows_pick, :boolean, null: false, default: false)
    flush()

    id = Ecto.UUID.generate(version: 7)

    repo().insert_all("changes", [
      %{
        id: Ecto.UUID.dump!(id),
        actor_kind: "system",
        actor_id: "start_models",
        reason: "which agents follow the model for new threads and workers",
        at: NaiveDateTime.utc_now()
      }
    ])

    repo().query!("SELECT set_config('ontic.change_id', $1, true)", [id])

    repo().query!("""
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

    repo().query!("SELECT set_config('ontic.change_id', '', true)")
  end

  def down do
    alter table(:agents), do: remove(:follows_pick)
    alter table(:job_models), do: remove(:effort)
  end
end
