defmodule Ontic.Repo.Sqlite.Migrations.CreateUnpinnedLinkedProjects do
  # The twin of the Postgres migration with this version (ontic.web.project.req.linked_pin).
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE "unpinned_linked_projects" (
      "id" TEXT NOT NULL,
      "instance" TEXT NOT NULL CONSTRAINT unpinned_linked_projects_instance_limit CHECK (length(instance) <= 255),
      "slug" TEXT NOT NULL CONSTRAINT unpinned_linked_projects_slug_limit CHECK (length(slug) <= 255),
      "inserted_at" TEXT NOT NULL,
      CONSTRAINT "unpinned_linked_projects_pkey" PRIMARY KEY (id)
    )
    """)

    execute(
      "CREATE UNIQUE INDEX unpinned_linked_projects_instance_slug_index ON unpinned_linked_projects (instance, slug)"
    )
  end

  def down, do: execute("DROP TABLE unpinned_linked_projects")
end
