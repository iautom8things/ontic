Code.require_file("../backfill/backfill_helper.exs", __DIR__)
Code.require_file("evals_helper.exs", __DIR__)

defmodule Ontic.Evals.RunnerTest do
  # Evals.run/3 and the runner on the fake harness (ontic.evals): one eval
  # session per run through Runtime.start_session/2, the questions one turn
  # at a time, answers recorded with their citations, and every way a run
  # fails. The runner runs in the test process, as its Oban job would.
  use Ontic.RuntimeCase, async: true

  @moduletag :evals

  import Ontic.EvalsHelper

  alias Ontic.{Evals, FakeHarness, Handover, Pending, Repo, Runtime}
  alias Ontic.Evals.{Answer, Run, Runner}
  alias Ontic.Jobs.EvalRun
  alias Ontic.Runtime.Recovery
  alias Ontic.Sessions.{Session, Turn}

  use Oban.Testing, repo: Ontic.Repo

  setup do
    %{seeded: Ontic.BackfillHelper.fresh_project!(keep_paths: true)}
  end

  # Each question tells the fake harness how to answer: its "!" lines are
  # directives. Question n answers with the given reply, so the prompts
  # carry the question text and the answers carry their markers. The
  # backfill is done and reviewed, so acceptance may run.
  defp questions!(project, replies \\ %{}, extra \\ %{}) do
    texts =
      for n <- 1..10, into: %{} do
        text = Map.get(extra, n, "Question #{n} about the poller?")
        {n, text <> "\n!reply " <> Map.get(replies, n, "Answer #{n}.")}
      end

    {:ok, _} = Handover.save_questions(:owner, project, texts)
    reviewed!(project)
    :ok
  end

  defp eval_sessions, do: Repo.all(from s in Session, where: s.kind == :eval)

  defp prompts(log, session_id),
    do: for(p <- FakeHarness.prompts(log), p["session"] == session_id, do: p["text"])

  defp ended(id) do
    assert eventually(fn -> match?(%Session{status: :ended}, Repo.get(Session, id)) end)
    Repo.get(Session, id)
  end

  describe "a run" do
    @tag spec: "ontic.evals.run_in_eval_session"
    @tag spec: "ontic.evals.scn.asks_in_order"
    @tag spec: "ontic.evals.scn.second_call_returns_running"
    @tag spec: "ontic.evals.claude_graded_by_owner"
    @tag spec: "ontic.evals.scn.claude_answers_wait_for_him"
    @tag spec: "ontic.evals.grade_run_item"
    @tag spec: "ontic.evals.scn.grade_item_on_home"
    @tag spec: "ontic.handover.questions_hidden_until_acceptance"
    @tag spec: "ontic.handover.scn.eval_session_gets_questions"
    @tag spec: "ontic.handover.step_items_on_home"
    test "asks the questions in order in its own eval session, dedupes concurrent start, and isolates PM chat",
         %{seeded: s, log: log} do
      questions!(s.triage, %{}, %{3 => "What did CANARY-EVAL decide about the poller interval?"})
      chat = start!(s.pm, kind: :chat)
      await_event(chat, {:session_started, _})

      {:ok, run} = Evals.run(s.triage, :claude)
      assert_enqueued(worker: EvalRun, args: %{"run_id" => run.id})
      assert %Run{status: :running, asking: 1, harness: :claude, profile: "work"} = run

      # A second call while running returns the same run and starts nothing.
      assert {:ok, same} = Evals.run(s.triage.slug, :claude)
      assert same.id == run.id
      assert count(Run) == 1

      [eval] = eval_sessions()
      assert eval.id == run.session_id and eval.id != chat
      assert eval.agent_id == s.pm.id and eval.harness == :claude

      :ok = Runner.perform(run.id)

      # It runs free, so it holds none of Claude's own tools.
      start = Enum.find(FakeHarness.starts(log), &(&1["session"] == eval.id))
      assert ["--tools", ""] in Enum.chunk_every(start["argv"], 2, 1, :discard)

      prompts = prompts(log, eval.id)
      assert length(prompts) == 10

      for {prompt, n} <- Enum.with_index(prompts, 1) do
        expected = if n == 3, do: "CANARY-EVAL", else: "Question #{n} about the poller?"
        assert prompt =~ expected
        # Only refs served in the answering turn count, so each prompt asks for fresh reads.
        assert prompt =~ "A ref no tool returned in this turn does not count as a citation."
      end

      turns = Repo.all(from t in Turn, where: t.session_id == ^eval.id, order_by: t.seq)
      assert length(turns) == 10

      for [a, b] <- Enum.chunk_every(turns, 2, 1, :discard),
          do: assert(DateTime.compare(b.started_at, a.ended_at) != :lt)

      run = Repo.reload!(run)
      assert run.status == :done and run.asking == nil
      assert ended(eval.id).end_reason == :finished

      # The PM's chat session keeps its id and took no prompt.
      assert Runtime.lookup({:chat, s.pm.id}) == chat
      assert prompts(log, chat) == []

      refute Enum.any?(
               FakeHarness.prompts(log),
               &(&1["session"] != eval.id and &1["text"] =~ "CANARY-EVAL")
             )

      # Claude's answers wait for the owner, and one grade_run item says so.
      answers = Repo.all(from a in Answer, where: a.run_id == ^run.id, order_by: a.position)
      assert Enum.map(answers, & &1.position) == Enum.to_list(1..10)
      assert Enum.all?(answers, &(is_nil(&1.grade) and is_nil(&1.graded_by)))

      assert [item] = Pending.open_for(:grade_run, "run_id", run.id)
      assert item.offers == ["grade"] and item.project_id == s.triage.id
      refute item.summary =~ "CANARY-EVAL"
    end
  end

  describe "refusals" do
    @tag spec: "ontic.evals.run_refused_until_ready"
    @tag spec: "ontic.evals.chief_rerun"
    @tag spec: "ontic.handover.acceptance_waits"
    @tag spec: "ontic.evals.scn.seven_questions_advice"
    @tag spec: "ontic.evals.scn.codex_before_claude_graded"
    test "refuses a run with no question, and only advises on few questions, an unreviewed backfill or unaccepted sources",
         %{seeded: s} do
      assert {:error, {:refused, "Save your questions first"}} = Evals.run(s.triage, :claude)
      assert count(Run) == 0
      assert eval_sessions() == []

      Ontic.BackfillHelper.questions!(s.triage, 7)
      assert Evals.ready(s.triage, :claude) == {:advice, "Best with all 10 questions saved"}

      Ontic.BackfillHelper.questions!(s.triage, 10)
      advice = {:advice, "Best after the backfill and your review"}
      assert Evals.ready(s.triage, :claude) == advice

      run = Ontic.BackfillHelper.run!(s.triage)
      {:ok, item} = Ontic.Backfill.Digest.consolidate(run)
      assert Evals.ready(s.triage, :claude) == advice
      {:ok, _} = Pending.settle(:owner, item.id)

      {_fact, sources} = fact!(s.triage, "poller every 30 seconds")
      accept_all!(s.triage, sources)
      accept!(question(s.triage, 6), [])

      for harness <- [:codex, :antigravity, :grok] do
        assert {:advice, "Mark a Claude answer Right for every question first." <> _} =
                 Evals.ready(s.triage, harness)
      end

      assert {:ok, %Run{status: :running}} = Evals.run(s.triage, :codex)
    end
  end

  describe "failed runs" do
    @tag spec: "ontic.evals.failed_run_retry"
    @tag spec: "ontic.evals.scn.quota_at_question_four"
    @tag spec: "ontic.evals.scn.retry_starts_over"
    @tag spec: "ontic.evals.grade_run_item"
    @tag spec: "ontic.evals.scn.failed_run_no_item"
    test "a quota at question 4 fails the run there and keeps answers 1 to 3; Retry starts over",
         %{seeded: s, log: log} do
      questions!(s.triage, %{4 => "x\n!quota 2026-12-05T14:00:00Z"})
      {:ok, run} = Evals.run(s.triage, :claude)
      # The job Evals.run/3 enqueued, as Oban runs its first attempt.
      :ok = EvalRun.perform(%Oban.Job{args: %{"run_id" => run.id}, attempt: 1})

      run = Repo.reload!(run)
      assert %Run{status: :failed, failure_reason: "quota", stopped_at: 4} = run
      assert run.reset_at == ~U[2026-12-05 14:00:00.000000Z]

      assert Repo.all(from a in Answer, where: a.run_id == ^run.id, select: a.position)
             |> Enum.sort() == [1, 2, 3]

      assert Pending.open_for(:grade_run, "run_id", run.id) == []
      refute Evals.running?()

      {:ok, retry} = Evals.run(s.triage, :claude)
      assert retry.id != run.id and retry.session_id != run.session_id
      :ok = Runner.perform(retry.id)

      assert [first | _] = prompts(log, retry.session_id)
      assert first =~ "Question 1 about the poller?"
      assert Repo.reload!(run).status == :failed
    end

    @tag spec: "ontic.evals.failed_run_retry"
    @tag spec: "ontic.evals.scn.crash_at_question_seven"
    test "a harness that exits during question 7 fails the run as crashed at 7", %{seeded: s} do
      questions!(s.triage, %{7 => "x\n!exit 1"})
      {_fact, sources} = fact!(s.triage, "poller every 30 seconds")
      accept_all!(s.triage, sources)

      {:ok, run} = Evals.run(s.triage, :codex)
      assert run.profile == "work"
      :ok = Runner.perform(run.id)

      assert %Run{status: :failed, failure_reason: "crashed", stopped_at: 7} = Repo.reload!(run)
      assert count(from a in Answer, where: a.run_id == ^run.id) == 6
    end

    @tag spec: "ontic.evals.failed_run_retry"
    @tag spec: "ontic.evals.scn.restart_fails_run"
    @tag spec: "ontic.deploy.req.healthz_reports_acceptance"
    test "after a restart the job's second attempt fails the run as host_restarted and asks nothing",
         %{seeded: s, log: log} do
      questions!(s.triage)
      {:ok, run} = Evals.run(s.triage, :claude)
      assert Evals.running?()

      # The node stops: the session process goes, its row stays live, and
      # Recovery ends it as host_restarted at the next boot.
      pid = Runtime.whereis(run.session_id)
      ref = Process.monitor(pid)
      :ok = DynamicSupervisor.terminate_child(Ontic.Runtime.SessionSupervisor, pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}

      row = Repo.get!(Session, run.session_id)

      [{_, :host_restarted}] =
        Recovery.run([row], fn _ -> flunk("an eval session never resumes") end)

      refute Evals.running?()

      :ok = Runner.perform(run.id, 2)

      assert %Run{status: :failed, failure_reason: "host_restarted", stopped_at: 1} =
               Repo.reload!(run)

      assert prompts(log, run.session_id) == []
    end
  end

  describe "a rescued job" do
    @tag spec: "ontic.evals.failed_run_retry"
    @tag spec: "ontic.evals.scn.rescued_attempt_leaves_run"
    test "an attempt Oban starts while an earlier one still asks leaves the run and its session alone",
         %{seeded: s, log: log} do
      questions!(s.triage, %{1 => "Answer 1.\n!hang"})
      {:ok, run} = Evals.run(s.triage, :claude)

      # Attempt 1 asks question 1, whose turn never ends on its own.
      first = Task.async(fn -> Runner.perform(run.id, 1) end)
      assert eventually(fn -> prompts(log, run.session_id) != [] end)

      # Lifeline rescues the job by its age alone, and Oban runs attempt 2.
      :ok = Runner.perform(run.id, 2)

      assert %Run{status: :running, asking: 1} = Repo.reload!(run)
      assert Runtime.whereis(run.session_id)
      assert length(prompts(log, run.session_id)) == 1

      # Attempt 1 still drives the run and hears its session end.
      :ok = Runtime.end_session(run.session_id)
      assert :ok = Task.await(first)
      assert %Run{status: :failed, stopped_at: 1} = Repo.reload!(run)
    end
  end

  describe "the rehearsal" do
    @tag spec: "ontic.evals.rehearsal_kept_apart"
    @tag spec: "ontic.evals.scn.rehearsal_separate"
    test "runs only the 3 rehearsal questions, and its marks touch only rehearsal questions",
         %{seeded: s, log: log} do
      board = Ontic.TestTmp.dir!("boards")
      put_env(Ontic.Bw, boards: [board])
      questions!(s.triage)
      {_f1, s1} = fact!(s.triage, "poller every 30 seconds", ["S1"])
      {f3, s3} = fact!(s.triage, "poller moved to 15 minutes", ["S3"])
      accept!(question(s.triage, 2), s1)

      {:ok, _} =
        Evals.save_rehearsal({:system, :test}, s.triage, [
          %{
            text: "What did ont-7 change?\n!reply It moved the poller [[#{f3.ref}]].",
            board: board,
            ticket: "ont-7"
          },
          %{text: "Who filed ont-8?", board: board, ticket: "ont-8"},
          %{text: "Is ont-9 closed?", board: board, ticket: "ont-9"}
        ])

      {:ok, run} = Evals.run(s.triage, :claude, set: :rehearsal)
      serve!(run.session_id, 1, [f3.ref])
      :ok = Runner.perform(run.id)

      prompts = prompts(log, run.session_id)
      assert length(prompts) == 3
      refute Enum.any?(prompts, &(&1 =~ "about the poller?"))

      [a1 | _] = Repo.all(from a in Answer, where: a.run_id == ^run.id, order_by: a.position)
      {:ok, _} = Evals.mark(:owner, a1.id, :right)

      assert hd(Evals.questions(s.triage, :rehearsal)).accepted_source_ids == s3
      assert question(s.triage, 2).accepted_source_ids == s1
      assert Evals.latest(s.triage, :acceptance) == %{}
      assert {:fail, failures} = Evals.verdict(s.triage)
      assert {:claude, :no_run} in failures
      assert Pending.open_for(:grade_run, "run_id", run.id) == []
    end
  end
end
