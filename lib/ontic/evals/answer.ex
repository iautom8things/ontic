defmodule Ontic.Evals.Answer do
  @moduledoc """
  One answer of a run (ontic.evals.citations_served_only): its question, the
  eval session and turn that answered, and the refs its `[[f-...]]` markers
  name sorted three ways. `cited_refs` were served to that session in that
  turn, with their facts' `cited_source_ids`; `unserved_refs` name facts it
  was not served; `unknown_refs` match no fact. No column holds the answer's
  text: the page reads it from harness storage by session and turn.

  `grader_grade`, `missing_source_ids` and `grader_reason` are the code
  grader's result on a Codex, Antigravity or Grok answer. `grade` and
  `graded_by` are the grade that counts: the grader's, or the owner's mark,
  which replaces it.
  """
  use Ontic, :schema

  use Ontic.Ledger.Schema,
    system_only: [
      :cited_refs,
      :unserved_refs,
      :unknown_refs,
      :grader_grade,
      :grader_reason,
      :grade,
      :graded_by
    ],
    topics: [:project]

  @type t :: %__MODULE__{}

  schema "eval_answers" do
    field :run_id, Ecto.UUID
    field :project_id, Ecto.UUID
    field :question_id, Ecto.UUID
    field :position, :integer
    field :session_id, Ecto.UUID
    field :turn, :integer
    field :cited_refs, {:array, :string}, default: []
    field :cited_source_ids, {:array, Ecto.UUID}, default: []
    field :unserved_refs, {:array, :string}, default: []
    field :unknown_refs, {:array, :string}, default: []
    field :grader_grade, Ecto.Enum, values: [:pass, :fail]
    field :missing_source_ids, {:array, Ecto.UUID}, default: []
    field :grader_reason, :string
    field :grade, Ecto.Enum, values: [:right, :wrong, :pass, :fail]
    field :graded_by, Ontic.Compat.LegacyOwner, values: [:owner, :grader]
    timestamps()
  end

  @doc "Whether the answer counts as passing: graded pass or marked Right."
  @spec passing?(t()) :: boolean()
  def passing?(%__MODULE__{grade: grade}), do: grade in [:pass, :right]

  @doc "Whether the owner has marked it."
  @spec marked?(t()) :: boolean()
  def marked?(%__MODULE__{graded_by: by}), do: by == :owner
end
