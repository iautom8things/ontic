---
id: ontic.decision.pr_watcher
status: accepted
date: 2026-12-10
affects:
  - ontic.workers
  - ontic.tools
---

# One PR watcher polls GitHub for every agent, and agents stop polling their own PRs

## Context

ontic.workers.no_github_poller kept Ontic off GitHub entirely: a worker's track moved only on its own events, and nothing polled. Agents filled the gap themselves. A worker that opened a PR waited on CI and reviews with `gh pr checks` in a loop or a watch, so each open PR kept a frontier model awake and spent its own share of the GitHub API quota. With N workers, that is N polling loops reading the same few PRs. The owner ruled on 2026-12-10 that one cheap, central watcher replaces them.

## Decision

Ontic runs one PR watcher. A `pr_watches` row names a PR and the target to wake (a worker, a project thread or a chat agent), never a session, since a target's session changes over time. A worker's `gh pr create` registers one, and `pr.watch` or the Watch PR button adds one by hand.

`Ontic.Jobs.PrWatchPoll` is one self-scheduling Oban job per GitHub account on its own `pr_watcher` queue, with no cron, serialized per account via `Repo.advisory_lock!("ontic_pr_watch_sched:" <> account)`. Each run locks and rechecks expiry/gone watches before polling, deduplicates active watches by `{repo_slug, pr_number}`, and sends one GraphQL request per chunk of up to 50 unique PRs: state, head commit, mergeable, exact merge state, review decision, draft and auto-merge flags, review-thread resolution counts and `totalCount`, head check rollup contexts (`totalCount`, `pageInfo`, and GitHub-only links), title, head branch, and top-level `rateLimit` (stored in a supervised ETS table by `Ontic.PrWatcher.RateLimit`). Manual `Check now` actions reschedule the account's waiting `PrWatchPoll` job to `now` under the per-account scheduling lock rather than calling the poller directly, preserving the 60-second cadence. That costs about one point a minute of the 5,000 an hour GitHub allows. The account comes from the repo owner's domain and `github_accounts` config, and the token from `gh auth token --user <account>`. Workers may watch only repositories they own (project or checkout, never historical watches), while threads and PMs may watch their own repo or any Ontic-tracked project repo in their same domain; manual UI registration applies the same ownership and domain rules while preserving automatic `gh pr create` worker tracking.

A watch wakes its target through Ontic's durable reservation protocol: lock active row `FOR UPDATE`, reject stale snapshots (`now < last_succeeded_at`), reconcile any prior `pending_delivery` (recovering accepted wakes across session replacement or deferring while a live sender or stalled mailbox is still in flight), reserve `event_n`/`message_id`/`event_key` atomically in `pending_delivery`, deliver outside the transaction via `Ontic.Watches.Deliver.to_target/5` with a `before_dispatch` revalidation of status, expiry, target, token, and current `wake_on`, and finalize only the matching token. Omitting `wake_on` uses all five (`checks_failed`, `checks_passed`, `changes_requested`, `approved`, `merge_conflict`); passing `[]` disables all five configurable transitions while threads and chat agents still receive merge and close notices and a worker receives them only for a PR that is not its own, so a worker that is done is not woken by its own merge. Live UI details (`details`, including `checks_total`, `checks_shown`, `checks_truncated`, `checks_capped`, `check_basis`, `review_threads_total`, and `review_threads_truncated`) are hashed separately in `details_hash` so live check progress and error recovery update UI via broadcast without waking agents or bumping `events`, while `last_succeeded_at` and `state_changed_at` stay distinct from `last_checked_at`. Wake text (with `-R <repo_slug>` on suggested `gh` commands), `pr.status`, and `last_event_summary` come from enums, safe counts and the PR's repo and number only; human-UI-only fields (`title`, `head_ref`, check names and URLs) are strictly firewalled from every agent prompt and tool result, and check URLs are stripped unless they start with `https://github.com/`.

Each look is compared with what the watch told before (`told`), not with the last state alone. Staged check suites make one commit pass, run and pass again, and a PR that waits for a review passes at every push. That woke busy threads mostly for passing checks on a PR GitHub still blocked.

So passing checks wake once per commit, when no check on that commit runs any more. An earlier rule told a blocked PR's passes once for all its pushes. Where a rule keeps every PR blocked until somebody merges it by hand, "it can merge" never comes, and each later green commit stayed silent. A check that is not required counts as running too, or the news comes while half the jobs still run. It holds the news back for at most 30 minutes after the required ones passed, then the news says how many still run. How many of them failed stands there too, as a count. Coverage checks known to be advisory never count. A failed required check wakes at once and waits for nothing. On a blocked PR the next look has to find the same, because a staged suite can start seconds after the last one ended. The ten minutes it waited before are gone.

A commit keeps the checks of every run of a workflow. Of one workflow, event and check name only the newest run counts, for the wakes, the page and the badge. A check that was cancelled counts for nothing once a newer run of its workflow and event exists, also while that run has not made its own check of the name yet. With nothing newer it stays a failure. A check without a workflow run, such as a status or another app's, stands for itself, so two apps never hide each other. Asking for the run costs no extra point.

`told` keeps the keys an older release reads and writes. A commit that release saw green and left untold stays untold, so an update wakes nobody for it.

The track keeps its meaning. Checks is a local `mix precommit`, `make gates` or `mix test`. Committing `status: :merged` atomically sets `merge_reconcile_pending: true` in the same transaction so `Ontic.PrWatcher.reconcile_merged/2`, `reconcile_boot/1`, and `ReliabilitySweep` guarantee idempotent completion even across a crash. The watcher moves a worker to Merged only when the merged PR's repository matches the worker's own repository, and settles a worktree thread only when `worktree_state == :ready`, the repository matches the thread's project repository, and the PR's `head_ref` matches `worktree_branch` when both are present. GitHub's CI, review and conflict state shows on the card's PR chip and PR views instead. Every change broadcasts `{:pr_watch, target}`, and each completed account poll broadcasts `{:pr_watch_polled, account, now}` on `PrWatcher.topic()`.

This supersedes the "no Oban job polls GitHub" half of ontic.workers.no_github_poller, whose statement is rewritten in place with ontic.workers.track_from_own_events.

## Consequences

Agents stop spending turns and API calls on polling, and a failing PR still reaches its worker within about a minute. Ontic now holds a GitHub token for the length of one request per account per minute, and depends on gh being signed in to each configured account; a missing or refused token errors the watch and says so on the card rather than failing silently. A work repo needs a work account in `github_accounts` before it gets watched. Watches last 30 days, so a PR left open longer needs a new watch.
