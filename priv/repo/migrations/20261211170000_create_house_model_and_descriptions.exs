defmodule Ontic.Repo.Migrations.CreateHouseModelAndDescriptions do
  # HOUSE_MODEL1 (ontic.house). Ontic's own model: one pick per host, a
  # singleton row whose key can only be true, audited, so the owner's pick is
  # one ledger change. Each run Ontic makes on it lands in house_runs, which
  # is not audited, so a hundred runs a day write no ledger changes. Projects
  # and threads gain a description and where it came from, and threads where
  # their title came from. A thread that already has a title counts it as
  # the owner's, so Ontic never renames what they have. Additive: rolling back
  # drops the tables and the columns.
  use Ecto.Migration

  alias Ontic.Ledger.Migration, as: LedgerMigration

  def change do
    create table(:house_model, primary_key: false) do
      add :id, :boolean, primary_key: true, default: true
      add :harness, :text, null: false
      add :model, :text, null: false
      add :profile, :text, null: false
      timestamps()
    end

    create constraint(:house_model, :house_model_singleton, check: "id")

    create constraint(:house_model, :house_model_harness, check: "harness IN ('claude', 'codex')")

    LedgerMigration.audit_table(:house_model)

    create table(:house_runs) do
      add :task, :text, null: false
      add :subject_id, :uuid
      add :harness, :text, null: false
      add :model, :text, null: false
      add :profile, :text, null: false
      add :error, :text
      timestamps(updated_at: false)
    end

    create index(:house_runs, [:inserted_at])

    # IF NOT EXISTS: a test that migrates part way adds them early.
    execute(
      """
      ALTER TABLE projects
        ADD COLUMN IF NOT EXISTS description text,
        ADD COLUMN IF NOT EXISTS description_source text,
        ADD COLUMN IF NOT EXISTS described_at timestamp
      """,
      """
      ALTER TABLE projects
        DROP COLUMN IF EXISTS description,
        DROP COLUMN IF EXISTS description_source,
        DROP COLUMN IF EXISTS described_at
      """
    )

    create constraint(:projects, :projects_description_length,
             check: "char_length(description) <= 280"
           )

    create constraint(:projects, :projects_description_source,
             check: "description_source IN ('manual', 'agent', 'ontic')"
           )

    alter table(:threads) do
      add :description, :text
      add :description_source, :text
      add :title_source, :text
      add :described_turn, :integer
      add :substantive_turns, :integer, null: false, default: 0
    end

    create constraint(:threads, :threads_description_length,
             check: "char_length(description) <= 160"
           )

    create constraint(:threads, :threads_description_source,
             check: "description_source IN ('manual', 'agent', 'ontic')"
           )

    create constraint(:threads, :threads_title_source,
             check: "title_source IN ('manual', 'agent', 'first_message', 'ontic')"
           )

    execute(
      "UPDATE threads SET title_source = 'manual' WHERE title IS NOT NULL",
      "SELECT 1"
    )

    # Cmd K finds a thread by a word of its description; Ontic.Search
    # writes the same expression so Postgres picks this index.
    execute(
      "CREATE INDEX threads_description_words ON threads USING gin ((to_tsvector('simple', coalesce(description, ''))))",
      "DROP INDEX threads_description_words"
    )
  end
end
