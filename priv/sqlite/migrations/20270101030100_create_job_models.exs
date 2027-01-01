defmodule Ontic.Repo.Sqlite.Migrations.CreateJobModels do
  # The twin of the Postgres migration with this version. Its triggers are in
  # Ontic.Ledger.Triggers.
  use Ecto.Migration

  alias Ontic.Ledger.Triggers

  def up do
    execute("""
    CREATE TABLE "job_models" (
      "id" TEXT NOT NULL,
      "job" TEXT NOT NULL,
      "domain" TEXT NOT NULL,
      "harness" TEXT,
      "model" TEXT,
      "profile" TEXT,
      "from_before" BOOL NOT NULL DEFAULT 0,
      "inserted_at" TEXT NOT NULL,
      "updated_at" TEXT NOT NULL,
      CONSTRAINT "job_models_pkey" PRIMARY KEY (id),
      CONSTRAINT "job_models_domain" CHECK ((domain IN ('work', 'personal'))),
      CONSTRAINT "job_models_whole" CHECK ((((harness IS NULL) = (model IS NULL)) AND ((harness IS NULL) = (profile IS NULL))))
    )
    """)

    execute("CREATE UNIQUE INDEX job_models_job_domain_index ON job_models (job, domain)")

    execute("""
    INSERT INTO job_models
      (id, job, domain, harness, model, profile, from_before, inserted_at, updated_at)
    SELECT #{Triggers.uuid_sql()}, 'small', d.domain, h.harness, h.model, h.profile, 1,
      h.updated_at, h.updated_at
    FROM house_model h
    CROSS JOIN (SELECT 'work' AS domain UNION ALL SELECT 'personal') AS d
    LEFT JOIN profile_domains p ON p.harness = h.harness AND p.profile = h.profile
    WHERE p.domain IS NULL OR p.domain = d.domain
    """)
  end

  def down, do: execute("DROP TABLE job_models")
end
