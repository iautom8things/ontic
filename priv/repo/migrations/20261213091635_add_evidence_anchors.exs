defmodule Ontic.Repo.Migrations.AddEvidenceAnchors do
  use Ecto.Migration

  def up do
    execute "SET LOCAL lock_timeout = '2s'"

    alter table(:fact_sources) do
      add :proposal_id, references(:scribe_proposals, validate: false)
    end
  end

  def down do
    execute "SET LOCAL lock_timeout = '2s'"

    # The preceding rollback installed the narrower check in its own transaction.
    execute "ALTER TABLE sources VALIDATE CONSTRAINT sources_kind"

    alter table(:fact_sources) do
      remove :proposal_id
    end
  end
end
