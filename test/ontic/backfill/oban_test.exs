Code.require_file("backfill_helper.exs", __DIR__)

defmodule Ontic.Backfill.ObanTest do
  # The backfill jobs on the engine a release runs, not the testing modes (04a
  # H4): a real queue with the configured backfill limit and Lifeline with
  # the configured rescue_after, against the sandboxed test database.
  # async: false -- runs a live Oban instance against the shared test DB
  use Ontic.DataCase, async: false

  @moduletag :backfill
  use Oban.Testing, repo: Ontic.Repo

  import Ontic.BackfillHelper
  import Ontic.ToolsHelpers, only: [clean_secrets: 1, seed!: 0, put_env: 2]

  alias Ontic.Backfill
  alias Ontic.BackfillHelper.FakeExtractor
  alias Ontic.Jobs.Backfill.{ArchiveChunk, Merge}
  alias Ontic.Projects.Project

  @moduletag timeout: 60_000

  setup :clean_secrets

  setup do
    %{triage: triage} = seed!()
    put_env(Ontic.Backfill, extractor: FakeExtractor)
    run = run!(triage)
    %{run: run}
  end

  defp start_oban!(lifeline, queues \\ :backfill) do
    config = Application.fetch_env!(:ontic, Oban)

    start_supervised!(
      {Oban,
       name: __MODULE__.Oban,
       repo: Ontic.Repo,
       engine: config[:engine],
       prefix: Keyword.get(config, :prefix, "public"),
       queues: if(queues == :backfill, do: [backfill: config[:queues][:backfill]], else: []),
       notifier: Oban.Notifiers.Isolated,
       peer: {Oban.Peers.Isolated, leader?: true},
       stager: {Oban.Stager, interval: 25},
       lifeline: lifeline,
       plugins: []}
    )
  end

  defp chunks!(run, n, attrs),
    do:
      for(
        i <- 0..(n - 1),
        do:
          chunk!(
            run,
            :archive,
            i,
            [{uuid(i + 1), ~U[2026-11-20 00:00:00Z]}],
            Map.merge(%{status: :pending, attempts: 0}, attrs)
          )
      )

  @tag spec: "ontic.backfill.interrupted_chunk_runs_once"
  @tag spec: "ontic.backfill.scn.queue_and_lifeline_config"
  test "Lifeline rescues a chunk job left executing past rescue_after, and the chunk runs once more",
       %{run: run} do
    test = self()
    put_env(FakeExtractor, test: test, script: fn _chunk, _ctx -> :ok end)
    [orphan, fresh] = chunks!(run, 2, %{status: :running, attempts: 1})
    rescue_after = Application.fetch_env!(:ontic, Oban)[:lifeline][:rescue_after]
    {minutes, :minutes} = rescue_after

    # Two jobs a stopped node left executing: one past rescue_after, one not.
    for {chunk, age} <- [{orphan, (minutes + 30) * 60}, {fresh, (minutes - 30) * 60}] do
      ArchiveChunk.new(%{"chunk_id" => chunk.id})
      |> Ecto.Changeset.change(
        state: "executing",
        attempt: 1,
        attempted_at: DateTime.add(DateTime.utc_now(), -age),
        attempted_by: ["dead-node"]
      )
      |> Repo.insert!()
    end

    start_oban!(interval: 50, rescue_after: rescue_after)

    orphan_id = orphan.id
    assert_receive {:extractor_started, ^orphan_id, _session}, 5_000
    assert eventually(fn -> Repo.reload!(orphan).status == :done end)
    assert Repo.reload!(orphan).attempts == 2

    fresh_id = fresh.id
    refute_receive {:extractor_started, ^fresh_id, _}, 300
    assert Repo.reload!(fresh).status == :running
  end

  @tag spec: "ontic.backfill.interrupted_chunk_runs_once"
  @tag spec: "ontic.backfill.scn.rescued_attempt_leaves_chunk"
  test "a job Lifeline rescues while its first attempt still reads leaves the chunk to that attempt",
       %{run: run} do
    test = self()

    put_env(FakeExtractor,
      test: test,
      script: fn chunk, ctx ->
        send(test, {:reading, self()})
        receive(do: (:read_on -> :ok))

        slot = %{
          "subject" => "Support triage",
          "subject_kind" => "project",
          "predicate" => "note"
        }

        standing = Ontic.Tools.call(ctx, "candidates.standing", slot)
        from = hd(chunk.items)["id"]
        fact = Map.merge(slot, %{"value" => "polls hourly", "from" => from})
        send(test, {:answers, standing, FakeExtractor.propose(ctx, fact)})
        :ok
      end
    )

    [chunk] = chunks!(run, 1, %{})
    job = Repo.insert!(ArchiveChunk.new(%{"chunk_id" => chunk.id}))
    start_oban!(interval: 50, rescue_after: 200)
    assert_receive {:reading, first}, 5_000

    # Lifeline rescues the job by its age, and Oban runs it a second time.
    assert eventually(fn ->
             Repo.reload!(job).state == "scheduled" or Repo.reload!(chunk).attempts > 1
           end)

    send(first, :read_on)
    assert_receive {:answers, standing, proposed}, 5_000
    assert {:ok, _} = standing
    assert {:ok, _} = proposed

    assert eventually(fn -> Repo.reload!(chunk).status == :done end)
    assert %{attempts: 1} = chunk = Repo.reload!(chunk)
    assert [%{value: "polls hourly"}] = Ontic.Backfill.Candidates.live(chunk)

    assert_received {:extractor_started, _, _}
    refute_received {:extractor_started, _, _}
  end

  @tag spec: "ontic.backfill.chunk_without_job_fails"
  @tag spec: "ontic.backfill.scn.discarded_chunk_fails_and_merges"
  test "a chunk whose job Lifeline discards after its last attempt fails, and the merge is enqueued",
       %{run: run} do
    [done, stuck] = chunks!(run, 2, %{status: :running, attempts: 5})
    status!(done, :done)
    rescue_after = Application.fetch_env!(:ontic, Oban)[:lifeline][:rescue_after]
    {minutes, :minutes} = rescue_after

    ArchiveChunk.new(%{"chunk_id" => stuck.id})
    |> Ecto.Changeset.change(
      state: "executing",
      attempt: 5,
      attempted_at: DateTime.add(DateTime.utc_now(), -(minutes + 30) * 60),
      attempted_by: ["dead-node"]
    )
    |> Repo.insert!()

    # Lifeline alone, with no queue, so the merge stays enqueued.
    start_oban!([interval: 50, rescue_after: rescue_after], :none)

    assert eventually(fn -> Repo.reload!(stuck).status == :failed end)
    reason = "Interrupted by 5 restarts."
    assert Repo.reload!(stuck).reason == reason
    stuck_id = stuck.id

    assert [%{chunk_id: ^stuck_id, reason: ^reason}] =
             Backfill.status(Repo.get!(Project, run.project_id)).failed

    # The sweep enqueues the merge after it has recorded the failure.
    assert eventually(fn -> all_enqueued(worker: Merge, args: %{"run_id" => run.id}) != [] end)
  end

  defp eventually(fun, ms \\ 5_000) do
    deadline = System.monotonic_time(:millisecond) + ms
    poll(fun, deadline)
  end

  defp poll(fun, deadline) do
    cond do
      fun.() -> true
      System.monotonic_time(:millisecond) > deadline -> false
      true -> receive(after: (25 -> poll(fun, deadline)))
    end
  end
end
