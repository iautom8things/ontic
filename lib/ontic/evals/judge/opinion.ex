defmodule Ontic.Evals.Judge.Opinion do
  @moduledoc """
  What one judge said about two answers (ontic.evals_judge.explains_only):
  the answer it finds better and why, or why it is silent. It names the
  model, version and prompt that judged.

  `a_trial_id` and `b_trial_id` are set when the answers came from two trials.
  `why` is the reason the judge gave when `a` stood first, so its "first"
  is `a`. `silent` is one of:

    * `:not_passed`: this model, version and prompt has not passed the known pairs
    * `:order`: its answer changed with the order
    * `:unreadable`: a reply was not in the form asked for
    * `:failed`: a run gave no answer, and `note` says why
  """
  use Ontic, :schema

  alias Ontic.Evals.Judge.{Exam, Prompt}

  @type lean :: :a | :b | :same
  @type silence :: :not_passed | :order | :unreadable | :failed
  @type t :: %__MODULE__{}

  schema "eval_opinions" do
    field :harness, Ecto.Enum, values: [:claude, :codex]
    field :model, :string
    field :version, :string
    field :prompt, :string
    field :lean, Ecto.Enum, values: [:a, :b, :same]
    field :why, :string
    field :silent, Ecto.Enum, values: [:not_passed, :order, :unreadable, :failed]
    field :note, :string
    belongs_to :a_trial, Ontic.Evals.Trial
    belongs_to :b_trial, Ontic.Evals.Trial
    timestamps(updated_at: false)
  end

  @doc "The opinion in the answers to both orders, `a` first and then `b` first."
  @spec new(Ontic.Evals.Judge.t(), Exam.t(), String.t(), [map()]) :: t()
  def new(judge, %Exam{version: version}, version, [first, _second] = answers) do
    opinion = blank(judge, version)

    case lean(answers) do
      {:ok, lean} -> %{opinion | lean: lean, why: first.said.why}
      {:error, silent} -> %{opinion | silent: silent}
    end
  end

  def new(judge, %Exam{}, version, _answers),
    do: %{blank(judge, version) | silent: :not_passed}

  @doc "The opinion of a judge that did not speak."
  @spec silent(Ontic.Evals.Judge.t(), Exam.t() | nil, silence(), String.t() | nil) :: t()
  def silent(judge, exam, why, note \\ nil),
    do: %{blank(judge, exam && exam.version) | silent: why, note: note}

  @doc "The side both answers name, or why there is none."
  @spec lean([map()]) :: {:ok, lean()} | {:error, :order | :unreadable}
  def lean([%{said: :unreadable}, _]), do: {:error, :unreadable}
  def lean([_, %{said: :unreadable}]), do: {:error, :unreadable}
  def lean([%{said: %{better: same}}, %{said: %{better: same}}]), do: {:ok, same}
  def lean([_, _]), do: {:error, :order}

  defp blank(judge, version) do
    %__MODULE__{
      harness: judge.harness,
      model: judge.model,
      version: version,
      prompt: Prompt.id()
    }
  end
end
