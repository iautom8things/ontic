defmodule Ontic.Repo.Migrations.SaveTheDomainOfAThread do
  # updated_at stays, since the lists of settled threads sort by it.
  use Ecto.Migration

  def up do
    alter table(:threads) do
      add :domain, :string
    end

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
