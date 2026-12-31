defmodule Ontic.Sentry.Incident do
  @moduledoc """
  One Sentry issue of a watched project, for good (ontic.sentry.rows). `Ontic.Sentry.State` says
  how it changes.

  `exception_type` and `file` hold only names that this machine found in the project's repo. The
  title of the issue is nowhere. When several incidents share one ticket, only the one it belongs
  to has the `ticket_` fields, and the others name it in `same_as_id`. `asked_count` is 1 once the
  open question is out, 2 after the reminder and 3 once a ticket stands in for the answer.
  """
  use Ontic, :schema

  @type t :: %__MODULE__{}

  schema "sentry_incidents" do
    belongs_to :link, Ontic.Sentry.Link
    field :n, :integer
    field :sentry_issue_id, :string
    field :short_id, :string
    field :url, :string
    field :level, :string
    field :exception_type, :string
    field :file, :string

    field :state, Ecto.Enum,
      values: [:new, :asked, :being_fixed, :fix_deployed, :watching, :closed, :known_noise]

    field :reason, Ecto.Enum,
      values: [:created, :regressed, :recurred, :fix_failed, :fix_stalled, :over_limit]

    field :urgent, :boolean, default: false
    field :episode, :integer, default: 1
    field :revision, :integer, default: 0
    field :count, :integer
    field :users, :integer
    field :first_seen, :utc_datetime_usec
    field :last_seen, :utc_datetime_usec
    field :proof, :map
    field :snapshot, :map
    field :bad_proofs, :integer, default: 0
    field :due_at, :utc_datetime_usec
    field :ask_id, Ecto.UUID
    field :asked_at, :utc_datetime_usec
    field :asked_count, :integer, default: 0
    field :answer, :map
    field :snoozed_until, :utc_datetime_usec
    field :snooze_release, :string
    field :same_as_id, Ecto.UUID
    field :ticket_key, Ecto.UUID
    field :ticket_board, :string
    field :ticket_id, :string
    field :ticket_want, Ecto.Enum, values: [:open, :closed]
    field :ticket_gen, :integer, default: 0
    field :ticket_done_gen, :integer, default: 0
    field :ticket_tried_at, :utc_datetime_usec
    field :ticket_error, :string
    field :start_id, Ecto.UUID
    field :worker_ref, :string
    field :pr_repo, :string
    field :pr_number, :integer
    field :merge_sha, :string
    field :merged_at, :utc_datetime_usec
    field :fix_release, :string
    field :deployed_at, :utc_datetime_usec
    field :deploy_proof, Ecto.Enum, values: [:proven, :told]
    field :grace_until, :utc_datetime_usec
    field :quiet_from, :utc_datetime_usec
    field :watch_until, :utc_datetime_usec
    field :quiet_restarts, :integer, default: 0
    field :reconciled_at, :utc_datetime_usec
    field :closed_at, :utc_datetime_usec
    field :closed_reason, Ecto.Enum, values: [:fixed, :by_hand, :shadow]
    field :noise, :map
    field :history, {:array, :map}, default: []
    field :log, {:array, :map}, default: []
    timestamps()
  end
end
