defmodule Ontic.Backfill.Reconcile do
  @moduledoc """
  Keeps every open chunk on a job, so no chunk and no merge waits on work
  that no process will do.

  Ontic runs on one node, so a backfill job left executing when the node
  stopped has nothing behind it. At boot, once Recovery has ended the
  interrupted extractor sessions, `boot/1` makes every backfill-queue job
  attempted before this VM started available again at once and gives back
  the attempt the stop cut short. A ship mid-backfill then costs a chunk
  neither Lifeline's 90-minute wait nor one of its 5 attempts, and the
  chunk runs once more in one new session
  (ontic.backfill.interrupted_chunk_runs_once). Lifeline stays as the
  backstop.

  A chunk that is pending, running or waiting with no available,
  scheduled, executing or retryable job would wait forever, and the
  merge with it. `sweep/0` marks each such chunk failed with a plain
  reason, so the Handover tab offers Retry, and enqueues the run's Merge
  once no chunk of it is open (ontic.backfill.chunk_without_job_fails).
  It runs at boot after the requeue, which also catches chunks whose job
  Oban has already pruned, and whenever Oban discards or cancels a
  backfill job (`attach/0`): a job that raised on its last attempt, or
  one Lifeline discarded after its last.
  """
  import Ecto.Query, only: [from: 2, where: 3]

  require Logger

  alias Ontic.{Ledger, Repo}
  alias Ontic.Backfill.{Chunk, Run, Work}

  @queue "backfill"
  @open [:pending, :running, :waiting]
  @incomplete ~w(available scheduled executing retryable)
  @handler "ontic-backfill-reconcile"
  @events [
    [:oban, :job, :stop],
    [:oban, :job, :exception],
    [:oban, :plugin, :stop],
    [:oban, :engine, :cancel_all_jobs, :stop]
  ]

  @doc """
  What Recovery runs at boot: `requeue/1` over the jobs attempted before
  `:before` (default: when this VM started), then `sweep/0`, then
  `Ontic.Archive.sweep_orphans/1`, which removes archive copies an import
  left with no record when the node stopped mid-import, so the next
  import of that name is not refused (ontic.repo_backfill.orphan_sweep).
  The sweep takes only files written before this VM started, so an import
  this VM runs keeps its copy while boot sweeps.
  Returns the requeued job ids, the chunk ids it failed and the orphan
  paths it removed.
  """
  @spec boot(keyword()) :: %{
          requeued: [integer()],
          failed: [String.t()],
          orphans: [Path.t()]
        }
  def boot(opts \\ []) do
    before = Keyword.get_lazy(opts, :before, &vm_started_at/0)
    requeued = requeue(before)
    orphans = Ontic.Archive.sweep_orphans(before: vm_started_at())
    %{requeued: requeued, failed: sweep(), orphans: orphans}
  end

  @doc """
  Makes every backfill-queue job left executing since before `before`
  available now, one attempt lower, and returns their ids. A job this VM
  started has a later attempted_at, so it is left alone.
  """
  @spec requeue(DateTime.t()) :: [integer()]
  def requeue(before) do
    {_n, ids} =
      Repo.update_all(
        from(j in Oban.Job,
          where: j.queue == @queue and j.state == "executing" and j.attempted_at < ^before,
          select: j.id
        ),
        set: [state: "available", scheduled_at: DateTime.utc_now()],
        inc: [attempt: -1]
      )

    ids
  end

  @doc """
  Fails every open chunk with no incomplete job, then enqueues Merge for
  each run it touched once that run has no open chunk. Returns the ids of
  the chunks it failed.
  """
  @spec sweep() :: [String.t()]
  def sweep do
    failed =
      from(c in orphans(), select: c.id)
      |> Repo.all()
      |> Enum.flat_map(&fail/1)

    failed |> Enum.map(& &1.run_id) |> Enum.uniq() |> Enum.each(&Work.finish/1)
    Enum.map(failed, & &1.id)
  end

  # Open chunks with no incomplete job in the backfill queue. A run that
  # is starting, or whose start failed, has pending chunks its start job
  # enqueues (a pass's refresh chunks), so they are not orphans.
  defp orphans do
    jobs =
      from j in Oban.Job,
        where:
          j.queue == @queue and j.state in @incomplete and
            fragment("?->>'chunk_id'", j.args) == type(parent_as(:chunk).id, :string)

    from c in Chunk,
      as: :chunk,
      join: r in Run,
      on: r.id == c.run_id,
      where:
        c.status in ^@open and r.status not in [:starting, :start_failed] and not exists(jobs)
  end

  # Checks the chunk again under its row lock, so a chunk whose job
  # finished it, or that a Retry gave a new job, since the first read
  # stays as it is. The change reason is Ontic's own words, so it skips
  # secret-scan: a scan cut short would refuse the write and leave the
  # chunk stuck with no Retry.
  defp fail(chunk_id) do
    chunk = Repo.get!(Chunk, chunk_id)

    {:backfill, chunk.run_id}
    |> Ledger.transact(
      "#{chunk.source} chunk #{chunk.n} failed: its job stopped",
      fn _ ->
        chunk = Repo.one!(from c in Chunk, where: c.id == ^chunk_id, lock: "FOR UPDATE")

        if Repo.exists?(where(orphans(), [c], c.id == ^chunk_id)) do
          {:ok,
           chunk
           |> Ecto.Changeset.change(status: :failed, reason: reason(last_job(chunk_id)))
           |> Repo.update!()}
        else
          {:error, :not_orphaned}
        end
      end,
      screen_reason: false
    )
    |> case do
      {:ok, {_change, chunk}} -> [chunk]
      {:error, :not_orphaned} -> []
    end
  end

  defp last_job(chunk_id) do
    Repo.one(
      from j in Oban.Job,
        where: j.queue == @queue and fragment("?->>'chunk_id' = ?", j.args, ^chunk_id),
        order_by: [desc: j.inserted_at],
        limit: 1
    )
  end

  @doc """
  How a chunk whose job is gone reads on the Handover tab. Lifeline
  records no error when it discards a job, so a discarded job with no
  errors was cut short by a restart on every attempt.
  """
  @spec reason(Oban.Job.t() | nil) :: String.t()
  def reason(%Oban.Job{state: "cancelled"}), do: "Its job was cancelled."

  def reason(%Oban.Job{state: "discarded", attempt: n, errors: []}),
    do: "Interrupted by #{count(n, "restart", "restarts")}."

  def reason(%Oban.Job{state: "discarded", attempt: n}),
    do: "Its job gave up after #{count(n, "try", "tries")}."

  def reason(_gone), do: "Its job stopped before the chunk finished."

  defp count(1, one, _many), do: "1 #{one}"
  defp count(n, _one, many), do: "#{n} #{many}"

  @doc """
  Attaches the handler that sweeps when Oban discards or cancels a
  backfill job, Lifeline's discards and `Oban.cancel_job/2` on a queued
  job included. `Ontic.Application` calls it at start.
  """
  @spec attach() :: :ok
  def attach do
    _ = :telemetry.detach(@handler)
    :ok = :telemetry.attach_many(@handler, @events, &__MODULE__.handle_event/4, nil)
  end

  @doc false
  def handle_event([:oban, :job, _], _measure, %{job: %{queue: @queue}, state: state}, _config)
      when state in [:discard, :cancelled],
      do: safe_sweep()

  def handle_event(
        [:oban, :plugin, :stop],
        _measure,
        %{plugin: Oban.Lifeline, discarded_jobs: jobs},
        _config
      ) do
    if Enum.any?(jobs, &(&1.queue == @queue)), do: safe_sweep(), else: :ok
  end

  # Cancelling a queued job runs no job, so no job event follows. A
  # cancelled executing job's process is killed and its job stops as
  # cancelled, which sweeps above once the process is gone.
  def handle_event([:oban, :engine, :cancel_all_jobs, :stop], _measure, %{jobs: jobs}, _config) do
    if Enum.any?(jobs, &(&1.queue == @queue and &1.state != "executing")),
      do: safe_sweep(),
      else: :ok
  end

  def handle_event(_event, _measure, _meta, _config), do: :ok

  # A telemetry handler that raises is detached for good, so a failed
  # sweep only logs; the next discard or boot sweeps again.
  defp safe_sweep do
    _ = sweep()
    :ok
  rescue
    error ->
      Logger.error("Backfill sweep failed: " <> Exception.message(error))
      :ok
  end

  defp vm_started_at do
    age =
      System.monotonic_time(:microsecond) -
        :erlang.convert_time_unit(:erlang.system_info(:start_time), :native, :microsecond)

    DateTime.add(DateTime.utc_now(), -age, :microsecond)
  end
end
