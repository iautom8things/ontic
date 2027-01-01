defmodule Ontic.Repo.Migrations.CreateJobModels do
  # One model per job and domain (ontic.house.req.pick). The one pick for both domains becomes
  # that of its login's domain, and of both for a login without a mark. house_model stays for an
  # Ontic that goes back.
  use Ecto.Migration

  alias Ontic.Ledger.Migration, as: LedgerMigration

  def up do
    create table(:job_models, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :job, :text, null: false
      add :domain, :text, null: false
      add :harness, :text
      add :model, :text
      add :profile, :text
      add :from_before, :boolean, null: false, default: false
      timestamps()
    end

    create unique_index(:job_models, [:job, :domain])
    create constraint(:job_models, :job_models_domain, check: "domain IN ('work', 'personal')")

    create constraint(:job_models, :job_models_whole,
             check:
               "(harness IS NULL) = (model IS NULL) AND (harness IS NULL) = (profile IS NULL)"
           )

    execute("""
    INSERT INTO job_models
      (id, job, domain, harness, model, profile, from_before, inserted_at, updated_at)
    SELECT gen_random_uuid(), 'small', d.domain, h.harness, h.model, h.profile, true,
      h.updated_at, h.updated_at
    FROM house_model h
    CROSS JOIN (VALUES ('work'), ('personal')) AS d(domain)
    LEFT JOIN profile_domains p ON p.harness = h.harness AND p.profile = h.profile
    WHERE p.domain IS NULL OR p.domain = d.domain
    """)

    LedgerMigration.audit_table(:job_models)
  end

  def down, do: drop(table(:job_models))
end
