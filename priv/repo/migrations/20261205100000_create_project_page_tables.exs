defmodule Ontic.Repo.Migrations.CreateProjectPageTables do
  # Stage B3a: the owner's eval questions (ontic.handover), uploaded transcripts
  # (ontic.web.project) and the frozen triage-chief archive with one row per
  # imported file (ontic.backfill). Every table sits under the ledger.
  # archive_files.sha256 is unique, so the same bytes are never imported twice.
  # change_rows keeps no old question text: agents never read a question
  # before the acceptance run (ontic.handover.questions_hidden_until_acceptance).
  use Ecto.Migration

  alias Ontic.Ledger.Migration, as: LedgerMigration

  def change do
    create table(:eval_questions) do
      add :project_id, references(:projects, type: :binary_id), null: false
      add :n, :integer
      add :text, :text, null: false
      add :missed, :boolean, null: false, default: false
      timestamps()
    end

    create unique_index(:eval_questions, [:project_id, :n],
             where: "NOT missed",
             name: :eval_questions_one_per_n
           )

    create constraint(:eval_questions, :eval_questions_n, check: "missed OR n BETWEEN 1 AND 10")

    create table(:uploads) do
      add :project_id, references(:projects, type: :binary_id), null: false
      add :source_id, references(:sources, type: :binary_id), null: false
      add :name, :text, null: false
      add :path, :text, null: false
      add :sha256, :text, null: false
      add :size, :bigint, null: false
      timestamps()
    end

    create index(:uploads, [:project_id])
    create unique_index(:uploads, [:source_id])

    create table(:archives) do
      add :project_id, references(:projects, type: :binary_id), null: false
      add :handover_from, :text
      add :record_count, :integer, null: false, default: 0
      add :first_at, :utc_datetime_usec
      add :last_at, :utc_datetime_usec
      timestamps()
    end

    create index(:archives, [:project_id])

    create table(:archive_files) do
      add :archive_id, references(:archives, type: :binary_id), null: false
      add :project_id, references(:projects, type: :binary_id), null: false
      add :name, :text, null: false
      add :path, :text, null: false
      add :sha256, :text, null: false
      add :size, :bigint, null: false
      add :record_count, :integer, null: false, default: 0
      timestamps()
    end

    create unique_index(:archive_files, [:sha256])
    create index(:archive_files, [:archive_id])

    LedgerMigration.audit_table(:eval_questions, exclude: [:text])
    Enum.each([:uploads, :archives, :archive_files], &LedgerMigration.audit_table/1)
  end
end
