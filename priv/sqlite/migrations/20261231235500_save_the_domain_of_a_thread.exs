defmodule Ontic.Repo.Sqlite.Migrations.SaveTheDomainOfAThread do
  # The twin of the Postgres migration with this version.
  use Ecto.Migration

  def up do
    execute("""
    ALTER TABLE threads ADD COLUMN "domain" TEXT
    CONSTRAINT threads_domain_limit CHECK (length(domain) <= 255)
    """)

    # What counts today, so no thread changes its domain.
    execute("""
    UPDATE threads SET domain = coalesce(
      (SELECT p.domain FROM projects p WHERE p.id = threads.project_id),
      (SELECT d.domain FROM profile_domains d
        WHERE d.harness = threads.harness AND d.profile = threads.profile),
      'work'
    )
    """)
  end

  def down do
    alter table(:threads) do
      remove :domain
    end
  end
end
