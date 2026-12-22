Code.require_file("backfill_helper.exs", __DIR__)

defmodule Ontic.Backfill.RuntimeTest.Extractor do
  @moduledoc false
  # The real extractor driver on the fake harness. Before each turn it runs
  # the test's :before_turn function with the session id, and it can add
  # fake-harness directives to the prompt (:directives), so a turn hangs.
  @behaviour Ontic.Backfill.Extractor

  alias Ontic.Backfill.Extractor

  @impl Ontic.Backfill.Extractor
  defdelegate start(agent, chunk), to: Extractor

  @impl Ontic.Backfill.Extractor
  defdelegate close(session_id), to: Extractor

  @impl Ontic.Backfill.Extractor
  def run(session_id, prompt, opts) do
    config = Ontic.Env.get(__MODULE__, [])
    Keyword.get(config, :before_turn, fn _ -> :ok end).(session_id)
    directives = Keyword.get(config, :directives, "")
    Extractor.run(session_id, prompt <> directives, opts)
  end
end

defmodule Ontic.Backfill.RuntimeTest do
  # Extractor sessions on the fake harness: the one launch path, the
  # extractor's grant, the prompts it gets and a node stop mid-chunk.
  # async: false -- exercises Runtime.Recovery across live sessions
  use Ontic.RuntimeCase, async: false

  @moduletag :backfill
  use Oban.Testing, repo: Ontic.Repo

  import Ontic.BackfillHelper
  import Ontic.ToolsHelpers, only: [bearer!: 1, call_tool: 3, put_env: 2, count: 1]

  alias Ontic.Repo
  alias Ontic.Backfill.{Candidate, Chunk, Merge, Prompt}
  alias Ontic.Backfill.RuntimeTest.Extractor, as: TestExtractor
  alias Ontic.Jobs.Backfill.ArchiveChunk
  alias Ontic.Ledger.Change
  alias Ontic.Ontology.{Fact, FactSource, Node}
  alias Ontic.Runtime.{Inbox, Recovery}
  alias Ontic.Sessions.Session

  setup %{seeded: seeded} do
    room!()
    put_env(Ontic.Backfill, extractor: TestExtractor)
    triage = seeded.triage
    archive!(triage, for(n <- 1..24, do: record(n, "turn #{n}: Zuri Yale owns the poller")))
    questions!(triage, 10, %{3 => "What did CANARY-EVAL decide about the poller interval?"})
    approved_sources!(triage)
    run = started_run!(triage)
    %{run: run, chunk: Repo.get_by!(Chunk, run_id: run.id, source: :archive, n: 0)}
  end

  @tag spec: "ontic.backfill.extractors_write_candidates"
  @tag spec: "ontic.backfill.scn.extractor_writes_candidates_only"
  @tag spec: "ontic.visibility.eval_questions_hidden"
  @tag spec: "ontic.visibility.scn.extractor_never_prompted_with_questions"
  test "an extractor starts through start_session, writes candidates only and never sees a question",
       %{run: run, chunk: chunk, log: log, seeded: seeded} do
    test = self()
    from = hd(chunk.items)["id"]

    put_env(TestExtractor,
      before_turn: fn session_id ->
        bearer = bearer!(%{id: session_id})

        send(
          test,
          {:candidate,
           call_tool(bearer, "candidates.propose", %{
             "subject" => "Support triage",
             "subject_kind" => "project",
             "predicate" => "note",
             "value" => "owner Zuri Yale",
             "from" => from
           })}
        )

        send(
          test,
          {:assert,
           call_tool(bearer, "ontology.assert", %{
             "subject_kind" => "project",
             "subject_name" => "Support triage",
             "predicate" => "note",
             "value" => "owner Zuri Yale"
           })}
        )
      end
    )

    counts = fn -> Enum.map([Fact, FactSource, Node], &count/1) end
    before = counts.()

    assert :ok = perform_job(ArchiveChunk, %{"chunk_id" => chunk.id})

    assert_received {:candidate, {:ok, %{"candidate" => _}}}
    assert_received {:assert, refused}
    refute match?({:ok, _}, refused)

    assert [start] = Ontic.FakeHarness.starts(log)
    session = Repo.get!(Session, start["session"])
    assert {session.kind, session.harness, session.profile} == {:extractor, :claude, "work"}
    assert session.agent_id == seeded.extractor.id
    assert Repo.reload!(chunk).status == :done

    assert count(Candidate) == 1
    assert counts.() == before

    prompts = Ontic.FakeHarness.prompts(log)
    assert prompts != []
    refute Enum.any?(prompts, &(&1["text"] =~ "CANARY-EVAL"))
    first_line = chunk |> Repo.reload!() |> Prompt.archive() |> String.split("\n") |> hd()

    assert Enum.any?(
             prompts,
             &(&1["text"] =~ "[Ontic: backfill extractor]" and &1["text"] =~ first_line)
           )

    assert Enum.any?(prompts, &(&1["text"] =~ "archive.read_chunk"))

    {:ok, _} = Merge.run(Repo.reload!(run))

    assert [%Fact{value_text: "owner Zuri Yale"}] =
             Repo.all(from f in Fact, where: f.predicate == "note")

    assert Repo.exists?(
             from c in Change, where: c.actor_kind == :backfill and c.actor_id == ^run.id
           )
  end

  @tag spec: "ontic.backfill.interrupted_chunk_runs_once"
  @tag spec: "ontic.backfill.scn.restart_mid_chunk"
  test "a boot after a node stop mid-chunk ends the session and requeues the job at once, attempt given back",
       %{chunk: chunk, log: log} do
    # Chunk 0's job is the one the node was executing, a minute before it
    # stopped; the run's other jobs wait for later.
    stopped_at = DateTime.utc_now()

    Repo.update_all(
      from(j in Oban.Job, where: fragment("?->>'chunk_id' = ?", j.args, ^chunk.id)),
      set: [
        state: "executing",
        attempt: 1,
        attempted_at: DateTime.add(stopped_at, -60),
        attempted_by: ["dead-node", Ecto.UUID.generate()]
      ]
    )

    Repo.update_all(
      from(j in Oban.Job,
        where: j.queue == "backfill" and fragment("?->>'chunk_id' != ?", j.args, ^chunk.id)
      ),
      set: [state: "scheduled", scheduled_at: DateTime.add(stopped_at, 86_400)]
    )

    put_env(TestExtractor, directives: "\n!hang")
    job = spawn(fn -> perform_job(ArchiveChunk, %{"chunk_id" => chunk.id}) end)

    assert eventually(fn -> Ontic.FakeHarness.prompts(log) != [] end)
    old_id = Repo.reload!(chunk).session_id
    assert old_id

    # The node stops: the job and the session process die, and the session
    # row stays as it was, mid-turn.
    Process.exit(job, :kill)
    {pid, ref} = monitor!(old_id)
    DynamicSupervisor.terminate_child(Ontic.Runtime.SessionSupervisor, pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}
    old = Repo.get!(Session, old_id)
    assert old.status != :ended

    # The node starts again: Recovery's boot, long before Lifeline's
    # rescue_after.
    assert [{^old_id, :host_restarted}] = Recovery.boot(before: stopped_at)
    assert %Session{status: :ended, end_reason: :host_restarted} = Repo.get!(Session, old_id)
    assert Inbox.waiting(old_id) == []

    [requeued] =
      Repo.all(from j in Oban.Job, where: fragment("?->>'chunk_id' = ?", j.args, ^chunk.id))

    assert {requeued.state, requeued.attempt} == {"available", 0}
    assert DateTime.compare(requeued.scheduled_at, DateTime.utc_now()) != :gt
    assert Repo.reload!(chunk).status == :running

    put_env(TestExtractor, directives: "")
    assert %{success: 1, failure: 0} = Oban.drain_queue(queue: :backfill)

    chunk = Repo.reload!(chunk)
    assert {chunk.status, chunk.attempts} == {:done, 2}
    assert chunk.session_id != old_id
    assert Repo.reload!(requeued).attempt == 1
    assert length(Ontic.FakeHarness.starts(log)) == 2
    refute Enum.any?(Ontic.FakeHarness.prompts(log), &(&1["text"] =~ Recovery.continue_line()))
  end
end
