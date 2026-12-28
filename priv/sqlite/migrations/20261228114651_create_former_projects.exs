defmodule Ontic.Repo.Sqlite.Migrations.CreateFormerProjects do
  # The twin of the Postgres migration with this version. Its triggers are in
  # Ontic.Ledger.Triggers.
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE "former_projects" (
      "thing_id" TEXT NOT NULL,
      "project_id" TEXT NOT NULL,
      "led" BOOL NOT NULL DEFAULT 0,
      CONSTRAINT "former_projects_pkey" PRIMARY KEY (thing_id, project_id, led)
    )
    """)
  end

  def down do
    for table <- ~w(threads agents workers),
        do: execute("DROP TRIGGER IF EXISTS ontic_former_project_#{table}_update")

    execute("DROP TRIGGER IF EXISTS ontic_former_lead_projects_update")
    execute("DROP TABLE former_projects")
  end
end
