defmodule Ontic.Evals.Experiments do
  @moduledoc """
  The experiments of Ontic Evals (ontic.decision.evals): two sides that differ in one text, run
  in pairs and counted. Project acceptance is `Ontic.Evals` and has no part in this.

  Nothing here starts by itself. `create/1` writes the plan, `estimate/1` says what it takes, and
  `start/2` runs it. Quota never holds it back.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.Evals.{Experiment, Trial, Verdict}
  alias Ontic.Repo

  @typedoc """
  What an experiment is made from. `today` and `changed` are the two texts, `task_id` a task of
  a suite. The rest names where it runs.
  """
  @type plan :: %{
          required(:title) => String.t(),
          required(:task_id) => Ecto.UUID.t(),
          required(:main_check) => String.t(),
          required(:today) => String.t(),
          required(:changed) => String.t(),
          required(:harness) => atom(),
          required(:profile) => String.t(),
          optional(atom()) => term()
        }

  @typedoc "The most an experiment can take. Minutes and tokens are nil while no earlier run tells."
  @type estimate :: %{
          runs: pos_integer(),
          minutes: number() | nil,
          tokens: non_neg_integer() | nil
        }

  @doc "Freezes both texts and writes the plan. Equal texts are refused unless the kind is `:known_same`."
  @spec create(plan()) ::
          {:ok, Experiment.t()} | {:error, :same_text | :not_built | Ecto.Changeset.t()}
  def create(_plan), do: {:error, :not_built}

  @doc "The runs, minutes and tokens an experiment takes at most, for the page to show before a start."
  @spec estimate(Experiment.t()) :: {:ok, estimate()} | {:error, :not_built}
  def estimate(_experiment), do: {:error, :not_built}

  @doc """
  Builds both sides, compares them and starts the first trials. When more than the tested text
  differs it starts nothing and names the layers.
  """
  @spec start(Experiment.t(), String.t()) ::
          {:ok, Experiment.t()}
          | {:error, {:differs, [String.t()]} | {:needs, [String.t()]} | :not_built}
  def start(_experiment, _started_by), do: {:error, :not_built}

  @doc "Ends the running trials and keeps the finished ones."
  @spec stop(Experiment.t()) :: {:ok, Experiment.t()} | {:error, :not_built}
  def stop(_experiment), do: {:error, :not_built}

  @doc "Goes on with a paused or stopped experiment. The missing trials run, and none is resumed."
  @spec continue(Experiment.t()) :: {:ok, Experiment.t()} | {:error, :not_built}
  def continue(_experiment), do: {:error, :not_built}

  @doc "The experiments, newest first, with their task and sides. Options: `:question` and `:limit` (default 50)."
  @spec list(keyword()) :: [Experiment.t()]
  def list(opts \\ []) do
    query =
      from e in Experiment,
        order_by: [desc: e.inserted_at, desc: e.id],
        limit: ^Keyword.get(opts, :limit, 50),
        preload: [:task, :sides]

    case opts[:question] do
      nil -> Repo.all(query)
      question -> Repo.all(from e in query, where: e.question == ^question)
    end
  end

  @doc "One experiment with its task and sides, or nil."
  @spec get(Ecto.UUID.t()) :: Experiment.t() | nil
  def get(id), do: Experiment |> Repo.get(id) |> Repo.preload([:task, :sides])

  @doc "Every trial of an experiment with its side and checks, by round, pair and attempt."
  @spec trials(Ecto.UUID.t()) :: [Trial.t()]
  def trials(experiment_id) do
    Repo.all(
      from t in Trial,
        where: t.experiment_id == ^experiment_id,
        order_by: [asc: t.round, asc: t.pair, asc: t.attempt, asc: t.id],
        preload: [:side, :checks]
    )
  end

  @doc "The verdicts of an experiment, newest first, each with the counts it was made from."
  @spec verdicts(Ecto.UUID.t()) :: [Verdict.t()]
  def verdicts(experiment_id) do
    Repo.all(
      from v in Verdict,
        where: v.experiment_id == ^experiment_id,
        order_by: [desc: v.inserted_at, desc: v.id]
    )
  end

  @doc """
  Subscribes the caller to an experiment. It hears `{:experiment, id, {:trial, trial_id}}` when a
  trial changed and `{:experiment, id, {:status, status}}` when the experiment did. The status
  `:done` comes after its last verdict is written.
  """
  @spec subscribe(Ecto.UUID.t()) :: :ok | {:error, term()}
  def subscribe(id), do: Phoenix.PubSub.subscribe(Ontic.PubSub, topic(id))

  @doc "The topic of an experiment."
  @spec topic(Ecto.UUID.t()) :: String.t()
  def topic(id), do: "eval_experiment:" <> id
end
