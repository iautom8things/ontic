defmodule Ontic.Evals.Question do
  @moduledoc """
  One of the owner's eval questions for a project (ontic.handover.questions_saved).
  Questions 1 to 10 are the set they write on the Handover tab before the
  backfill runs: one row per number, never more than ten that are not marked
  missed. A missed question (stage E2) has no number. The text reaches no
  agent before the acceptance run (ontic.handover.questions_hidden_until_acceptance),
  so only the owner writes it and no tool reads this table.

  `accepted_source_ids` are the sources they accepted for the question by
  marking a Claude answer Right, and `accepted_answer_id` names that answer
  (ontic.evals.accept_copies_sources).
  """
  use Ontic, :schema

  use Ontic.Ledger.Schema, system_only: [:text], topics: [:project]

  @type t :: %__MODULE__{}

  schema "eval_questions" do
    field :project_id, Ecto.UUID
    field :n, :integer
    field :text, :string
    field :missed, :boolean, default: false
    field :accepted_source_ids, {:array, Ecto.UUID}, default: []
    field :accepted_answer_id, Ecto.UUID
    timestamps()
  end
end
