defmodule Ontic.Repo.Sqlite.Migrations.CountWhoLeadsAProject do
  # The twin of the Postgres migration with this version. Its triggers are in
  # Ontic.Ledger.Triggers.
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE "project_leads" (
      "project_id" TEXT NOT NULL,
      "assign_gen" INTEGER NOT NULL,
      CONSTRAINT "project_leads_pkey" PRIMARY KEY (project_id)
    )
    """)

    execute(~s(ALTER TABLE "sentry_asks" ADD COLUMN "reminded_at" TEXT))
  end

  def down do
    execute(~s(ALTER TABLE "sentry_asks" DROP COLUMN "reminded_at"))
    execute("DROP TRIGGER IF EXISTS ontic_project_lead_projects_update")
    execute("DROP TRIGGER IF EXISTS ontic_project_lead_threads_update")
    execute("DROP TABLE project_leads")
  end
end
