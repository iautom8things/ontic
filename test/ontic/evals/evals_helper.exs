defmodule Ontic.EvalsHelper do
  @moduledoc """
  A world for the evals tests: facts with their sources, served refs written
  the way `Ontic.Tools` records them, a reviewed backfill, and runs and
  answers written straight through the ledger for the grading and page
  tests. Tests using it run async: false.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Evals, Ledger, Ontology, Pending, Repo}
  alias Ontic.Backfill.Digest
  alias Ontic.Evals.{Answer, Question, Run}
  alias Ontic.Ontology.FactSource
  alias Ontic.Tools.ServedRef

  @doc "Runs `fun` in one change by the test."
  def system!(fun) do
    {:ok, {_change, result}} =
      Ledger.transact({:system, :test}, "Test fixture", fn _ -> {:ok, fun.()} end)

    result
  end

  @doc "A fact about a node on `project`, citing one Slack source per name in `sources`; returns `{fact, source_ids}`."
  def fact!(project, value, sources \\ ["S"]) do
    {:ok, node} =
      Ontology.create_node(:owner, %{
        kind: :person,
        name: "Zuri #{value}",
        project_id: project.id
      })

    {:ok, %{fact: fact}} =
      Ontology.assert(:owner, %{
        subject_id: node.id,
        predicate: "note",
        value: value,
        project_id: project.id,
        sources:
          for name <- sources do
            %{
              kind: :slack_message,
              locator: %{channel: "C07TRIAGE", ts: name},
              title: "#support-triage #{name}"
            }
          end
      })

    {fact, source_ids(fact)}
  end

  @doc "A fact's source ids, oldest first."
  def source_ids(fact) do
    Repo.all(
      from fs in FactSource,
        where: fs.fact_id == ^fact.id,
        order_by: [asc: fs.inserted_at, asc: fs.source_id],
        select: fs.source_id
    )
  end

  @doc "Records `refs` as served to `session_id` in `turn`."
  def serve!(session_id, turn, refs) do
    Repo.insert_all(ServedRef, ServedRef.entries(session_id, turn, refs, DateTime.utc_now()),
      on_conflict: :nothing,
      conflict_target: [:session_id, :turn_seq, :ref]
    )
  end

  @doc "A done backfill run whose digest Owner gave a thumbs up, so the Acceptance row is ready."
  def reviewed!(project) do
    run = Ontic.BackfillHelper.run!(project)
    {:ok, item} = Digest.consolidate(run)
    {:ok, _} = Pending.settle(:owner, item.id)
    run
  end

  @doc "Sets a question's accepted sources."
  def accept!(question, source_ids) do
    system!(fn ->
      question |> Ecto.Changeset.change(accepted_source_ids: source_ids) |> Repo.update!()
    end)
  end

  @doc "Accepts `source_ids` on every question of the project's acceptance set."
  def accept_all!(project, source_ids) do
    for q <- Evals.questions(project, :acceptance), do: accept!(q, source_ids)
  end

  @doc "The project's questions by position."
  def question(project, position, set \\ :acceptance),
    do: Enum.at(Evals.questions(project, set), position - 1)

  @doc """
  A run of the project's set on `harness`, written straight through the
  ledger. `attrs` overrides the row; `:session` is its session record.
  """
  def run!(project, harness, attrs \\ %{}) do
    set = Map.get(attrs, :set, :acceptance)
    questions = Evals.questions(project, set)

    system!(fn ->
      Repo.insert!(
        struct!(
          Run,
          Map.merge(
            %{
              project_id: project.id,
              set: set,
              harness: harness,
              model: "opus",
              profile: "work",
              question_ids: Enum.map(questions, & &1.id),
              status: :done,
              started_at: DateTime.utc_now(),
              finished_at: DateTime.utc_now()
            },
            Map.drop(attrs, [:set])
          )
        )
      )
    end)
  end

  @doc "An answer of `run` at `position`; `attrs` sets its lists and grade."
  def answer!(run, position, attrs \\ %{}) do
    system!(fn ->
      Repo.insert!(
        struct!(
          Answer,
          Map.merge(
            %{
              run_id: run.id,
              project_id: run.project_id,
              question_id: Enum.at(run.question_ids, position - 1),
              position: position,
              session_id: run.session_id || Ecto.UUID.generate(),
              turn: position
            },
            attrs
          )
        )
      )
    end)
  end

  @doc "The question an answer answers."
  def question_of(%Answer{question_id: id}), do: Repo.get!(Question, id)
end
