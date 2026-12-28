defmodule Ontic.Repo.Migrations.CreateFormerProjects do
  @moduledoc """
  The projects a thread, an agent or a worker was in before, and with `led` those that an agent
  led before (ontic.access.req.shared_project). The database writes the list itself, in the statement that changes the project, so no writer
  can leave it out. It has no foreign key: a project that is gone still counts.
  """
  use Ecto.Migration

  @tables ~w(threads agents workers)

  def change do
    create table(:former_projects, primary_key: false) do
      add :thing_id, :uuid, primary_key: true
      add :project_id, :uuid, primary_key: true
      add :led, :boolean, primary_key: true, default: false
    end

    Ontic.Ledger.Migration.append_only(:former_projects)

    execute(
      """
      CREATE FUNCTION ontic_former_project() RETURNS trigger LANGUAGE plpgsql AS $$
      BEGIN
        INSERT INTO former_projects (thing_id, project_id) VALUES (OLD.id, OLD.project_id)
        ON CONFLICT DO NOTHING;
        RETURN NULL;
      END
      $$
      """,
      "DROP FUNCTION ontic_former_project()"
    )

    for table <- @tables do
      execute(
        """
        CREATE TRIGGER ontic_former_project AFTER UPDATE ON #{table} FOR EACH ROW
        WHEN (OLD.project_id IS NOT NULL AND OLD.project_id IS DISTINCT FROM NEW.project_id)
        EXECUTE FUNCTION ontic_former_project()
        """,
        "DROP TRIGGER ontic_former_project ON #{table}"
      )
    end

    execute(
      """
      CREATE FUNCTION ontic_former_lead() RETURNS trigger LANGUAGE plpgsql AS $$
      BEGIN
        INSERT INTO former_projects (thing_id, project_id, led)
        VALUES (OLD.lead_agent_id, OLD.id, true) ON CONFLICT DO NOTHING;
        RETURN NULL;
      END
      $$
      """,
      "DROP FUNCTION ontic_former_lead()"
    )

    execute(
      """
      CREATE TRIGGER ontic_former_lead AFTER UPDATE ON projects FOR EACH ROW
      WHEN (OLD.lead_agent_id IS NOT NULL AND OLD.lead_agent_id IS DISTINCT FROM NEW.lead_agent_id)
      EXECUTE FUNCTION ontic_former_lead()
      """,
      "DROP TRIGGER ontic_former_lead ON projects"
    )
  end
end
