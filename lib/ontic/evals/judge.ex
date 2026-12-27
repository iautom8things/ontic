defmodule Ontic.Evals.Judge do
  @moduledoc """
  A model that explains how two answers differ (ontic.evals_judge). It never
  decides: what it says is an `Ontic.Evals.Judge.Opinion`, for a person to
  read, and nothing that counts runs, gives a verdict or opens a card takes one.

    * A judge speaks only after `examine/1`: 18 of the 20 known pairs right,
      each in both orders. The result holds for one model, its exact version
      and one prompt (`Ontic.Evals.Judge.Exam`).
    * `explain/2` shows every judge the question and both answers, never
      whose they are, once in each order. An answer that changes with the
      order is no opinion.
    * Every judge keeps its own opinion. `split?/1` says whether they differ.

  A judge runs through `Ontic.House.Runner` with its tools off. A council
  member has tools and knows its parent, so it could look up which side is
  which. The caller picks the logins, and with them who may read the answers.
  """
  alias Ontic.Evals.Judge.{Exam, Opinion, Prompt}
  alias Ontic.House.Runner

  @at_once 4
  @timeout to_timeout(minute: 5)

  @type t :: %{harness: :claude | :codex, model: String.t(), profile: String.t()}
  @type question :: %{question: String.t(), a: String.t(), b: String.t()}

  @doc """
  Asks `judge` every known pair in both orders and keeps the result, passed
  or not (`Exam.passed?/1`). When a run does not end in an answer, for a
  quota or a sign-in, that says nothing about the judge: `{:error, why}`,
  and nothing is kept.
  """
  @spec examine(t()) :: {:ok, Exam.t()} | {:error, String.t()}
  def examine(judge) do
    pairs = Prompt.pairs()

    asked =
      for pair <- pairs, order <- [:ab, :ba] do
        {%{question: pair.question, a: pair.better, b: pair.worse}, order}
      end

    with {:ok, answers} <- ask_all(judge, asked),
         {:ok, version} <- one_version(answers) do
      missed =
        for {pair, both} <- Enum.zip(pairs, Enum.chunk_every(answers, 2)),
            Opinion.lean(both) != {:ok, :a},
            do: pair.name

      Exam.keep(judge, version, length(pairs) - length(missed), missed)
    end
  end

  @doc "Whether the last exam of `judge` on today's prompt was passed."
  @spec passed?(t()) :: boolean()
  def passed?(judge), do: judge |> Exam.last() |> Exam.passed?()

  @doc """
  What each of `judges` says about the two answers, in the order given. One
  that may not speak or has no opinion is in the list too, with why it is
  silent. A judge that has not passed is not asked.
  """
  @spec explain([t()], question()) :: [Opinion.t()]
  def explain(judges, %{question: _, a: _, b: _} = question),
    do: Enum.map(judges, &opinion(&1, question))

  @doc "Whether two judges that have an opinion hold different ones."
  @spec split?([Opinion.t()]) :: boolean()
  def split?(opinions) do
    leans = for %Opinion{lean: lean} when lean != nil <- opinions, uniq: true, do: lean
    length(leans) > 1
  end

  defp opinion(judge, question) do
    exam = Exam.last(judge)

    if Exam.passed?(exam) do
      with {:ok, answers} <- ask_all(judge, [{question, :ab}, {question, :ba}]),
           {:ok, version} <- one_version(answers) do
        Opinion.new(judge, exam, version, answers)
      else
        {:error, why} -> Opinion.silent(judge, exam, :failed, why)
      end
    else
      Opinion.silent(judge, exam, :not_passed)
    end
  end

  # The answers in the order asked, or the first error.
  defp ask_all(judge, asked) do
    asked
    |> Task.async_stream(&ask(judge, &1), max_concurrency: @at_once, timeout: :infinity)
    |> Enum.reduce_while([], fn
      {:ok, {:ok, answer}}, answers -> {:cont, [answer | answers]}
      {:ok, {:error, why}}, _answers -> {:halt, {:error, why}}
    end)
    |> case do
      {:error, why} -> {:error, why}
      answers -> {:ok, Enum.reverse(answers)}
    end
  end

  defp ask(judge, {question, order}) do
    pick =
      judge
      |> Map.take([:harness, :model, :profile])
      |> Map.merge(%{restricted: true, timeout: @timeout})

    with {:ok, %{text: text} = answer} <-
           run(pick, Prompt.system(), Prompt.input(question, order)) do
      {:ok, %{said: Prompt.read(text, order), version: answer[:model] || judge.model}}
    end
  end

  defp run(pick, system, input) do
    case Ontic.Env.get(__MODULE__, [])[:runner] || Runner do
      fun when is_function(fun, 3) -> fun.(pick, system, input)
      module -> module.run(pick, system, input)
    end
  end

  defp one_version(answers) do
    case Enum.uniq_by(answers, & &1.version) do
      [%{version: version}] -> {:ok, version}
      _ -> {:error, "The model changed its version between two answers."}
    end
  end
end
