defmodule Ontic.Watches.Reconcile do
  @moduledoc """
  Puts every active watch back on a job at boot
  (ontic.runtime.session.req.watch_wake). Recovery calls `boot/1` last,
  once the sessions it brings back are up:

    * it expires every active watch past `expires_at`, but no timer, which runs late;
    * it makes each watch tick left executing by the stopped VM available
      again at once, with its attempt given back;
    * it inserts one catch-up tick, due now or at `next_run_at`, for each
      active watch with no job waiting, so a Mac that slept or stopped
      through several runs wakes each session once;
    * then it marks watches ready, and ticks stop snoozing.
  """
  import Ecto.Query, only: [from: 2]
  import Ontic.Repo.Dialect, only: [greatest: 2]

  require Logger

  alias Ontic.{Repo, Watches}
  alias Ontic.Jobs.{ReliabilitySweep, WatchReaper, WatchTick}
  alias Ontic.Watches.{Governance, Watch}

  @incomplete ~w(available scheduled executing retryable)
  # What a stop can cut that has no boot reconciler of its own.
  @cut_jobs [
    inspect(WatchTick),
    "Ontic.Jobs.HelperDeliver",
    "Ontic.Jobs.WorkerNotify",
    "Ontic.Jobs.FlowAdvance",
    "Ontic.Jobs.SwarmWake",
    "Ontic.Jobs.SwarmQuiet",
    "Ontic.Jobs.SwarmLinked",
    "Ontic.Jobs.EventPoll",
    "Ontic.Jobs.EventLead",
    "Ontic.Jobs.EventWake",
    "Ontic.Jobs.SentryClock",
    "Ontic.Jobs.SentryNames",
    "Ontic.Jobs.SentryTicket",
    "Ontic.Jobs.SentryStart",
    "Ontic.Holds.Notify"
  ]

  @doc """
  Reconciles watches and marks them ready (unless `ready: false` is passed, in
  which case the caller calls `mark_ready/0` once all boot reconcilers finish).
  Options: `:before` (default: when this VM started), `:now`, `:ready`.
  """
  @spec boot(keyword()) :: %{
          expired: non_neg_integer(),
          requeued: [integer()],
          inserted: [String.t()]
        }
  def boot(opts \\ []) do
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    before = Keyword.get_lazy(opts, :before, &vm_started_at/0)

    requeued = requeue(before)
    result = %{expired: expire(now), requeued: requeued, inserted: catch_up(now)}
    WatchReaper.schedule(now)
    drop_usage_jobs()
    _ = ReliabilitySweep.schedule(120)
    _ = Ontic.House.reconcile_interrupted(before: before, now: now)
    _ = Ontic.Cards.Asks.reconcile_interrupted(before)
    if Keyword.get(opts, :ready, true), do: mark_ready()
    result
  end

  @doc "Marks watches/schedules/PR polling ready to run on this VM."
  @spec mark_ready() :: :ok
  def mark_ready, do: :persistent_term.put({:ontic_watches, :ready}, true)

  @doc """
  Periodic sweep hook (`Ontic.Jobs.ReliabilitySweep`): expires overdue watches,
  releases stranded `reserved: true` slots on jobless active watches, re-enqueues
  any active watch missing a live WatchTick job, and ensures the WatchReaper
  chain is still alive.
  """
  @spec sweep(DateTime.t()) :: %{
          expired: non_neg_integer(),
          inserted: [String.t()],
          released: [String.t()]
        }
  def sweep(now \\ DateTime.utc_now()) do
    expired = expire(now)
    {inserted, released} = heal_jobless(now)
    ensure_chain(WatchReaper, fn -> WatchReaper.schedule(now) end)
    %{expired: expired, inserted: inserted, released: released}
  end

  # An older release measured quota for watches every minute. Its waiting job has
  # no worker any more.
  defp drop_usage_jobs,
    do: Repo.delete_all(from j in Oban.Job, where: j.worker == "Ontic.Jobs.WatchUsage")

  defp ensure_chain(worker, schedule_fn) do
    exists? =
      Repo.exists?(
        from j in Oban.Job,
          where: j.worker == ^inspect(worker) and j.state in @incomplete
      )

    unless exists?, do: _ = schedule_fn.()
    :ok
  end

  defp expire(now) do
    from(w in Watch,
      where: w.status == :active and w.kind != :timer and w.expires_at <= ^now
    )
    |> Governance.finish_all(
      status: :expired,
      end_reason: :expired,
      ended_at: now,
      updated_at: now
    )
  end

  @doc """
  Makes every watch tick, answer, worker notice, swarm and flow job left executing
  since before `before` available now, one attempt lower. Oban itself would
  free them only after 90 minutes.
  """
  @spec requeue(DateTime.t()) :: [integer()]
  def requeue(before) do
    now = DateTime.utc_now()

    {_n, ids} =
      Repo.update_all(
        from(j in Oban.Job,
          where:
            j.worker in ^@cut_jobs and j.state == "executing" and
              j.attempted_at < ^before,
          select: j.id,
          update: [
            set: [
              state: "available",
              scheduled_at: ^now,
              attempt: greatest(j.attempt - 1, 0)
            ]
          ]
        ),
        []
      )

    ids
  end

  defp catch_up(now) do
    {inserted, _released} = heal_jobless(now)
    inserted
  end

  defp heal_jobless(now) do
    waiting =
      from j in Oban.Job,
        where:
          j.worker == ^inspect(WatchTick) and j.state in @incomplete and
            fragment("?->>'watch_id'", j.args) == type(parent_as(:watch).id, :string)

    jobless =
      Repo.all(from w in Watch, as: :watch, where: w.status == :active and not exists(waiting))

    Enum.reduce(jobless, {[], []}, fn watch, {inserted, released} ->
      {watch, released} = maybe_release_stranded(watch, released)

      if watch && watch.status == :active do
        at = Enum.max([watch.next_run_at || now, now], DateTime)

        case Watches.schedule_confirmed(watch, at) do
          {:ok, _job} ->
            {[watch.id | inserted], released}

          {:error, reason} ->
            Logger.warning("Watches.Reconcile could not schedule #{watch.id}: #{inspect(reason)}")
            {inserted, released}
        end
      else
        {inserted, released}
      end
    end)
    |> then(fn {inserted, released} -> {Enum.reverse(inserted), Enum.reverse(released)} end)
  end

  defp maybe_release_stranded(%Watch{reserved: false} = watch, released), do: {watch, released}

  defp maybe_release_stranded(%Watch{reserved: true, id: id}, released) do
    drained = Governance.drained(id)

    {:ok, updated} =
      Repo.transaction(fn ->
        case Repo.one(from w in Watch, where: w.id == ^id, lock: "FOR UPDATE") do
          %Watch{reserved: true} = current ->
            Governance.resolve_reservation(current, nil, drained)

          other ->
            other
        end
      end)

    if updated && not updated.reserved,
      do: {updated, [id | released]},
      else: {updated, released}
  end

  defp vm_started_at do
    age =
      System.monotonic_time(:microsecond) -
        :erlang.convert_time_unit(:erlang.system_info(:start_time), :native, :microsecond)

    DateTime.add(DateTime.utc_now(), -age, :microsecond)
  end
end
