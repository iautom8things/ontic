defmodule Ontic.Repo.Migrations.CountWhoLeadsAProject do
  @moduledoc """
  `project_leads` counts each change of who leads a project (ontic.sentry.assigned). A lead that
  goes to another one and back has raised it twice. The database counts in the statement that
  makes the change, so no writer can leave it out. `reminded_at` is when the one reminder of a
  question went out.
  """
  use Ecto.Migration

  def change do
    create table(:project_leads, primary_key: false) do
      add :project_id, :uuid, primary_key: true
      add :assign_gen, :bigint, null: false
    end

    alter table(:sentry_asks) do
      add :reminded_at, :utc_datetime_usec
    end

    execute(
      """
      CREATE FUNCTION ontic_project_lead() RETURNS trigger LANGUAGE plpgsql AS $$
      BEGIN
        INSERT INTO project_leads (project_id, assign_gen) VALUES (NEW.id, 1)
        ON CONFLICT (project_id) DO UPDATE SET assign_gen = project_leads.assign_gen + 1;
        RETURN NULL;
      END
      $$
      """,
      "DROP FUNCTION ontic_project_lead()"
    )

    execute(
      """
      CREATE TRIGGER ontic_project_lead AFTER UPDATE ON projects FOR EACH ROW
      WHEN (OLD.lead_agent_id IS DISTINCT FROM NEW.lead_agent_id
        OR OLD.lead_thread_id IS DISTINCT FROM NEW.lead_thread_id
        OR OLD.domain IS DISTINCT FROM NEW.domain
        OR OLD.lead_pin->>'number' IS DISTINCT FROM NEW.lead_pin->>'number'
        OR OLD.lead_pin->>'machine' IS DISTINCT FROM NEW.lead_pin->>'machine'
        OR OLD.lead_pin->>'tied' IS DISTINCT FROM NEW.lead_pin->>'tied')
      EXECUTE FUNCTION ontic_project_lead()
      """,
      "DROP TRIGGER ontic_project_lead ON projects"
    )

    execute(
      """
      CREATE FUNCTION ontic_project_lead_thread() RETURNS trigger LANGUAGE plpgsql AS $$
      BEGIN
        INSERT INTO project_leads (project_id, assign_gen)
        SELECT id, 1 FROM projects WHERE lead_thread_id = NEW.id
        ON CONFLICT (project_id) DO UPDATE SET assign_gen = project_leads.assign_gen + 1;
        RETURN NULL;
      END
      $$
      """,
      "DROP FUNCTION ontic_project_lead_thread()"
    )

    execute(
      """
      CREATE TRIGGER ontic_project_lead_thread AFTER UPDATE ON threads FOR EACH ROW
      WHEN ((OLD.archived_at IS NULL) IS DISTINCT FROM (NEW.archived_at IS NULL)
        OR OLD.project_id IS DISTINCT FROM NEW.project_id)
      EXECUTE FUNCTION ontic_project_lead_thread()
      """,
      "DROP TRIGGER ontic_project_lead_thread ON threads"
    )
  end
end
