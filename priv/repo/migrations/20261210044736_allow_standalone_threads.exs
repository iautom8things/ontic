defmodule Ontic.Repo.Migrations.AllowStandaloneThreads do
  # UX1 (ontic.runtime.session.req.standalone_threads). A thread may start
  # with no project, so the owner can just start talking and file it under a
  # project later, or never. Additive: an older release reads every row it
  # wrote, since it never wrote a thread without a project.
  # Rolling back fails while a standalone thread exists; attach or archive
  # them first.
  use Ecto.Migration

  def up do
    execute "ALTER TABLE threads ALTER COLUMN project_id DROP NOT NULL"

    create index(:threads, [:archived_at, "inserted_at DESC"],
             name: :threads_standalone_index,
             where: "project_id IS NULL"
           )
  end

  def down do
    drop index(:threads, [:archived_at, "inserted_at DESC"], name: :threads_standalone_index)
    execute "ALTER TABLE threads ALTER COLUMN project_id SET NOT NULL"
  end
end
