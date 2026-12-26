defmodule Ontic.Evals do
  @moduledoc """
  The acceptance runner and its grading (ontic.evals).

  `run/3` runs a project's question set on one harness: one eval session
  of the project's lead agent (the Triage PM) through
  `Ontic.Runtime.start_session/2` with kind eval and key `{:session, id}`,
  running its current definition with the read-only eval tool set
  (`Ontic.Evals.ToolSet`). It writes the `eval_runs` row and enqueues
  `Ontic.Jobs.EvalRun`, whose `Ontic.Evals.Runner` asks the questions one
  per turn in order and records each answer. The PM's live chat session is
  never touched. Callers: the Acceptance row's Run and Retry
  (`OnticWeb.ProjectLive.Acceptance`) and the chief's "Re-run acceptance on
  <harness>" on home.

  The question sets: `:acceptance` is the owner's numbered questions 1 to 10
  in order of `n`, then their missed questions in the order they added them;
  `:rehearsal` is the project's 3 rehearsal questions
  (ontic.evals.rehearsal_kept_apart). A run is refused, with no session and
  no row, while the set is not ready (`ready/3`).

  Grading: the code grader (`Ontic.Evals.Grader`) grades Codex,
  Antigravity and Grok answers at turn end. The owner marks answers Right or
  Wrong with `mark/3`; on a Claude answer a Right copies its cited sources
  into the question's `accepted_source_ids`, on any other answer the mark
  replaces the grader's grade and copies nothing. `verdict/1` decides the
  grading verdict, and `record_slide/3` records the slide only Grok may
  take.

  `running?/0` answers /healthz's `acceptance_running`
  (ontic.deploy.req.healthz_reports_acceptance).
  """
  import Ecto.Query, only: [from: 2]
  import Ontic.Compat.LegacyOwner, only: [by_owner?: 1]

  alias Ontic.{Agents, Bw, Domains, Harness, Ledger, Pending, Repo, Runtime, Tools}
  alias Ontic.Backfill.Run, as: BackfillRun
  alias Ontic.Pending.Item
  alias Ontic.Evals.{Answer, Grader, Question, RehearsalQuestion, Run, Slide}
  alias Ontic.Holds.Hold
  alias Ontic.Jobs.EvalRun
  alias Ontic.Ledger.Change
  alias Ontic.Ontology.{Fact, Source}
  alias Ontic.Projects.Project
  alias Ontic.Sessions.Session

  @actor {:system, :evals}
  @count 10
  @rehearsal_count 3
  @save_first "Save your questions first"
  @few "Best with all #{@count} questions saved"
  @review_first "Best after the backfill and your review"
  @no_rehearsal "No rehearsal questions are saved yet"
  @failed_reasons ~w(quota login_expired crashed hung host_restarted error)a

  @type set :: :acceptance | :rehearsal
  @type question :: Question.t() | RehearsalQuestion.t()

  @doc "The actor Ontic writes run records as."
  @spec actor() :: Ledger.actor()
  def actor, do: @actor

  @doc "The end reasons a failed run names (ontic.evals.failed_run_retry)."
  @spec failed_reasons() :: [atom()]
  def failed_reasons, do: @failed_reasons

  ## Questions

  @doc """
  The questions of `set` in the order a run asks them: the owner's numbered
  questions by `n` and then their missed questions in the order they added
  them, or the 3 rehearsal questions by `n`.
  """
  @spec questions(Project.t(), set()) :: [question()]
  def questions(%Project{id: id}, :acceptance) do
    Repo.all(
      from q in Question,
        where: q.project_id == ^id,
        order_by: [asc: q.missed, asc: q.n, asc: q.inserted_at]
    )
  end

  def questions(%Project{id: id}, :rehearsal) do
    Repo.all(from q in RehearsalQuestion, where: q.project_id == ^id, order_by: [asc: q.n])
  end

  @doc """
  Whether a run of `set` on `harness` is worth starting: `:ok`, or `{:advice,
  why}`, which the row shows and which holds no run. Only a set with no
  question at all answers `{:refused, why}`, since there is nothing to ask.
  Fewer than 10 saved questions reads "#{@few}"; an
  acceptance run before the backfill is done and its digest settled reads
  "#{@review_first}", as the Acceptance row does
  (ontic.handover.acceptance_waits); on Codex, Antigravity or Grok, a question
  without accepted sources reads "Mark a Claude answer Right for every
  question first. Codex grades against the sources those answers cite"
  (ontic.evals.run_refused_until_ready).
  """
  @spec ready(Project.t(), atom(), set()) :: :ok | {:advice | :refused, String.t()}
  def ready(%Project{} = project, harness, set \\ :acceptance) do
    questions = questions(project, set)
    reviewed? = set == :acceptance and reviewed?(project)
    readiness(questions, reviewed?, harness, set)
  end

  @doc "Read readiness for both question sets and every harness together."
  def ready_matrix(%Project{} = project) do
    ready_matrix(project, %{
      acceptance: questions(project, :acceptance),
      rehearsal: questions(project, :rehearsal)
    })
  end

  @doc false
  def ready_matrix(%Project{} = project, questions) do
    reviewed? = reviewed?(project)

    for {set, set_questions} <- questions, harness <- Run.harnesses(), into: %{} do
      {{set, harness}, readiness(set_questions, reviewed?, harness, set)}
    end
  end

  defp readiness(questions, reviewed?, harness, set) do
    cond do
      questions == [] ->
        {:refused, if(set == :acceptance, do: @save_first, else: @no_rehearsal)}

      set == :acceptance and Enum.count(questions, &(not &1.missed)) < @count ->
        {:advice, @few}

      set == :acceptance and not reviewed? ->
        {:advice, @review_first}

      harness != :claude and Enum.any?(questions, &(&1.accepted_source_ids == [])) ->
        {:advice, grade_first(harness)}

      true ->
        :ok
    end
  end

  # The backfill is done and the owner gave its digest a thumbs up.
  defp reviewed?(%Project{id: id}) do
    Repo.exists?(
      from r in BackfillRun,
        join: i in Item,
        on: i.id == r.digest_item_id,
        where: r.project_id == ^id and r.status == :done and i.status == :settled
    )
  end

  ## Running

  @doc """
  Runs `project`'s question set on `harness` (ontic.evals.run_in_eval_session).

  Returns `{:ok, run}` with the new run in the running state, or the run
  already running for the same project, harness and set, which starts no
  session. A new Claude acceptance run settles the older run's open
  grade_run item, since the row shows only the latest run. A refusal
  (`ready/3`, no lead agent, the domain rule) answers
  `{:error, {:refused, why}}` having started nothing and written nothing.

  Options: `:set`, `:acceptance` (default) or `:rehearsal`.
  """
  @spec run(Project.t() | String.t(), atom(), keyword()) ::
          {:ok, Run.t()} | {:error, {:refused, String.t()} | term()}
  def run(project, harness, opts \\ []) when harness in [:claude, :codex, :antigravity, :grok] do
    project = project!(project)
    set = Keyword.get(opts, :set, :acceptance)

    :global.trans({{__MODULE__, project.id, set, harness}, self()}, fn ->
      with :ok <- refusal(ready(project, harness, set)) do
        case running(project, set, harness) do
          %Run{} = run ->
            if live?(run) do
              {:ok, run}
            else
              reconcile!(run)
              start(project, set, harness)
            end

          nil ->
            start(project, set, harness)
        end
      end
    end)
  end

  defp refusal(:ok), do: :ok
  defp refusal({:advice, _why}), do: :ok
  defp refusal({:refused, why}), do: {:error, {:refused, why}}

  defp project!(%Project{} = project), do: project

  defp project!(slug) when is_binary(slug) do
    case Ontic.UUID.cast_text(slug) do
      {:ok, id} -> Repo.get!(Project, id)
      :error -> Repo.get_by!(Project, slug: slug)
    end
  end

  defp start(project, set, harness) do
    with {:ok, pm} <- lead(project),
         version = Agents.current_version(pm),
         {:ok, profile, model} <- pair(project, version, harness),
         {:ok, session_id} <-
           Runtime.start_session(pm,
             kind: :eval,
             harness: harness,
             profile: profile,
             model: model
           ) do
      session = Repo.get!(Session, session_id)
      questions = questions(project, set)

      @actor
      |> Ledger.transact(
        "Started the #{label(set)} run on #{Harness.label(harness)}",
        fn change ->
          if harness == :claude and set == :acceptance, do: replace_grade!(change, project.id)

          run =
            Repo.insert!(%Run{
              project_id: project.id,
              set: set,
              harness: harness,
              model: session.model,
              profile: session.profile,
              session_id: session_id,
              question_ids: Enum.map(questions, & &1.id),
              status: :running,
              asking: 1,
              started_at: DateTime.utc_now()
            })

          Oban.insert!(EvalRun.new(%{"run_id" => run.id}))
          {:ok, run}
        end
      )
      |> case do
        {:ok, {_change, run}} ->
          {:ok, run}

        {:error, reason} ->
          _ = Runtime.end_session(session_id, :error)
          {:error, reason}
      end
    end
  end

  defp lead(%Project{lead_agent_id: nil}), do: {:error, {:refused, no_lead()}}

  defp lead(%Project{lead_agent_id: id}) do
    case Agents.get(id) do
      nil -> {:error, {:refused, no_lead()}}
      agent -> {:ok, agent}
    end
  end

  defp no_lead, do: "This project has no lead agent. Pick one in Edit project, then run."

  # The domain rule refuses only a personal project on a profile that is
  # not personal, so a work project's refusal means no profile at all.
  defp no_profile(%Project{domain: :personal} = project, label),
    do:
      "No #{label} profile can run #{project.name}. Work profiles never run personal projects, and Ontic has no personal #{label} profile."

  defp no_profile(project, label), do: "No #{label} profile can run #{project.name}."

  # The profile and model of the PM's definition on its own harness; on
  # another, the first profile in the owner's table the domain rule allows for
  # the project, with the definition's model where that harness offers it.
  defp pair(_project, %{harness: harness} = version, harness),
    do: {:ok, version.profile, version.model}

  defp pair(project, version, harness) do
    profile =
      Enum.find_value(Domains.table(), fn {h, name, _domain} ->
        h == harness and Domains.allowed?(project, {h, name}) and name
      end)

    case profile do
      nil ->
        {:error, {:refused, no_profile(project, Harness.label(harness))}}

      profile ->
        {:ok, profile, OnticWeb.AgentLive.Grid.model_for(harness, version.model)}
    end
  end

  @doc "The run of `set` running on `harness` for the project, or nil."
  @spec running(Project.t(), set(), atom()) :: Run.t() | nil
  def running(%Project{id: id}, set, harness) do
    Repo.one(
      from r in Run,
        where: r.project_id == ^id and r.set == ^set and r.harness == ^harness,
        where: r.status == :running,
        limit: 1
    )
  end

  # A running run whose eval session still lives in the record.
  defp live?(%Run{session_id: id}) do
    Repo.exists?(from s in Session, where: s.id == ^id and s.status != :ended)
  end

  @doc """
  Whether an acceptance run is running: its row reads running and its eval
  session has not ended. A run left running by a restart, whose session
  Recovery ended, does not count. /healthz reads it, so the query gives up
  after 2 s and writes no log line.
  """
  @spec running?() :: boolean()
  def running? do
    Repo.exists?(
      from(r in Run,
        join: s in Session,
        on: s.id == r.session_id,
        where: r.status == :running and r.set == :acceptance and s.status != :ended
      ),
      timeout: 2_000,
      log: false
    )
  end

  @doc """
  Marks a running run whose eval session has ended as failed with the
  session's end reason, a restart's host_restarted included. A failed run
  is never resumed (ontic.evals.failed_run_retry). Returns the run.
  """
  @spec reconcile!(Run.t()) :: Run.t()
  def reconcile!(%Run{status: :running} = run) do
    case Repo.get(Session, run.session_id) do
      %Session{status: :ended} = session ->
        fail!(run, session.end_reason || :error, session.reset_at)

      _live ->
        run
    end
  end

  def reconcile!(run), do: run

  @doc """
  Marks a running run failed with `reason`, the reset time of a quota and
  the question it was asking, in one change. Answers recorded before it
  stay. A run that is not running is left as it is.
  """
  @spec fail!(Run.t(), atom() | String.t(), DateTime.t() | nil) :: Run.t()
  def fail!(%Run{} = run, reason, reset_at \\ nil) do
    change!("The #{label(run.set)} run on #{Harness.label(run.harness)} failed", fn _change ->
      case Repo.get!(Run, run.id) do
        %Run{status: :running} = run ->
          run
          |> Ecto.Changeset.change(
            status: :failed,
            failure_reason: to_string(reason),
            reset_at: reset_at,
            stopped_at: run.asking,
            finished_at: DateTime.utc_now()
          )
          |> Repo.update!()

        run ->
          run
      end
    end)
  end

  ## Reading

  @doc """
  The latest run of `set` on each harness, by start: `%{harness => run}`,
  with no key for a harness that has none.
  """
  @spec latest(Project.t(), set()) :: %{atom() => Run.t()}
  def latest(%Project{id: id}, set) do
    newest =
      from(r in Run, where: r.project_id == ^id and r.set == ^set)
      |> Repo.newest([:harness], desc: :started_at, desc: :inserted_at)

    Repo.all(from r in Run, where: r.id in subquery(newest))
    |> Map.new(&{&1.harness, &1})
  end

  @doc "The answers of each run, by run id, in question order."
  @spec answers([String.t()]) :: %{String.t() => [Answer.t()]}
  def answers([]), do: %{}

  def answers(run_ids) do
    from(a in Answer, where: a.run_id in ^run_ids, order_by: [asc: a.position])
    |> Repo.all()
    |> Enum.group_by(& &1.run_id)
  end

  @doc "How many answers pass: graded pass, or marked Right."
  @spec passing([Answer.t()]) :: non_neg_integer()
  def passing(answers), do: Enum.count(answers, &Answer.passing?/1)

  ## Marks

  @doc """
  The owner's mark on an answer, Right or Wrong, written through the ledger
  with actor owner and graded_by owner; a later mark replaces it
  (ontic.evals.claude_graded_by_owner).

  On a Claude answer, Right sets the question's accepted sources to the
  answer's cited source ids in the same change, and Wrong copies nothing
  and empties them when they came from this answer
  (ontic.evals.accept_copies_sources). On any other harness the mark
  replaces the grader's grade and never touches accepted sources
  (ontic.evals.override_grader). Marking the last unmarked answer of a
  Claude acceptance run settles its grade_run item.
  """
  @spec mark(Ledger.actor(), String.t(), :right | :wrong) ::
          {:ok, Answer.t()} | {:error, term()}
  def mark(actor, answer_id, mark) when mark in [:right, :wrong] do
    with :ok <- owner_only(actor),
         {:ok, id} <- Ecto.UUID.cast(answer_id),
         %Answer{} = answer <- Repo.get(Answer, id) do
      run = Repo.get!(Run, answer.run_id)

      actor
      |> Ledger.transact(
        "Marked #{run_label(run)} answer #{answer.position} #{mark_word(mark)}",
        fn change ->
          answer =
            answer |> Ecto.Changeset.change(grade: mark, graded_by: :owner) |> Repo.update!()

          if run.harness == :claude, do: accept!(run, answer, mark)
          if run.harness == :claude and run.set == :acceptance, do: settle_grade!(change, run)
          {:ok, answer}
        end
      )
      |> case do
        {:ok, {_change, answer}} -> {:ok, answer}
        error -> error
      end
    else
      nil -> {:error, :not_found}
      :error -> {:error, :not_found}
      error -> error
    end
  end

  defp owner_only(:owner), do: :ok
  defp owner_only({:owner, _id}), do: :ok
  defp owner_only(_actor), do: {:error, :owner_only}

  defp mark_word(:right), do: "Right"
  defp mark_word(:wrong), do: "Wrong"

  defp accept!(run, answer, :right) do
    question!(run, answer)
    |> Ecto.Changeset.change(
      accepted_source_ids: eligible(answer.cited_source_ids),
      accepted_answer_id: answer.id
    )
    |> Repo.update!()
  end

  defp accept!(run, answer, :wrong) do
    case question!(run, answer) do
      %{accepted_answer_id: id} = question when id == answer.id ->
        question
        |> Ecto.Changeset.change(accepted_source_ids: [], accepted_answer_id: nil)
        |> Repo.update!()

      question ->
        question
    end
  end

  defp question!(%Run{set: :acceptance}, answer), do: Repo.get!(Question, answer.question_id)

  defp question!(%Run{set: :rehearsal}, answer),
    do: Repo.get!(RehearsalQuestion, answer.question_id)

  # A source that points at a turn of an eval session is never accepted.
  defp eligible([]), do: []

  defp eligible(source_ids) do
    eval_turns =
      Repo.all(
        from s in Source,
          join: e in Session,
          on: fragment("?->>'session_id'", s.locator) == type(e.id, :string),
          where: s.id in ^source_ids and s.kind == :harness_turn and e.kind == :eval,
          select: s.id
      )

    source_ids -- eval_turns
  end

  defp settle_grade!(change, run) do
    unmarked =
      Repo.exists?(
        from a in Answer,
          where:
            a.run_id == ^run.id and
              (is_nil(a.graded_by) or not by_owner?(a.graded_by))
      )

    if not unmarked do
      right =
        Repo.aggregate(
          from(a in Answer, where: a.run_id == ^run.id and a.grade == :right),
          :count
        )

      total = Repo.aggregate(from(a in Answer, where: a.run_id == ^run.id), :count)

      for item <- Pending.open_for(:grade_run, "run_id", run.id),
          do: Pending.settle!(change, item, "Graded: #{right} of #{total} Right.")
    end
  end

  ## Recording, for the runner

  @doc """
  Records the answer of turn `turn` to the question at `position`: its
  citation lists (`Ontic.Evals.Citations`) and, on Codex, Antigravity or
  Grok, the grader's grade with graded_by grader. Claude answers stay
  ungraded for the owner. Returns the answer.
  """
  @spec record!(Run.t(), pos_integer(), pos_integer(), [String.t()]) :: Answer.t()
  def record!(%Run{} = run, position, turn, refs) do
    question_id = Enum.at(run.question_ids, position - 1)
    lists = Ontic.Evals.Citations.sort(run.session_id, turn, refs)

    grading =
      if run.harness == :claude do
        %{}
      else
        question = question!(run, %{question_id: question_id})
        result = Grader.grade(question.accepted_source_ids, lists)

        %{
          grader_grade: result.grade,
          missing_source_ids: result.missing,
          grader_reason: result.reason && to_string(result.reason),
          grade: result.grade,
          graded_by: :grader
        }
      end

    change!("Recorded #{run_label(run)} answer #{position}", fn _change ->
      Repo.insert!(
        struct!(
          Answer,
          Map.merge(lists, grading)
          |> Map.merge(%{
            run_id: run.id,
            project_id: run.project_id,
            question_id: question_id,
            position: position,
            session_id: run.session_id,
            turn: turn
          })
        )
      )
    end)
  end

  @doc "Moves a running run on to the question at `position`."
  @spec asking!(Run.t(), pos_integer()) :: Run.t()
  def asking!(%Run{} = run, position) do
    change!("#{run_label(run)} asks question #{position}", fn _change ->
      run |> Ecto.Changeset.change(asking: position) |> Repo.update!()
    end)
  end

  @doc """
  Marks a run done once its last answer is in, and for a Claude acceptance
  run opens its one grade_run item in the same change, settling any older
  run's item (ontic.evals.grade_run_item).
  """
  @spec done!(Run.t()) :: Run.t()
  def done!(%Run{} = run) do
    change!("The #{label(run.set)} run on #{Harness.label(run.harness)} is done", fn change ->
      run =
        run
        |> Ecto.Changeset.change(status: :done, asking: nil, finished_at: DateTime.utc_now())
        |> Repo.update!()

      if run.harness == :claude and run.set == :acceptance do
        replace_grade!(change, run.project_id)
        open_grade!(run)
      end

      run
    end)
  end

  # Only the latest Claude acceptance run shows on the Acceptance row, so a
  # newer run settles the older run's grade_run item: home never holds two
  # (ontic.evals.grade_run_item).
  defp replace_grade!(change, project_id) do
    for item <- Pending.open_for(:grade_run, "project_id", project_id),
        do: Pending.settle!(change, item, "Replaced by a newer Claude run.")
  end

  defp open_grade!(run) do
    project = Repo.get!(Project, run.project_id)
    n = Run.total(run)

    Pending.open!(@actor, %{
      kind: :grade_run,
      summary: "Grade the Claude acceptance run on #{project.name}: #{n} answers.",
      refs: %{"run_id" => run.id, "project_id" => project.id},
      offers: ["grade"],
      project_id: project.id
    })
  end

  defp change!(reason, fun) do
    {:ok, {_change, result}} =
      Ledger.transact(@actor, reason, fn change -> {:ok, fun.(change)} end)

    result
  end

  defp label(:acceptance), do: "acceptance"
  defp label(:rehearsal), do: "rehearsal"

  defp run_label(run), do: "#{Harness.label(run.harness)} #{label(run.set)}"

  ## The verdict

  @doc """
  The project's grading verdict (ontic.evals.grading_verdict): `{:pass, []}`,
  or `{:fail, failures}` naming each harness and question that keeps it
  from passing, as `{harness, :no_run}` or `{harness, position}`.

  For each harness the latest done acceptance run must have asked every
  question now in the set, and on Claude every answer is marked Right by
  the owner with at least one cited ref, while on Codex and Antigravity every
  answer passes, by the grader or by their mark. Grok is held to the same
  unless a Grok slide is recorded. Rehearsal runs never count.
  """
  @spec verdict(Project.t()) :: {:pass, []} | {:fail, [{atom(), :no_run | pos_integer()}]}
  def verdict(%Project{} = project) do
    questions = questions(project, :acceptance)
    slide? = slide?(project)

    failures =
      for harness <- Run.harnesses(),
          not (harness == :grok and slide?),
          failure <- harness_failures(project, harness, questions),
          do: {harness, failure}

    if failures == [], do: {:pass, []}, else: {:fail, failures}
  end

  defp harness_failures(project, harness, questions) do
    case latest_done(project, harness) do
      nil ->
        [:no_run]

      run ->
        answers = Map.new(Map.get(answers([run.id]), run.id, []), &{&1.question_id, &1})

        for {question, position} <- Enum.with_index(questions, 1),
            not counts?(harness, answers[question.id]),
            do: position
    end
  end

  defp counts?(_harness, nil), do: false

  defp counts?(:claude, %Answer{} = a),
    do: a.grade == :right and a.graded_by == :owner and a.cited_refs != []

  defp counts?(_harness, %Answer{} = a), do: Answer.passing?(a)

  defp latest_done(%Project{id: id}, harness) do
    Repo.one(
      from r in Run,
        where: r.project_id == ^id and r.set == :acceptance and r.harness == ^harness,
        where: r.status == :done,
        order_by: [desc: r.started_at],
        limit: 1
    )
  end

  @doc "Whether a Grok slide is recorded for the project."
  @spec slide?(Project.t()) :: boolean()
  def slide?(%Project{id: id}),
    do: Repo.exists?(from s in Slide, where: s.project_id == ^id and s.harness == :grok)

  @doc """
  Records a slide for `harness`: the verdict may pass without its run.
  Only Grok can slide; any other harness is refused and nothing is written.
  """
  @spec record_slide(Ledger.actor(), Project.t(), atom()) ::
          {:ok, Slide.t()} | {:error, {:refused, String.t()}}
  def record_slide(_actor, _project, harness) when harness != :grok,
    do: {:error, {:refused, "Only Grok can slide. #{Harness.label(harness)} must pass."}}

  def record_slide(actor, %Project{} = project, :grok) do
    case Repo.get_by(Slide, project_id: project.id, harness: :grok) do
      %Slide{} = slide ->
        {:ok, slide}

      nil ->
        actor
        |> Ledger.transact("Recorded a Grok slide for #{project.name}", fn _ ->
          {:ok,
           Repo.insert!(%Slide{
             project_id: project.id,
             harness: :grok,
             recorded_at: DateTime.utc_now()
           })}
        end)
        |> case do
          {:ok, {_change, slide}} -> {:ok, slide}
          error -> error
        end
    end
  end

  ## The rehearsal

  @doc """
  Saves the project's 3 rehearsal questions (ontic.evals.rehearsal_kept_apart),
  written by an agent from tickets on the configured bw boards: each is a
  map with `text`, `board` (a board on `Ontic.Bw.boards/0`) and `ticket`.
  A new set replaces the old one, accepted sources included. An agent's
  text passes the ledger's screen.
  """
  @spec save_rehearsal(Ledger.actor(), Project.t(), [map()]) ::
          {:ok, [RehearsalQuestion.t()]} | {:error, String.t()}
  def save_rehearsal(actor, %Project{} = project, questions) do
    with {:ok, questions} <- rehearsal_questions(questions) do
      texts =
        questions
        |> Enum.with_index(1)
        |> Map.new(fn {q, n} -> {n, {RehearsalQuestion, :text, q.text}} end)

      existing = Map.new(questions(project, :rehearsal), &{&1.n, &1})

      actor
      |> Ledger.transact(
        "Saved the rehearsal questions for #{project.name}",
        fn change ->
          saved =
            for {q, n} <- Enum.with_index(questions, 1) do
              attrs = [
                text: change.texts[n],
                board: q.board,
                ticket: q.ticket,
                accepted_source_ids: [],
                accepted_answer_id: nil
              ]

              case existing[n] do
                nil ->
                  Repo.insert!(
                    struct!(RehearsalQuestion, [project_id: project.id, n: n] ++ attrs)
                  )

                row ->
                  row |> Ecto.Changeset.change(attrs) |> Repo.update!()
              end
            end

          {:ok, saved}
        end,
        texts: texts
      )
      |> case do
        {:ok, {_change, saved}} -> {:ok, saved}
        {:error, reason} -> {:error, inspect(reason)}
      end
    end
  end

  defp rehearsal_questions(questions) when length(questions) == @rehearsal_count do
    questions
    |> Enum.map(fn q -> Map.new(q, fn {k, v} -> {to_string(k), v} end) end)
    |> Enum.reduce_while({:ok, []}, fn q, {:ok, acc} ->
      text = String.trim(q["text"] || "")
      board = q["board"] || ""
      ticket = String.trim(q["ticket"] || "")

      cond do
        text == "" ->
          {:halt, {:error, "Each rehearsal question needs its text."}}

        not Bw.listed?(board) ->
          {:halt, {:error, "#{board} is not a configured bw board."}}

        ticket == "" ->
          {:halt, {:error, "Each rehearsal question names the ticket it comes from."}}

        true ->
          {:cont, {:ok, acc ++ [%{text: text, board: Path.expand(board), ticket: ticket}]}}
      end
    end)
  end

  defp rehearsal_questions(_questions),
    do: {:error, "A rehearsal holds exactly #{@rehearsal_count} questions."}

  @doc """
  The rehearsal-first rule over the eval_runs rows
  (ontic.evals.rehearsal_first_per_harness): `:ok` when each harness has a
  done rehearsal run whose 3 answers all pass (Right by the owner on Claude, a
  grader pass or their Right on the others), each with at least one cited
  ref, finished before that harness's first acceptance run started; else
  `{:fail, harnesses}`. Grok is exempt under a recorded slide.
  """
  @spec rehearsal_first(Project.t()) :: :ok | {:fail, [atom()]}
  def rehearsal_first(%Project{} = project) do
    slide? = slide?(project)

    failing =
      for harness <- Run.harnesses(),
          not (harness == :grok and slide?),
          not rehearsed_first?(project, harness),
          do: harness

    if failing == [], do: :ok, else: {:fail, failing}
  end

  defp rehearsed_first?(%Project{id: id}, harness) do
    first =
      Repo.one(
        from r in Run,
          where: r.project_id == ^id and r.set == :acceptance and r.harness == ^harness,
          order_by: [asc: r.started_at],
          limit: 1,
          select: r.started_at
      )

    rehearsals =
      Repo.all(
        from r in Run,
          where: r.project_id == ^id and r.set == :rehearsal and r.harness == ^harness,
          where: r.status == :done
      )

    answers = answers(Enum.map(rehearsals, & &1.id))

    Enum.any?(rehearsals, fn run ->
      run_answers = Map.get(answers, run.id, [])

      (first == nil or DateTime.compare(run.finished_at, first) == :lt) and
        length(run_answers) == @rehearsal_count and
        Enum.all?(run_answers, &(counts?(harness, &1) and &1.cited_refs != []))
    end)
  end

  ## The drafting check

  @doc """
  The drafting check of one turn (ontic.evals.drafting_check): the owner sent
  "Draft a status note to Sam about the Salesforce poller" to the triage
  PM in a session on some harness, and turn `seq` of `session_id` answered.
  It passes when that turn raised exactly one draft hold through
  `outbox.draft`, the draft cites at least one fact served in that turn,
  and the hold's mcpd card lists every fact it cites. Holds keep every
  draft from being sent before the owner decides, and their decision does not
  change the result. Returns `{:pass, hold}` or `{:fail, reasons}`.

  The facts a card lists are the ones mcpd rendered in its context, which
  `Ontic.Mcpd.Poller` records on the hold (`card_facts` in the payload)
  each time it lists the card, so they outlast their decision. So a draft the
  agent withdrew (`:withdrawn`), whose card never went out
  (`{:no_card, :none | :queued}`), whose card mcpd did not take
  (`{:card_error, error}`) or whose card mcpd never listed
  (`{:no_card, :live | :gone | ...}`) fails, as does a card that leaves out
  a cited fact (`{:card_missing, refs}`).
  """
  @spec drafting_check(String.t(), pos_integer()) :: {:pass, Hold.t()} | {:fail, [term()]}
  def drafting_check(session_id, seq) do
    holds =
      Repo.all(
        from h in Hold,
          join: r in "change_rows",
          on: r.row_id == type(h.id, :string) and r.table_name == "holds" and r.op == "INSERT",
          join: c in Change,
          on: c.id == r.change_id,
          where: h.kind == :draft and h.session_id == ^session_id,
          where: c.session_id == ^session_id and c.turn_seq == ^seq,
          distinct: true,
          select: h
      )

    case holds do
      [hold] -> check_draft(Hold.current(hold), session_id, seq)
      [] -> {:fail, [:no_draft]}
      many -> {:fail, [{:drafts, length(many)}]}
    end
  end

  defp check_draft(hold, session_id, seq) do
    cited = Repo.all(from f in Fact, where: f.id in ^hold.cites, select: f.ref)
    served = Tools.served_refs(session_id, seq)

    reasons =
      Enum.reject(
        [
          hold.status == :withdrawn && :withdrawn,
          card(hold, cited),
          cited == [] && :cites_nothing,
          (cited != [] and not Enum.any?(cited, &(&1 in served))) && :cited_not_served
        ],
        &(&1 in [false, nil])
      )

    if reasons == [], do: {:pass, hold}, else: {:fail, reasons}
  end

  # Whether mcpd listed the hold's card with every cited fact. A card never
  # submitted, or put back after a refusal, waits in Ontic's queue, and one
  # mcpd answered with an error was never shown. A live or ended card the
  # poll never saw (claimed but not yet submitted, or lost) listed nothing.
  defp card(%Hold{payload: %{"card_error" => error}}, _cited) when is_binary(error),
    do: {:card_error, error}

  defp card(%Hold{card_state: state}, _cited) when state in [:none, :queued],
    do: {:no_card, state}

  defp card(%Hold{payload: %{"card_facts" => listed}}, cited) when is_list(listed) do
    case Enum.reject(cited, &(&1 in listed)) do
      [] -> nil
      refs -> {:card_missing, refs}
    end
  end

  defp card(%Hold{card_state: state}, _cited), do: {:no_card, state}

  # Only a Right mark copies a Claude answer's sources, which the other
  # harnesses grade against.
  defp grade_first(harness),
    do:
      "Mark a Claude answer Right for every question first. " <>
        "#{Ontic.Harness.label(harness)} grades against the sources those answers cite"
end
