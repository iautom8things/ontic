defmodule Ontic.Schedules.Reconcile do
  @moduledoc """
  Puts every routine back on its tick at boot (ontic.schedules.req.boot).
  Recovery calls `boot/1` right after `Ontic.Watches.Reconcile.boot/1`:

    * it deletes routines marked deleted more than a day ago, past any Undo;
    * it makes each tick the stopped VM left executing available again,
      with its attempt given back;
    * for each enabled routine with no tick waiting, a slot missed by up to
      two hours runs once, as it would have; a slot missed by more records
      one skipped run, "Missed while this machine was off", and the routine
      waits for its next slot. It never runs more than one catch-up.

  A tick that did wait in the database through the outage is held to the
  same two hours by `Ontic.Jobs.ScheduleTick` when it runs.
  """
  import Ecto.Query, only: [from: 2]
  import Ontic.Repo.Dialect, only: [greatest: 2]

  alias Ontic.{Repo, Schedules}
  alias Ontic.Jobs.ScheduleTick
  alias Ontic.Schedules.{Run, Schedule}

  @incomplete ~w(available scheduled executing retryable)
  @catch_up_seconds 2 * 3600
  @prune_seconds 86_400
  @missed "Missed while this machine was off"

  @doc "Why a run late past the catch-up window was skipped."
  @spec missed() :: String.t()
  def missed, do: @missed

  @doc "Whether a slot at `at` is past the two-hour catch-up window at `now`."
  @spec late?(DateTime.t(), DateTime.t()) :: boolean()
  def late?(at, now), do: DateTime.diff(now, at) > @catch_up_seconds

  @doc """
  Reconciles routines. Options: `:before` (default: when this VM started)
  and `:now`. Returns what it did.
  """
  @spec boot(keyword()) :: %{
          pruned: non_neg_integer(),
          requeued: [integer()],
          reclaimed: [String.t()],
          caught_up: [String.t()],
          missed: [String.t()],
          scheduled: [String.t()]
        }
  def boot(opts \\ []) do
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    before = Keyword.get_lazy(opts, :before, &vm_started_at/0)

    %{pruned: prune(now), requeued: requeue(before), reclaimed: reclaim_unfinished(now)}
    |> Map.merge(catch_up(now))
  end

  @doc "Periodic sweep hook: reclaims unfinished runs and ensures every enabled routine has a tick."
  @spec sweep(DateTime.t()) :: %{
          reclaimed: [String.t()],
          caught_up: [String.t()],
          missed: [String.t()],
          scheduled: [String.t()]
        }
  def sweep(now \\ DateTime.utc_now()) do
    %{reclaimed: reclaim_unfinished(now)}
    |> Map.merge(catch_up(now))
  end

  defp prune(now) do
    cutoff = DateTime.add(now, -@prune_seconds, :second)
    {n, _} = Repo.delete_all(from s in Schedule, where: s.deleted_at < ^cutoff)
    n
  end

  defp requeue(before) do
    now = DateTime.utc_now()

    {_n, ids} =
      Repo.update_all(
        from(j in Oban.Job,
          where:
            j.worker == ^inspect(ScheduleTick) and j.state == "executing" and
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

  # Re-enqueues any run that was inserted before delivery and interrupted by a
  # crash/restart (finished_at IS NULL and no live ScheduleTick job exists).
  defp reclaim_unfinished(now) do
    unfinished =
      Repo.all(
        from r in Run,
          join: s in Schedule,
          on: s.id == r.schedule_id,
          where: is_nil(r.finished_at) and r.status != :skipped,
          select: {r, s}
      )

    Enum.reduce(unfinished, [], fn {run, schedule}, acc ->
      slot = run_slot(run)
      trigger = Atom.to_string(run.trigger)

      has_live_job? =
        Repo.exists?(
          from j in Oban.Job,
            where:
              j.worker == ^inspect(ScheduleTick) and j.state in @incomplete and
                fragment("?->>'schedule_id' = ?", j.args, ^schedule.id) and
                fragment("?->>'slot' = ?", j.args, ^slot)
        )

      cond do
        has_live_job? ->
          acc

        is_nil(schedule.deleted_at) and (run.trigger == :manual or schedule.enabled) and
            not late?(run.scheduled_for || run.started_at, now) ->
          _ = Schedules.enqueue_slot(schedule.id, slot, trigger, now)
          [run.id | acc]

        true ->
          run
          |> Ecto.Changeset.change(
            status: :failed,
            error: "Interrupted before delivery.",
            finished_at: now
          )
          |> Repo.update!()

          acc
      end
    end)
  end

  defp run_slot(%Run{trigger: :manual, id: id}), do: "manual-" <> id
  defp run_slot(%Run{trigger: :scheduled, scheduled_for: at}), do: Schedules.slot(at)

  defp catch_up(now) do
    waiting =
      from j in Oban.Job,
        where:
          j.worker == ^inspect(ScheduleTick) and j.state in @incomplete and
            fragment("?->>'schedule_id'", j.args) == type(parent_as(:schedule).id, :string) and
            fragment("?->>'trigger' = 'scheduled'", j.args)

    from(s in Schedule,
      as: :schedule,
      where: s.enabled and is_nil(s.deleted_at) and not exists(waiting)
    )
    |> Repo.all()
    |> Enum.reduce(%{caught_up: [], missed: [], scheduled: []}, fn schedule, acc ->
      {key, _} = reconcile(schedule, now)
      Map.update!(acc, key, &[schedule.id | &1])
    end)
  end

  # A slot still ahead, or none yet, gets its tick; one up to two hours
  # late runs once; an older one is recorded as missed.
  defp reconcile(%Schedule{next_run_at: nil} = schedule, now),
    do: {:scheduled, Repo.transaction(fn -> Schedules.reschedule!(schedule, now) end)}

  defp reconcile(%Schedule{next_run_at: at} = schedule, now) do
    cond do
      DateTime.compare(at, now) != :lt -> {:scheduled, Schedules.enqueue(schedule)}
      late?(at, now) -> {:missed, missed!(schedule, now)}
      true -> {:caught_up, Schedules.enqueue(schedule)}
    end
  end

  defp missed!(%Schedule{} = schedule, now) do
    run_id = Ecto.UUID.generate(version: 7)

    Repo.transaction(fn ->
      Repo.insert_all(
        Run,
        [
          %{
            id: run_id,
            schedule_id: schedule.id,
            trigger: :scheduled,
            scheduled_for: schedule.next_run_at,
            status: :skipped,
            error: @missed,
            message_id: Run.message_id(run_id),
            started_at: now,
            finished_at: now,
            inserted_at: now,
            updated_at: now
          }
        ],
        on_conflict: :nothing
      )

      Schedules.reschedule!(schedule, now)
    end)

    Schedules.prune_runs(schedule.id)
  end

  defp vm_started_at do
    age =
      System.monotonic_time(:microsecond) -
        :erlang.convert_time_unit(:erlang.system_info(:start_time), :native, :microsecond)

    DateTime.add(DateTime.utc_now(), -age, :microsecond)
  end
end
