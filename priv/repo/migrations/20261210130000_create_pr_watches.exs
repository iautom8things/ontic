defmodule Ontic.Repo.Migrations.CreatePrWatches do
  # DEV1 (ontic.decision.pr_watcher). One row per watched pull request and
  # target: Ontic polls GitHub once per account per tick for every active
  # row, so no agent polls its own PR. Unaudited, like watches: the row holds
  # PR state as enums and counts, never a PR title or review text. It has no
  # session column, since a target's session changes over time.
  # Reversible: rolling back drops the table.
  use Ecto.Migration

  def change do
    create table(:pr_watches) do
      add :repo_slug, :text, null: false
      add :pr_number, :integer, null: false
      add :domain, :text, null: false
      add :target_kind, :text, null: false
      add :target_ref, :text, null: false
      add :status, :text, null: false, default: "active"
      add :head_sha, :text
      add :checks_state, :text
      add :review_state, :text
      add :mergeable, :text

      add :wake_on, :map,
        null: false,
        default: fragment(~s|'["checks_failed", "changes_requested", "merge_conflict"]'::jsonb|)

      add :last_event_key, :text
      add :events, :integer, null: false, default: 0
      add :last_event_summary, :text
      add :last_checked_at, :utc_datetime_usec
      add :next_check_at, :utc_datetime_usec
      add :expires_at, :utc_datetime_usec, null: false
      add :error, :text
      timestamps()
    end

    create constraint(:pr_watches, :pr_watches_domain, check: "domain IN ('work', 'personal')")
    create constraint(:pr_watches, :pr_watches_pr_number, check: "pr_number > 0")
    create constraint(:pr_watches, :pr_watches_events, check: "events >= 0")

    create constraint(:pr_watches, :pr_watches_target_kind,
             check: "target_kind IN ('worker', 'thread', 'agent')"
           )

    create constraint(:pr_watches, :pr_watches_status,
             check: "status IN ('active', 'merged', 'closed', 'paused', 'errored', 'stopped')"
           )

    create constraint(:pr_watches, :pr_watches_checks_state,
             check: "checks_state IS NULL OR checks_state IN ('pending', 'success', 'failure')"
           )

    create constraint(:pr_watches, :pr_watches_review_state,
             check:
               "review_state IS NULL OR review_state IN ('approved', 'changes_requested', 'review_required')"
           )

    create constraint(:pr_watches, :pr_watches_mergeable,
             check: "mergeable IS NULL OR mergeable IN ('mergeable', 'conflicting', 'unknown')"
           )

    create constraint(:pr_watches, :pr_watches_wake_on, check: "jsonb_typeof(wake_on) = 'array'")

    # One active watch per PR and target; a stopped one can be watched again.
    create unique_index(:pr_watches, [:repo_slug, :pr_number, :target_kind, :target_ref],
             where: "status = 'active'",
             name: :pr_watches_active_key
           )

    create index(:pr_watches, [:target_kind, :target_ref])
    create index(:pr_watches, [:status, :domain])
  end
end
