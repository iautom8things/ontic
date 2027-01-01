defmodule Ontic.Repo.Migrations.LetUsageComeFromLinkedMachines do
  @moduledoc """
  The use of linked machines beside the own (ontic.usage.linked). `machine` is the id of the other
  install and empty on an own row. Its sessions are not here, so `linked_session_id` has no
  reference. Records for sums, so no trigger of the ledger is on them.
  """
  use Ecto.Migration

  def change do
    create table(:usage_machines, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :name, :text, null: false
      add :domains, {:array, :text}, null: false
      add :entries_at, :utc_datetime_usec
      add :links_id, :uuid
      timestamps()
    end

    create table(:usage_sessions, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :machine, :uuid, null: false
      add :domain, :text
      add :kind, :text
      add :project_slug, :text
      add :project_name, :text
      add :repo_key, :text
      add :ticket_ref, :text
      add :parent_session_id, :uuid
      timestamps()
    end

    create index(:usage_sessions, [:machine])

    create table(:usage_linked_work, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :machine, :uuid, null: false
      add :session_id, :uuid, null: false
      add :repo_slug, :text, null: false
      add :pr_number, :integer, null: false
      add :event, :text, null: false
      add :title, :text
      add :at, :utc_datetime_usec, null: false
    end

    create index(:usage_linked_work, [:session_id, :at])

    alter table(:usage_entries) do
      add :machine, :uuid
      add :linked_session_id, :uuid
    end

    create index(:usage_entries, [:linked_session_id], where: "linked_session_id IS NOT NULL")
    create index(:usage_entries, [:updated_at])
  end
end
