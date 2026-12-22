defmodule Ontic.Repo.Migrations.AddRemoteAgentAndWorkerProvenance do
  # Stage FC3d (ontic.ledger, ontic.workers). An agent on another of
  # the owner's machines writes here through its peer key as a remote_agent
  # actor, whose session lives on that machine, so changes_agent_session
  # stays scoped to local agents. A worker it starts or stops keeps who
  # did it in started_by_remote and stopped_by_remote (peer, agent,
  # session, domain), with the local foreign keys left nil.
  use Ecto.Migration

  import Ontic.Compat.LegacyOwner, only: [old: 1]

  @old "actor_kind IN ('#{old("owner")}', 'agent', 'system', 'backfill')"
  @new "actor_kind IN ('#{old("owner")}', 'agent', 'system', 'backfill', 'remote_agent')"

  def up do
    drop constraint(:changes, :changes_actor_kind)
    create constraint(:changes, :changes_actor_kind, check: @new)

    alter table(:workers) do
      add :started_by_remote, :map
      add :stopped_by_remote, :map
    end
  end

  def down do
    alter table(:workers) do
      remove :started_by_remote
      remove :stopped_by_remote
    end

    drop constraint(:changes, :changes_actor_kind)
    create constraint(:changes, :changes_actor_kind, check: @old)
  end
end
