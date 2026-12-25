Code.require_file("backfill_helper.exs", __DIR__)

defmodule Ontic.Backfill.ReconcileTest do
  # The boot sweep: an open chunk with no job fails for Retry, and one with
  # a live or queued job is left alone.
  use Ontic.DataCase, async: true

  @moduletag :backfill
  use Oban.Testing, repo: Ontic.Repo

  import Ontic.BackfillHelper
  import Ontic.ToolsHelpers, only: [clean_secrets: 1, seed!: 0]

  alias Ontic.{Backfill, Repo}
  alias Ontic.Backfill.{Chunk, Reconcile}
  alias Ontic.Jobs.Backfill.{ArchiveChunk, Consolidate, Merge}

  setup :clean_secrets

  defp job!(chunk, changes) do
    ArchiveChunk.new(%{"chunk_id" => chunk.id})
    |> Ecto.Changeset.change(changes)
    |> Repo.insert!()
  end

  @tag spec: "ontic.backfill.chunk_without_job_fails"
  @tag spec: "ontic.backfill.scn.chunk_without_job_fails"
  test "a chunk whose job is gone fails at boot with Retry; chunks with a live or queued job stay" do
    %{triage: triage} = seed!()
    run = run!(triage)
    boot = DateTime.utc_now()

    [gone, live, waiting, pending] =
      for {status, n} <- Enum.with_index([:running, :running, :waiting, :pending]),
          do:
            chunk!(run, :archive, n, [{uuid(n + 1), ~U[2026-11-20 00:00:00Z]}], %{status: status})

    # The gone chunk's job row was pruned. The live one's job started after
    # this boot; the others wait in the queue.
    live_job =
      job!(live,
        state: "executing",
        attempt: 1,
        attempted_at: DateTime.add(boot, 1),
        attempted_by: [to_string(node()), Ecto.UUID.generate()]
      )

    job!(waiting, state: "scheduled", scheduled_at: DateTime.add(boot, 3600))
    job!(pending, state: "available")

    gone_id = gone.id
    assert %{requeued: [], failed: [^gone_id]} = Reconcile.boot(before: boot)

    reason = "Its job stopped before the chunk finished."
    assert %Chunk{status: :failed, reason: ^reason} = Repo.reload!(gone)
    assert [%{chunk_id: ^gone_id, reason: ^reason}] = Backfill.status(triage).failed

    for chunk <- [live, waiting, pending], do: assert(Repo.reload!(chunk).status == chunk.status)
    assert Repo.reload!(live_job).state == "executing"
    refute_enqueued(worker: Merge, args: %{"run_id" => run.id})

    assert {:ok, %Chunk{status: :pending}} = Backfill.retry(gone_id)
    assert Reconcile.sweep() == []
    assert Repo.reload!(gone).status == :pending
    assert_enqueued(worker: ArchiveChunk, args: %{"chunk_id" => gone_id})
  end

  @tag spec: "ontic.backfill.chunk_without_job_fails"
  test "cancelling a queued chunk job fails its chunk, and the merge is enqueued" do
    %{triage: triage} = seed!()
    run = run!(triage)

    [done, available, scheduled] =
      for n <- 0..2,
          do:
            chunk!(run, :archive, n, [{uuid(n + 1), ~U[2026-11-20 00:00:00Z]}], %{
              status: :pending
            })

    status!(done, :done)
    available_job = job!(available, state: "available")

    scheduled_job =
      job!(scheduled, state: "scheduled", scheduled_at: DateTime.add(DateTime.utc_now(), 3600))

    assert :ok = Oban.cancel_job(available_job)
    reason = "Its job was cancelled."
    assert %Chunk{status: :failed, reason: ^reason} = Repo.reload!(available)
    assert Repo.reload!(scheduled).status == :pending
    refute_enqueued(worker: Merge, args: %{"run_id" => run.id})

    assert {:ok, 1} = Oban.cancel_all_jobs(where(Oban.Job, [j], j.id == ^scheduled_job.id))
    assert %Chunk{status: :failed, reason: ^reason} = Repo.reload!(scheduled)
    assert_enqueued(worker: Merge, args: %{"run_id" => run.id})
  end

  @tag spec: "ontic.backfill.stopped_merge_retries"
  @tag spec: "ontic.backfill.scn.stopped_merge_retries"
  test "a merge no job will finish reads stopped, and Retry commits what is still pending" do
    %{triage: triage} = fresh_project!()
    link_kinds!()
    run = run!(triage)
    chunk = chunk!(run, :archive, 0, [{uuid(1), ~U[2026-11-20 00:00:00Z]}])
    candidate = candidate!(chunk, uuid(1), predicate: "poll_interval", value: "30 seconds")
    status!(chunk, :done)

    assert {:error, :not_stopped} = Backfill.retry_merge(triage)
    system!(fn -> run |> Ecto.Changeset.change(status: :merging) |> Repo.update!() end)

    # A merge or a Consolidate still on its way is not stopped.
    for worker <- [Merge, Consolidate], state <- ~w(available scheduled executing retryable) do
      job =
        worker.new(%{"run_id" => run.id}) |> Ecto.Changeset.change(state: state) |> Repo.insert!()

      refute Backfill.status(triage).merge_stopped
      assert {:error, :not_stopped} = Backfill.retry_merge(triage)
      job |> Ecto.Changeset.change(state: "discarded") |> Repo.update!()
      assert Backfill.status(triage).merge_stopped
    end

    # Boot leaves it for the owner.
    Reconcile.boot()
    refute_enqueued(worker: Merge, args: %{"run_id" => run.id})

    assert {:ok, _run} = Backfill.retry_merge(triage)
    assert_enqueued(worker: Merge, args: %{"run_id" => run.id})
    refute Backfill.status(triage).merge_stopped
    assert {:error, :not_stopped} = Backfill.retry_merge(triage)

    assert :ok = perform_job(Merge, %{"run_id" => run.id})
    assert Repo.reload!(candidate).status == :merged
    assert_enqueued(worker: Consolidate, args: %{"run_id" => run.id})
  end
end
