defmodule Ontic.Repo.Migrations.AddSiblingsReadAtToThreads do
  # How far the thread that leads a project has read what the project's other
  # threads did. A thread that leads already reads what happens from now on.
  use Ecto.Migration

  def up do
    alter table(:threads) do
      add :siblings_read_at, :utc_datetime_usec
    end

    execute("""
    UPDATE threads SET siblings_read_at = now() AT TIME ZONE 'utc'
    WHERE id IN (SELECT lead_thread_id FROM projects WHERE lead_thread_id IS NOT NULL)
    """)
  end

  def down do
    alter table(:threads) do
      remove :siblings_read_at
    end
  end
end
