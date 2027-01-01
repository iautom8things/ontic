defmodule Ontic.Repo.Migrations.CreateTerminals do
  use Ecto.Migration

  # `backend` has no check: SQLite cannot change one, and more backends are to come.
  def change do
    create table(:terminals) do
      add :thread_id, references(:threads, on_delete: :delete_all), null: false
      add :project_id, references(:projects, on_delete: :nilify_all)
      add :domain, :text, null: false
      add :backend, :text, null: false
      add :backend_ref, :map, null: false
      add :origin, :text, null: false
      add :access, :text, null: false
      add :tainted_after_auth, :boolean, null: false, default: false
      add :title, :text
      add :cwd, :text
      add :last_command, :text
      add :last_exit_code, :integer
      add :closed_at, :utc_datetime_usec
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create index(:terminals, [:thread_id])
    create index(:terminals, [:project_id])

    create constraint(:terminals, :terminals_domain, check: "domain in ('work', 'personal')")

    create constraint(:terminals, :terminals_origin,
             check: "origin in ('human', 'run_in_terminal', 'agent')"
           )

    create constraint(:terminals, :terminals_access,
             check: "access in ('private', 'read', 'type')"
           )
  end
end
