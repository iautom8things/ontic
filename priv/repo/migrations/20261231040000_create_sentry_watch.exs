defmodule Ontic.Repo.Migrations.CreateSentryWatch do
  @moduledoc """
  A watched Sentry project, one row for each of its issues, and the questions about them
  (ontic.sentry.rows). The words in status, state and reason have no check, since SQLite can't
  widen one later. `link_id` of a question has no reference: an agent's machine keeps questions of
  a link it does not have.
  """
  use Ecto.Migration

  def change do
    create table(:sentry_project_links) do
      add :project_id, references(:projects), null: false
      add :home_machine, :text, null: false
      add :home_gen, :integer, null: false
      add :source_id, references(:event_sources), null: false
      add :tenant, :text, null: false
      add :sentry_project_id, :text, null: false
      add :sentry_project_slug, :text, null: false
      add :environment, :text, null: false
      add :status, :text, null: false
      add :board, :text, null: false
      add :claims_board, :text, null: false
      add :claims_remote, :text, null: false
      add :claim_ticket_id, :text, null: false
      add :claim_checked_at, :utc_datetime_usec
      add :wish_gen, :integer, null: false, default: 1
      add :last_obs, :integer, null: false, default: 0
      add :baseline_at, :utc_datetime_usec
      add :baseline_ids, {:array, :text}, null: false, default: []
      add :baseline_obs, :integer
      add :settings, :map, null: false, default: %{}
      add :noise, {:array, :map}, null: false, default: []
      add :follows, {:array, :map}, null: false, default: []
      add :changes, {:array, :map}, null: false, default: []
      add :place, :map, null: false, default: %{}
      add :facts, :map, null: false, default: %{}
      add :facts_at, :utc_datetime_usec
      add :last_n, :integer, null: false, default: 0
      add :last_state_at, :utc_datetime_usec
      add :gap_since, :utc_datetime_usec
      add :next_ask_at, :utc_datetime_usec
      add :urgent_ask_at, :utc_datetime_usec
      add :ended_at, :utc_datetime_usec
      add :end_reason, :text
      timestamps()
    end

    create table(:sentry_incidents) do
      add :link_id, references(:sentry_project_links), null: false
      add :n, :integer, null: false
      add :sentry_issue_id, :text, null: false
      add :short_id, :text, null: false
      add :url, :text
      add :level, :text
      add :exception_type, :text
      add :file, :text
      add :state, :text, null: false
      add :reason, :text, null: false
      add :urgent, :boolean, null: false, default: false
      add :episode, :integer, null: false, default: 1
      add :revision, :integer, null: false, default: 0
      add :count, :integer, null: false
      add :users, :integer, null: false
      add :first_seen, :utc_datetime_usec, null: false
      add :last_seen, :utc_datetime_usec, null: false
      add :proof, :map
      add :snapshot, :map
      add :bad_proofs, :integer, null: false, default: 0
      add :due_at, :utc_datetime_usec
      add :ask_id, :uuid
      add :asked_at, :utc_datetime_usec
      add :asked_count, :integer, null: false, default: 0
      add :answer, :map
      add :snoozed_until, :utc_datetime_usec
      add :snooze_release, :text
      add :same_as_id, references(:sentry_incidents)
      add :ticket_key, :uuid
      add :ticket_board, :text
      add :ticket_id, :text
      add :ticket_want, :text
      add :ticket_gen, :integer, null: false, default: 0
      add :ticket_tried_at, :utc_datetime_usec
      add :ticket_error, :text
      add :start_id, :uuid
      add :worker_ref, :text
      add :pr_repo, :text
      add :pr_number, :integer
      add :merge_sha, :text
      add :merged_at, :utc_datetime_usec
      add :fix_release, :text
      add :deployed_at, :utc_datetime_usec
      add :deploy_proof, :text
      add :grace_until, :utc_datetime_usec
      add :quiet_from, :utc_datetime_usec
      add :watch_until, :utc_datetime_usec
      add :quiet_restarts, :integer, null: false, default: 0
      add :reconciled_at, :utc_datetime_usec
      add :closed_at, :utc_datetime_usec
      add :closed_reason, :text
      add :noise, :map
      add :history, {:array, :map}, null: false, default: []
      add :log, {:array, :map}, null: false, default: []
      timestamps()
    end

    create table(:sentry_asks) do
      add :link_id, :uuid, null: false
      add :code, :text, null: false
      add :home_machine, :text, null: false
      add :home_gen, :integer, null: false
      add :to_ref, :map, null: false, default: %{}
      add :assign, :map, null: false, default: %{}
      add :incidents, {:array, :map}, null: false, default: []
      add :sent_at, :utc_datetime_usec
      add :remind_at, :utc_datetime_usec
      add :ticket_at, :utc_datetime_usec
      add :consumed_at, :utc_datetime_usec
      add :void_at, :utc_datetime_usec
      add :void_reason, :text
      add :answer, :map
      add :outcome, :map
      timestamps()
    end

    create unique_index(:sentry_project_links, [:tenant, :sentry_project_id],
             where: "ended_at IS NULL"
           )

    create unique_index(:sentry_incidents, [:link_id, :sentry_issue_id])

    create unique_index(:sentry_incidents, [:link_id, :n])

    create index(:sentry_incidents, [:due_at], where: "due_at IS NOT NULL")

    create unique_index(:sentry_incidents, [:ticket_board, :ticket_id],
             where: "ticket_id IS NOT NULL"
           )

    create unique_index(:sentry_incidents, [:ticket_key], where: "ticket_key IS NOT NULL")

    create index(:sentry_incidents, [:same_as_id])
    create unique_index(:sentry_asks, [:link_id, :code])
  end
end
