Code.require_file("backfill_helper.exs", __DIR__)

defmodule Ontic.Backfill.StartTest do
  # Backfill.start/1: the start rule, one run per project, and the
  # headroom check before the first extractor job.
  use Ontic.DataCase, async: true

  @moduletag :backfill
  use Oban.Testing, repo: Ontic.Repo

  import Ontic.BackfillHelper
  import Ontic.ToolsHelpers, only: [clean_secrets: 1, put_env: 2]

  alias Ontic.{Agents, Backfill, Pending, Repo, Sources}
  alias Ontic.Backfill.{Chunk, Headroom, Run, Work}
  alias Ontic.Jobs.Backfill.Start
  alias Ontic.Pending.Item

  setup :clean_secrets

  setup do
    %{triage: triage} = fresh_project!(handover_from: "triage-chief")
    room!()
    put_env(Ontic.Backfill, extractor: Ontic.BackfillHelper.FakeExtractor)
    put_env(Ontic.BackfillHelper.FakeExtractor, test: self())
    archive = archive!(triage, for(n <- 1..6, do: record(n, "turn #{n} about the poller")))
    %{triage: triage, archive: archive}
  end

  defp jobs, do: all_enqueued(queue: :backfill)
  defp start_jobs(run), do: all_enqueued(worker: Start, args: %{"run_id" => run.id})

  @tag spec: "ontic.backfill.start_requires_questions_and_sources"
  @tag spec: "ontic.backfill.scn.questions_missing_refused"
  @tag spec: "ontic.backfill.scn.sources_missing_refused"
  test "missing questions or unapproved sources refuse start, name what is missing and write nothing",
       %{triage: triage} do
    questions!(triage, 9)
    approved_sources!(triage)

    assert {:error, {:missing, [{:questions, 9}]}} = Backfill.start(triage)

    assert Backfill.message({:questions, 9}) ==
             "Best with your 10 questions saved. 9 of 10 are written."

    %{triage: other} = fresh_project!(handover_from: "triage-chief", keep_paths: true)
    archive!(other, [record(1, "turn 1 about the poller")])
    questions!(other)

    {:ok, _list} =
      Sources.propose_list({:system, :test}, other, [
        %{"kind" => "artifacts", "name" => notes!(), "reason" => "notes"}
      ])

    assert {:error, {:missing, [:sources]}} = Backfill.start(other)
    assert Backfill.message(:sources) == "Best with an approved source list."
    refute Repo.exists?(Run)
    assert jobs() == []

    # Those steps are advice for the owner's own tap on Start.
    assert {:ok, %Run{status: :starting} = run} = Backfill.start(other, now: true)
    assert [_job] = start_jobs(run)
  end

  @tag spec: "ontic.backfill.start_requires_questions_and_sources"
  test "the owner's Start makes the extractor where no seed set did", %{triage: triage} do
    profile = Ontic.Compat.HostDefaults.profile()
    extractor = Agents.get("backfill-extractor")
    assert {:ok, %{id: id}} = Agents.Seeds.ensure_extractor(:owner, triage, profile)
    assert id == extractor.id

    slug = "extractor-#{System.unique_integer([:positive])}"

    {:ok, _} =
      Ontic.Ledger.transact(:owner, "Moved the extractor away", fn _change ->
        extractor |> Ecto.Changeset.change(slug: slug) |> Repo.update()
      end)

    assert {:ok, made} = Agents.Seeds.ensure_extractor(:owner, triage, profile)
    assert %{harness: :claude, builtin_tools: false} = Agents.current_version(made)
  end

  @tag spec: "ontic.backfill.start_requires_questions_and_sources"
  @tag spec: "ontic.backfill.scn.second_start_no_second_run"
  @tag spec: "ontic.backfill.start_runs_as_job"
  @tag spec: "ontic.backfill.scn.start_job_twice_inserts_once"
  test "the start job inserts chunks once and a second start creates no second run", %{
    triage: triage
  } do
    questions!(triage)
    approved_sources!(triage)
    assert %Run{status: :running} = run = started_run!(triage)
    chunks = Repo.aggregate(Chunk, :count)
    assert chunks > 1
    first = jobs()
    assert length(first) == chunks
    assert Enum.any?(first, &(&1.worker == "Ontic.Jobs.Backfill.ArchiveChunk"))
    assert Enum.any?(first, &(&1.worker == "Ontic.Jobs.Backfill.Artifacts"))

    # A rescued job runs again as its next attempt.
    assert :ok =
             Start.perform(%Oban.Job{args: %{"run_id" => run.id}, attempt: 2, max_attempts: 3})

    assert Repo.aggregate(Chunk, :count) == chunks
    assert length(jobs()) == chunks

    assert {:ok, ^run} = Backfill.start(triage)
    assert Repo.aggregate(Run, :count) == 1
    assert length(jobs()) == chunks
    assert start_jobs(run) == []
  end

  @tag spec: "ontic.backfill.start_runs_as_job"
  @tag spec: "ontic.backfill.scn.start_returns_at_once"
  @tag spec: "ontic.backfill.scn.start_failure_retry"
  @tag spec: "ontic.backfill.scn.stalled_start_restarts"
  test "start returns at once, records read failures for retry, and restarts stalled reads",
       %{triage: triage, archive: archive} do
    questions!(triage)
    approved_sources!(triage)
    [file] = archive.files
    File.rm!(file.path)

    # With the archive file gone, only a synchronous read could fail.
    assert {:ok, %Run{status: :starting} = run} = Backfill.start(triage)
    assert {:ok, ^run} = Backfill.start(triage)
    assert [%{args: %{"run_id" => id}, queue: "default"}] = start_jobs(run)
    assert id == run.id
    refute Repo.exists?(Chunk)
    assert jobs() == []

    assert %{cancelled: 1} = Oban.drain_queue(queue: :default)
    assert %Run{status: :start_failed, reason: reason} = Repo.reload!(run)

    assert reason ==
             "The archive could not be read: #{Path.basename(file.path)}: no such file or directory."

    refute Repo.exists?(Chunk)
    assert start_jobs(run) == []

    assert {:ok, %Run{status: :starting, reason: nil} = again} = Backfill.start(triage)
    assert again.id == run.id
    assert DateTime.after?(again.started_at, run.started_at)
    assert [orphan] = start_jobs(run)

    Repo.update_all(from(j in Oban.Job, where: j.id == ^orphan.id), set: [state: "executing"])
    assert {:ok, ^again} = Backfill.start(triage)

    long_ago =
      DateTime.add(DateTime.utc_now(), -(Backfill.limits().read_timeout + 61_000), :millisecond)

    {:ok, _} =
      Ontic.Ledger.transact({:system, :test}, "Test setup", fn _ ->
        {:ok, again |> Ecto.Changeset.change(started_at: long_ago) |> Repo.update!()}
      end)

    assert {:ok, %Run{status: :starting} = restarted} = Backfill.start(triage)
    assert DateTime.diff(DateTime.utc_now(), restarted.started_at) < 5
    assert [%{state: "available"}] = all_enqueued(worker: Start)
  end

  @tag spec: "ontic.backfill.quota_retries_one_item"
  @tag spec: "ontic.backfill.scn.no_headroom_waits"
  test "with no headroom on Claude work, every job waits for the reset under one item",
       %{triage: triage} do
    reset = DateTime.utc_now() |> DateTime.add(3 * 3600 + 1800) |> DateTime.truncate(:second)

    headroom!(%{
      "profile" => "work",
      "tool" => "claude",
      "state" => "limited",
      "left_percent" => 0.0,
      "ends_at" => DateTime.to_iso8601(reset)
    })

    assert {:wait, at} = Headroom.check(:claude, "work")
    assert DateTime.compare(at, reset) == :eq

    questions!(triage)
    approved_sources!(triage)
    assert %Run{status: :waiting} = run = started_run!(triage)
    assert DateTime.compare(run.wait_until, reset) == :eq
    assert Run.waiting?(run, DateTime.utc_now())
    refute Run.waiting?(run, DateTime.add(reset, 1))

    for job <- jobs(), do: assert(DateTime.compare(job.scheduled_at, reset) != :lt)

    assert [%Item{} = item] = Pending.open_for(:report, "backfill_run_id", run.id)
    assert item.summary =~ "Claude work"
    assert item.summary =~ "It goes on by itself #{Ontic.Stamp.at(reset)}."

    # A job that runs early anyway starts no session and waits again.
    chunk = Repo.one(from c in Chunk, where: c.source == :archive, limit: 1)
    assert {:snooze, seconds} = Work.perform(chunk.id)
    assert seconds > 3 * 3600
    refute_received {:extractor_started, _, _}
    assert Repo.reload!(chunk).status == :waiting
  end
end
