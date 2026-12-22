defmodule Ontic.Backfill.Run do
  @moduledoc """
  A project's one backfill run (ontic.backfill.start_requires_questions_and_sources).
  It is `:starting` while its start job reads the archive
  (ontic.backfill.start_runs_as_job), and `:start_failed` with the
  `reason` when that read failed, until Retry starts it again. The start
  job moves it to `:running` (chunk jobs in flight) or `:waiting` (no
  headroom on Claude work until `wait_until`), and from there to `:merging` once
  every chunk finished or failed, and to `:done` when Consolidate wrote the
  digest and set `finished_at`. A Retry on a failed chunk puts a done run
  back to `:running` with no `finished_at` until Consolidate runs again.
  It holds times, ids and counts, never text from a record.
  """
  use Ontic, :schema

  use Ontic.Ledger.Schema, system_only: [:status, :reason], topics: [:project]

  @type t :: %__MODULE__{}

  schema "backfill_runs" do
    field :project_id, Ecto.UUID
    field :source_list_id, Ecto.UUID

    field :status, Ecto.Enum,
      values: [:starting, :start_failed, :running, :waiting, :merging, :done],
      default: :starting

    field :reason, :string
    field :started_at, :utc_datetime_usec
    field :wait_until, :utc_datetime_usec
    field :merged_at, :utc_datetime_usec
    field :consolidated_at, :utc_datetime_usec
    field :finished_at, :utc_datetime_usec
    field :digest_item_id, Ecto.UUID
    timestamps()
  end

  @doc "True while the run waits for headroom: `now` is before its wait_until."
  @spec waiting?(t(), DateTime.t()) :: boolean()
  def waiting?(%__MODULE__{wait_until: nil}, _now), do: false
  def waiting?(%__MODULE__{wait_until: until}, now), do: DateTime.before?(now, until)
end
