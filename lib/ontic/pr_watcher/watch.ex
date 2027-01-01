defmodule Ontic.PrWatcher.Watch do
  @moduledoc """
  One PR watch (ontic.workers.pr_watch): pull request `pr_number` of
  `repo_slug` (`owner/name`, as `Ontic.Repos.GitMeta` keys a GitHub repo),
  watched for a target, a `worker` by ticket ref, a project `thread` or a
  chat `agent`, so a wake reaches the target's newest session even after the
  one that asked ended. `domain` is the repo's (`Ontic.PrWatcher.repo_domain/1`)
  and picks the GitHub account that reads it.

  Statuses: `active` is polled; `merged` and `closed` saw the PR end;
  `paused` lost access (GitHub answered not found); `errored` was refused
  (a bad token, or an org whose SSO this account has not authorized);
  `stopped` was unwatched, outlived `expires_at` or lost its target.

  `checks_state`, `review_state` and `mergeable` are GitHub's last answer as
  enums, and `last_event_key` hashes them with the head commit. `events`
  counts the changes stored so far: a wake's message id carries the next
  count, so a retried poll wakes nobody twice. `last_event_summary` is built
  from those enums alone.

  `details` holds structured check/review/merge counts plus human-UI-only
  display fields (`title`, `head_ref`, `checks` with validated GitHub URLs);
  `details_hash` hashes `details` independently of `last_event_key` so live
  check progress updates UI without waking agents or bumping `events`.
  Human-UI-only fields in `details` never reach wake text, `pr.status`, or
  `last_event_summary`.

  `last_succeeded_at` tracks the last successful GitHub read separately from
  `last_checked_at`, and `state_changed_at` updates only on meaningful state
  transitions (not routine polls) so UI ordering stays stable.
  `told` holds what the watch already told its target, so a state that comes
  back is no news (`Ontic.PrWatcher.News`).
  `pending_delivery` holds the durable per-watch delivery reservation across
  outside-tx dispatch and timeouts, and `merge_reconcile_pending` guarantees
  merged track/worktree reconciliation completes even after a crash.
  """
  use Ontic, :schema

  import Ecto.Query, only: [from: 2]

  @type t :: %__MODULE__{}

  @statuses [:active, :merged, :closed, :paused, :errored, :stopped]
  @wakes ~w(checks_failed changes_requested merge_conflict checks_passed approved)
  @default_wake_on ~w(checks_failed checks_passed changes_requested approved merge_conflict)

  schema "pr_watches" do
    field :repo_slug, :string
    field :pr_number, :integer
    field :domain, Ecto.Enum, values: [:work, :personal]
    field :target_kind, Ecto.Enum, values: [:worker, :thread, :agent]
    field :target_ref, :string
    field :status, Ecto.Enum, values: @statuses, default: :active
    field :head_sha, :string
    field :checks_state, Ecto.Enum, values: [:pending, :success, :failure]
    field :review_state, Ecto.Enum, values: [:approved, :changes_requested, :review_required]
    field :mergeable, Ecto.Enum, values: [:mergeable, :conflicting, :unknown]
    field :wake_on, {:array, :string}, default: @default_wake_on
    field :last_event_key, :string
    field :events, :integer, default: 0
    field :last_event_summary, :string
    field :details, :map, default: %{}
    field :details_hash, :string
    field :last_checked_at, :utc_datetime_usec
    # Times Ontic asked GitHub, since it was made or since `checks_since`.
    field :checks_count, :integer, default: 0
    field :checks_since, :utc_datetime_usec
    # Checks in a row that got no answer. From the third on, `error` says so.
    field :failed_checks, :integer, default: 0
    field :last_succeeded_at, :utc_datetime_usec
    field :state_changed_at, :utc_datetime_usec
    field :pending_delivery, :map
    field :told, :map
    field :merge_reconcile_pending, :boolean, default: false
    field :next_check_at, :utc_datetime_usec
    field :expires_at, :utc_datetime_usec
    field :error, :string
    timestamps()
  end

  @doc """
  The watches that ended and did not change since `before`. A paused or refused one is a card
  on Home, and one with work left to do is not over.
  """
  @spec ended_before(DateTime.t()) :: Ecto.Query.t()
  def ended_before(before) do
    from w in __MODULE__,
      where: w.status in [:merged, :closed, :stopped] and w.updated_at < ^before,
      where: not w.merge_reconcile_pending and is_nil(w.pending_delivery)
  end

  @doc "The transitions a watch can wake its target on."
  @spec wakes() :: [String.t()]
  def wakes, do: @wakes

  @doc "The transitions a new watch wakes on: failing checks, passing checks, changes requested, an approval and a merge conflict."
  @spec default_wake_on() :: [String.t()]
  def default_wake_on, do: @default_wake_on
end
