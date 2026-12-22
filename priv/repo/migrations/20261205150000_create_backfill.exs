defmodule Ontic.Repo.Migrations.CreateBackfill do
  # Stage E1 (ontic.backfill). backfill_runs holds one run per project,
  # backfill_chunks one row per unit of extraction work (an archive chunk or
  # one approved source), fact_candidates what extractors propose before the
  # merge commits facts, and source_lists the PM's proposed source list and
  # the owner's approval of it. Every table sits under the ledger, so each write
  # is a change and reaches the project's topic through the listener.
  #
  # backfill_chunks keeps record uuids and times, never record text
  # (ontic.backfill.chunks_keep_no_text).
  use Ecto.Migration

  alias Ontic.Ledger.Migration, as: LedgerMigration

  def change do
    create table(:source_lists) do
      add :project_id, references(:projects, type: :binary_id), null: false
      add :status, :text, null: false, default: "proposed"
      add :sources, {:array, :map}, null: false, default: []
      add :item_id, :binary_id
      add :approved_at, :utc_datetime_usec
      timestamps()
    end

    create index(:source_lists, [:project_id])

    create constraint(:source_lists, :source_lists_status,
             check: "status IN ('proposed', 'approved', 'replaced')"
           )

    create table(:backfill_runs) do
      add :project_id, references(:projects, type: :binary_id), null: false
      add :source_list_id, references(:source_lists, type: :binary_id)
      add :status, :text, null: false, default: "running"
      add :started_at, :utc_datetime_usec, null: false
      add :wait_until, :utc_datetime_usec
      add :merged_at, :utc_datetime_usec
      add :consolidated_at, :utc_datetime_usec
      add :finished_at, :utc_datetime_usec
      add :digest_item_id, :binary_id
      timestamps()
    end

    create unique_index(:backfill_runs, [:project_id], name: :backfill_runs_one_per_project)

    create constraint(:backfill_runs, :backfill_runs_status,
             check: "status IN ('running', 'waiting', 'merging', 'done')"
           )

    create table(:backfill_chunks) do
      add :run_id, references(:backfill_runs, type: :binary_id), null: false
      add :project_id, references(:projects, type: :binary_id), null: false
      add :source, :text, null: false
      add :n, :integer, null: false
      add :target, :text
      add :archive_id, references(:archives, type: :binary_id)
      add :first_uuid, :text
      add :last_uuid, :text
      add :items, {:array, :map}, null: false, default: []
      add :record_count, :integer, null: false, default: 0
      add :token_count, :integer, null: false, default: 0
      add :status, :text, null: false, default: "pending"
      add :attempts, :integer, null: false, default: 0
      add :session_id, :binary_id
      add :reason, :text
      add :retry_at, :utc_datetime_usec
      add :refused, :integer, null: false, default: 0
      timestamps()
    end

    create unique_index(:backfill_chunks, [:run_id, :source, :n])
    create index(:backfill_chunks, [:session_id])

    create constraint(:backfill_chunks, :backfill_chunks_source,
             check: "source IN ('archive', 'slack', 'jira', 'bw', 'artifacts')"
           )

    create constraint(:backfill_chunks, :backfill_chunks_status,
             check: "status IN ('pending', 'running', 'waiting', 'done', 'failed')"
           )

    create table(:fact_candidates) do
      add :run_id, references(:backfill_runs, type: :binary_id), null: false
      add :project_id, references(:projects, type: :binary_id), null: false
      add :chunk_id, references(:backfill_chunks, type: :binary_id), null: false
      add :attempt, :integer, null: false
      add :source_kind, :text, null: false
      add :locator, :map, null: false
      add :observed_at, :utc_datetime_usec
      add :subject, :text, null: false
      add :subject_kind, :text, null: false
      add :predicate, :text, null: false
      add :value, :text, null: false
      add :object_kind, :text
      add :valid_from, :utc_datetime_usec
      add :equivalents, {:array, :text}, null: false, default: []
      add :excerpt, :text
      add :archive, :boolean, null: false, default: false
      add :redacted, :boolean, null: false, default: false
      add :status, :text, null: false, default: "pending"
      add :fact_id, references(:facts, type: :binary_id)
      add :note, :text
      timestamps()
    end

    create index(:fact_candidates, [:run_id, :status])
    create index(:fact_candidates, [:chunk_id, :attempt])

    create constraint(:fact_candidates, :fact_candidates_status,
             check: "status IN ('pending', 'merged', 'skipped')"
           )

    create constraint(:fact_candidates, :fact_candidates_excerpt,
             check: "excerpt IS NULL OR char_length(excerpt) <= 280"
           )

    Enum.each(
      [:source_lists, :backfill_runs, :backfill_chunks, :fact_candidates],
      &LedgerMigration.audit_table/1
    )
  end
end
