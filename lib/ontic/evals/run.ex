defmodule Ontic.Evals.Run do
  @moduledoc """
  One run of a question set on a harness (ontic.evals.run_in_eval_session):
  the eval session it asked in, the questions in the order it asks them,
  the question it is asking now and, for a failed run, why, when a quota
  resets and the question it stopped at. `set` is `:acceptance` (the owner's
  questions) or `:rehearsal` (the 3 rehearsal questions).
  """
  use Ontic, :schema

  use Ontic.Ledger.Schema,
    system_only: [:set, :harness, :model, :profile, :status, :failure_reason],
    topics: [:project]

  @type t :: %__MODULE__{}

  @harnesses [:claude, :codex, :antigravity, :grok]

  schema "eval_runs" do
    field :project_id, Ecto.UUID
    field :set, Ecto.Enum, values: [:acceptance, :rehearsal], default: :acceptance
    field :harness, Ecto.Enum, values: @harnesses
    field :model, :string
    field :profile, :string
    field :session_id, Ecto.UUID
    field :question_ids, {:array, Ecto.UUID}, default: []
    field :status, Ecto.Enum, values: [:running, :done, :failed], default: :running
    field :asking, :integer
    field :failure_reason, Ontic.Compat.LegacyOwner, current: "ended_by_owner"
    field :reset_at, :utc_datetime_usec
    field :stopped_at, :integer
    field :started_at, :utc_datetime_usec
    field :finished_at, :utc_datetime_usec
    timestamps()
  end

  @doc "The four harnesses, in the order the rows show them."
  @spec harnesses() :: [atom()]
  def harnesses, do: @harnesses

  @doc "How many questions the run asks."
  @spec total(t()) :: non_neg_integer()
  def total(%__MODULE__{question_ids: ids}), do: length(ids)
end
