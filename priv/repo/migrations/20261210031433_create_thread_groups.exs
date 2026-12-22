defmodule Ontic.Repo.Migrations.CreateThreadGroups do
  # TG1 (ontic.thread_groups). A thread group gathers related threads under
  # one collapsible heading in the rail and on /threads. A member is exactly
  # one chat agent's canonical chat (agent_id, so a slug rename keeps it), one
  # project thread (thread_id) or one worker (ticket_ref), and belongs to at
  # most one group. Groups are view metadata, unaudited like threads.
  # Additive and reversible: rolling back drops both tables.
  use Ecto.Migration

  def change do
    create table(:thread_groups) do
      add :name, :text, null: false
      add :collapsed, :boolean, null: false, default: false
      timestamps()
    end

    create constraint(:thread_groups, :thread_groups_name_length,
             check: "char_length(name) BETWEEN 1 AND 80"
           )

    create table(:thread_group_members) do
      add :group_id, references(:thread_groups, on_delete: :delete_all), null: false
      add :agent_id, references(:agents, on_delete: :delete_all)
      add :thread_id, references(:threads, on_delete: :delete_all)
      add :ticket_ref, :text
      timestamps()
    end

    create constraint(:thread_group_members, :thread_group_members_one_target,
             check: "num_nonnulls(agent_id, thread_id, ticket_ref) = 1"
           )

    create unique_index(:thread_group_members, [:agent_id], where: "agent_id IS NOT NULL")
    create unique_index(:thread_group_members, [:thread_id], where: "thread_id IS NOT NULL")
    create unique_index(:thread_group_members, [:ticket_ref], where: "ticket_ref IS NOT NULL")
    create index(:thread_group_members, [:group_id, :inserted_at])
  end
end
