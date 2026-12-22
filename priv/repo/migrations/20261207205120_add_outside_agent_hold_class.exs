defmodule Ontic.Repo.Migrations.AddOutsideAgentHoldClass do
  # Stage OW (ontic.runtime.floor): the gate holds an agent started outside
  # Ontic (agents spawn, agx, hc run of an agent CLI, a headless
  # codex exec or claude -p) as class outside_agent. Additive: a wider check.
  use Ecto.Migration

  def up do
    drop constraint(:holds, :holds_class)

    create constraint(:holds, :holds_class,
             check:
               "class IN ('delete', 'external_message', 'remote_delete', 'sql_delete', 'spending', 'unreadable', 'outside_agent')"
           )
  end

  def down do
    drop constraint(:holds, :holds_class)

    create constraint(:holds, :holds_class,
             check:
               "class IN ('delete', 'external_message', 'remote_delete', 'sql_delete', 'spending', 'unreadable')"
           )
  end
end
