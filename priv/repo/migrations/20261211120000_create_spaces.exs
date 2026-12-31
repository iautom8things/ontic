defmodule Ontic.Repo.Migrations.CreateSpaces do
  # THEMES_DOMAINS1 (ontic.domains.req.spaces). A space is a label inside
  # Work or Personal, never a third domain: `projects.space_id` points at
  # (spaces.id, spaces.domain) through a composite foreign key on
  # (space_id, domain), so Postgres keeps a project and its space on the
  # same side of the wall and the domain rule never reads a space. Spaces
  # are audited, and the ledger refuses DELETE, so a deleted space keeps
  # its row with deleted_at set. Additive: rolling back drops the column
  # and the table.
  use Ecto.Migration

  alias Ontic.Ledger.Migration, as: LedgerMigration

  def change do
    create table(:spaces) do
      add :slug, :text, null: false
      add :label, :text, null: false
      add :mark, :text, null: false
      add :domain, :text, null: false
      add :tint, :text, null: false
      add :position, :integer, null: false, default: 0
      add :deleted_at, :utc_datetime_usec
      timestamps()
    end

    create constraint(:spaces, :spaces_domain, check: "domain IN ('work', 'personal')")

    create constraint(:spaces, :spaces_tint,
             check: "tint IN ('space-1', 'space-2', 'space-3', 'space-4')"
           )

    create constraint(:spaces, :spaces_slug,
             check:
               "slug ~ '^[a-z0-9][a-z0-9-]{0,39}$' AND slug NOT IN ('all', 'work', 'personal')"
           )

    create constraint(:spaces, :spaces_label_length, check: "char_length(label) BETWEEN 1 AND 40")
    create constraint(:spaces, :spaces_mark_length, check: "char_length(mark) BETWEEN 1 AND 2")

    create unique_index(:spaces, [:slug], where: "deleted_at IS NULL")
    # Gone since share_space_tints, so its way back drops it only when it is there.
    create_if_not_exists unique_index(:spaces, [:tint], where: "deleted_at IS NULL")
    create unique_index(:spaces, [:id, :domain])

    LedgerMigration.audit_table(:spaces)

    # IF NOT EXISTS: a test that migrates part way adds it early.
    execute(
      "ALTER TABLE projects ADD COLUMN IF NOT EXISTS space_id uuid",
      "ALTER TABLE projects DROP COLUMN IF EXISTS space_id"
    )

    create index(:projects, [:space_id])

    execute(
      """
      ALTER TABLE projects ADD CONSTRAINT projects_space_wall
        FOREIGN KEY (space_id, domain) REFERENCES spaces (id, domain) ON DELETE RESTRICT
      """,
      "ALTER TABLE projects DROP CONSTRAINT projects_space_wall"
    )
  end
end
