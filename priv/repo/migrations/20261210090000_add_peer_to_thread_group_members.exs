defmodule Ontic.Repo.Migrations.AddPeerToThreadGroupMembers do
  # TG2 (ontic.thread_groups.req.remote_members). A group may hold a thread
  # on another of the owner's machines: `peer` names the machine and
  # `peer_key` the thread's stable key in that machine's snapshot
  # (chat:<agent id>, thread:<thread id> or worker:<ticket ref>). A member
  # is either one local target or one remote pair, never both, and a remote
  # thread sits in at most one group. Additive: the old release's rows
  # still pass the wider check, and rolling back drops the two columns
  # after removing remote rows.
  use Ecto.Migration

  def up do
    alter table(:thread_group_members) do
      add :peer, :text
      add :peer_key, :text
    end

    drop constraint(:thread_group_members, :thread_group_members_one_target)

    create constraint(:thread_group_members, :thread_group_members_one_target,
             check: """
             (num_nonnulls(agent_id, thread_id, ticket_ref) = 1 AND peer IS NULL AND peer_key IS NULL)
             OR (num_nonnulls(agent_id, thread_id, ticket_ref) = 0 AND peer IS NOT NULL AND peer_key IS NOT NULL)
             """
           )

    create unique_index(:thread_group_members, [:peer, :peer_key], where: "peer IS NOT NULL")
  end

  def down do
    drop index(:thread_group_members, [:peer, :peer_key])
    execute "DELETE FROM thread_group_members WHERE peer IS NOT NULL"
    drop constraint(:thread_group_members, :thread_group_members_one_target)

    create constraint(:thread_group_members, :thread_group_members_one_target,
             check: "num_nonnulls(agent_id, thread_id, ticket_ref) = 1"
           )

    alter table(:thread_group_members) do
      remove :peer
      remove :peer_key
    end
  end
end
