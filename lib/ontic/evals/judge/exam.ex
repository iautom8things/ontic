defmodule Ontic.Evals.Judge.Exam do
  @moduledoc """
  One exam of a judge on the known pairs (ontic.evals_judge.exam): the model
  asked for, the exact `version` that answered, the `prompt` with its pairs,
  how many it got right and the names of those it `missed`. The last one
  counts, so a judge that passed once and fails later is silent again. Not
  audited: an exam changes nothing the owner wrote.
  """
  use Ontic, :schema

  import Ecto.Query, only: [from: 2]

  alias Ontic.Evals.Judge.Prompt
  alias Ontic.Repo

  @pass 18

  @type t :: %__MODULE__{}

  schema "eval_judge_exams" do
    field :harness, Ecto.Enum, values: [:claude, :codex]
    field :model, :string
    field :version, :string
    field :prompt, :string
    field :right, :integer
    field :missed, {:array, :string}, default: []
    timestamps(updated_at: false)
  end

  @doc "Whether an exam gives its judge a voice: 18 right."
  @spec passed?(t() | nil) :: boolean()
  def passed?(nil), do: false
  def passed?(%__MODULE__{right: right}), do: right >= @pass

  @doc "Keeps the result of an exam on today's prompt."
  @spec keep(Ontic.Evals.Judge.t(), String.t(), non_neg_integer(), [String.t()]) :: {:ok, t()}
  def keep(judge, version, right, missed) do
    {:ok,
     Repo.insert!(%__MODULE__{
       harness: judge.harness,
       model: judge.model,
       version: version,
       prompt: Prompt.id(),
       right: right,
       missed: missed
     })}
  end

  @doc "The last exam of this harness and model on today's prompt."
  @spec last(Ontic.Evals.Judge.t()) :: t() | nil
  def last(%{harness: harness, model: model}) do
    Repo.one(
      from e in __MODULE__,
        where: e.harness == ^harness and e.model == ^model and e.prompt == ^Prompt.id(),
        order_by: [desc: e.inserted_at, desc: e.id],
        limit: 1
    )
  end
end
