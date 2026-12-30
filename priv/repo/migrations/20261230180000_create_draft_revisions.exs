defmodule Ontic.Repo.Migrations.CreateDraftRevisions do
  @moduledoc """
  The versions of a draft whose text the owner changed (ontic.outbox.draft_revised). `revision`
  on the hold is the version its payload holds, 0 as the agent wrote it. An older release
  leaves both alone.
  """
  use Ecto.Migration

  def change do
    alter table(:holds) do
      add :revision, :integer, null: false, default: 0
    end

    create table(:draft_revisions) do
      add :hold_id, references(:holds), null: false
      add :n, :integer, null: false
      add :by, :text, null: false
      add :actor, :text
      add :fields, :map, null: false
      add :screen, :map, null: false
      timestamps()
    end

    create unique_index(:draft_revisions, [:hold_id, :n])

    create constraint(:draft_revisions, :draft_revisions_by,
             check: "by IN ('agent', 'owner', 'card')"
           )

    Ontic.Ledger.Migration.audit_table(:draft_revisions, exclude: [:fields, :screen])
    Ontic.Ledger.Migration.refuse_updates(:draft_revisions)
  end
end
