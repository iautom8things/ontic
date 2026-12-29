defmodule Ontic.Jobs.ScheduleTick do
  @moduledoc """
  Runs one slot of a routine (ontic.schedules.req.tick) on the watches
  queue. Its args name the routine, the slot (the scheduled time, or
  `manual-<run id>` for Run now) and the trigger; it is unique on routine
  and slot.

  A scheduled tick runs only while its routine is enabled, not deleted and
  still due at that slot; anything else was moved or paused, and the tick
  ends quietly. In one transaction it inserts the run row (one per slot,
  by the schedule_runs_one_per_slot index, so a slot never runs twice),
  moves `next_run_at` to the next slot after now and inserts that tick,
  so a run that fails or is skipped never stops the routine. The domain
  rule is asked again here: a routine it now forbids records a skipped
  run that names the rule and sends nothing. A slot more than two hours
  late, whose tick waited in the database while the Mac was off or
  asleep, records the same skipped run as boot does ("Missed while this
  machine was off"). Ticks wait for Recovery, as watch ticks do.

  Delivery runs after that transaction, outside any row lock: the prompt
  goes to the routine's own thread or the agent's main chat
  (`Ontic.Schedules.Target`) through `Ontic.Watches.Deliver.to_target/4`,
  with the stable message id `sched-<run id>`, so a retried tick starts no
  second turn. It carries `via: "schedules"`, which the inbox stamps as the
  owner's routine. A refusal while Ontic drains for an update is no answer:
  the tick waits and asks again.
  """
  use Oban.Worker,
    queue: :watches,
    max_attempts: 3,
    unique: [
      period: :infinity,
      keys: [:schedule_id, :slot],
      states: [:available, :scheduled, :executing, :retryable]
    ]

  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ontic.{Repo, Schedules, Watches}
  alias Ontic.Agents.Rest
  alias Ontic.Evals.Sweeps
  alias Ontic.Ops.Quiet
  alias Ontic.Schedules.{Reconcile, Run, Schedule, Target}
  alias Ontic.Watches.Deliver

  @drain_seconds 30

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"schedule_id" => id, "slot" => slot} = args} = job) do
    if Watches.ready?() do
      trigger = Map.get(args, "trigger", "scheduled")
      final? = job.attempt >= job.max_attempts

      case execute(id, slot, trigger, DateTime.utc_now(), final?) do
        {:retry, reason} -> {:error, reason}
        {:snooze, seconds} -> {:snooze, seconds}
        status -> {:ok, status}
      end
    else
      {:snooze, 5}
    end
  end

  @doc "Runs routine `id`'s `slot` at `now`. Returns what it did, or how long to wait."
  @spec run(String.t(), String.t(), String.t(), DateTime.t()) ::
          :sent | :failed | :skipped | :discarded | {:snooze, pos_integer()}
  def run(id, slot, trigger, now), do: execute(id, slot, trigger, now, true)

  defp execute(id, slot, trigger, now, final?) do
    case Repo.transaction(fn -> claim(id, slot, trigger, now) end) do
      {:ok, {:deliver, schedule, run}} ->
        result = deliver(schedule, run, now, final?)
        finish(schedule)
        result

      {:ok, {:skipped, schedule}} ->
        finish(schedule)
        :skipped

      {:ok, :discarded} ->
        :discarded
    end
  end

  defp claim(id, slot, trigger, now) do
    schedule = Repo.one(from s in Schedule, where: s.id == ^id, lock: "FOR UPDATE")

    case reclaim_unfinished(schedule, slot, trigger, now) do
      {:reclaimed, outcome} ->
        outcome

      :none ->
        with %Schedule{} <- schedule,
             {:ok, run} <- due(schedule, slot, trigger) do
          if trigger == "scheduled", do: advance!(schedule, now)

          case skip_reason(schedule, run, now) do
            nil ->
              # Mark unfinished until delivery confirms (status: :failed with
              # finished_at: nil avoids a fake :sent row if BEAM crashes mid-delivery).
              insert_run(run, :failed, "Delivery pending.", now, &{:deliver, schedule, &1})

            reason ->
              insert_run(run, :skipped, reason, now, fn _run -> {:skipped, schedule} end)
          end
        else
          _not_due -> :discarded
        end
    end
  end

  defp reclaim_unfinished(nil, _slot, _trigger, _now), do: :none

  defp reclaim_unfinished(%Schedule{deleted_at: %DateTime{}}, _slot, _trigger, _now), do: :none

  defp reclaim_unfinished(%Schedule{} = schedule, slot, trigger, now) do
    case find_unfinished_run(schedule.id, slot, trigger) do
      nil ->
        :none

      %Run{} = existing ->
        if trigger == "scheduled" and not schedule.enabled do
          update_run(existing,
            status: :failed,
            error: "Routine was paused before delivery.",
            finished_at: now
          )

          {:reclaimed, :discarded}
        else
          case skip_reason(schedule, existing, now) do
            nil ->
              {:reclaimed, {:deliver, schedule, existing}}

            reason ->
              update_run(existing, status: :skipped, error: reason, finished_at: now)
              {:reclaimed, {:skipped, schedule}}
          end
        end
    end
  end

  defp find_unfinished_run(schedule_id, "manual-" <> run_id, "manual") do
    case Ecto.UUID.cast(run_id) do
      {:ok, uuid} ->
        Repo.one(
          from r in Run,
            where:
              r.id == ^uuid and r.schedule_id == ^schedule_id and r.trigger == :manual and
                is_nil(r.finished_at) and r.status != :skipped,
            lock: "FOR UPDATE"
        )

      :error ->
        nil
    end
  end

  defp find_unfinished_run(schedule_id, slot, "scheduled") do
    case DateTime.from_iso8601(slot) do
      {:ok, at, 0} ->
        Repo.one(
          from r in Run,
            where:
              r.schedule_id == ^schedule_id and r.trigger == :scheduled and
                r.scheduled_for == ^at and is_nil(r.finished_at) and r.status != :skipped,
            lock: "FOR UPDATE"
        )

      _ ->
        nil
    end
  end

  defp find_unfinished_run(_schedule_id, _slot, _trigger), do: nil

  # A scheduled slot more than two hours late (its tick waited in the
  # database while the Mac was off or asleep) is missed, as at boot; else
  # a profile that is off decides.
  defp skip_reason(schedule, %{scheduled_for: %DateTime{} = at}, now) do
    if Reconcile.late?(at, now),
      do: Reconcile.missed(),
      else: refusal(schedule)
  end

  defp skip_reason(schedule, _manual, _now), do: refusal(schedule)

  defp refusal(%Schedule{agent_id: agent_id}) do
    agent = Schedules.agent(agent_id)

    if Rest.machine(agent) do
      Rest.refusal(agent)
    else
      case Schedules.place(agent_id) do
        {:ok, _place} -> nil
        {:error, {:refused, rule}} -> rule
      end
    end
  end

  # The run a tick may record: a scheduled slot still due, or a manual one.
  defp due(%Schedule{deleted_at: %DateTime{}}, _slot, _trigger), do: :discard

  defp due(%Schedule{} = schedule, "manual-" <> run_id, "manual") do
    {:ok, %{id: run_id, schedule_id: schedule.id, trigger: :manual, scheduled_for: nil}}
  end

  defp due(%Schedule{enabled: true, next_run_at: %DateTime{} = at} = schedule, slot, "scheduled") do
    if Schedules.slot(at) == slot do
      {:ok,
       %{
         id: Ecto.UUID.generate(version: 7),
         schedule_id: schedule.id,
         trigger: :scheduled,
         scheduled_for: at
       }}
    else
      :discard
    end
  end

  defp due(_schedule, _slot, _trigger), do: :discard

  # The next slot after now, and its tick, in the same transaction. A tick
  # Oban runs a moment early still moves past its own slot.
  defp advance!(%Schedule{next_run_at: slot} = schedule, now) do
    next = Schedules.next_slot(schedule, Enum.max([now, slot], DateTime))
    schedule = schedule |> Ecto.Changeset.change(next_run_at: next) |> Repo.update!()

    case Schedules.enqueue_confirmed(schedule) do
      {:ok, _job} ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "routine #{schedule.id} next tick enqueue contended (#{inspect(reason)}); ReliabilitySweep will recover"
        )

        :ok
    end
  end

  defp insert_run(run, status, error, now, then) do
    row =
      Map.merge(run, %{
        status: status,
        error: error,
        message_id: Run.message_id(run.id),
        started_at: now,
        finished_at: if(status == :skipped, do: now),
        inserted_at: now,
        updated_at: now
      })

    case Repo.insert_all(Run, [row], on_conflict: :nothing, returning: true) do
      {1, [run]} -> then.(run)
      {0, []} -> :discarded
    end
  end

  # A sweep's routine starts its next change and wakes no agent.
  defp deliver(%Schedule{} = schedule, %Run{} = run, now, final?) do
    case Sweeps.of_routine(schedule.id) do
      nil -> prompt(schedule, run, now, final?)
      sweep -> sweep(sweep, run, now)
    end
  end

  defp sweep(sweep, run, now) do
    {status, error} =
      case Sweeps.run(sweep) do
        :started -> {:sent, nil}
        :nothing -> {:skipped, "Nothing new to try."}
        {:error, reason} -> {:failed, Sweeps.why(reason)}
      end

    if status == :sent,
      do: sent(run, error: error, finished_at: now),
      else: update_run(run, status: status, error: error, finished_at: now)

    status
  end

  defp prompt(schedule, run, now, final?) do
    from = %{via: "schedules", name: schedule.name, trigger: run.trigger}

    result =
      with {:ok, target} <- Target.fetch(schedule),
           :ok <- Deliver.to_target(target, schedule.prompt, from, run.message_id) do
        {:ok, target}
      end

    case result do
      {:ok, target} ->
        sent(run,
          error: nil,
          thread_id: thread_of(target),
          session_id: Deliver.live(target),
          finished_at: now
        )

        :sent

      # The run stays open while its thread is on the way to another machine.
      {:error, :moving} ->
        {:snooze, 60}

      {:error, reason} ->
        # The run stays open (finished_at nil), so the tick after the drain takes it up.
        if Quiet.draining?(),
          do: {:snooze, @drain_seconds},
          else: undelivered(schedule, run, reason, now, final?)
    end
  end

  defp undelivered(schedule, run, reason, now, final?) do
    Logger.warning(
      "routine #{schedule.id} run #{run.id} not delivered (final?=#{final?}): #{inspect(reason)}"
    )

    name = (Schedules.agent(schedule.agent_id) || %{name: "the agent"}).name
    error = "Ontic could not hand the prompt to #{name}."

    if not final? and not permanent_error?(reason) do
      # Leave finished_at nil so Oban's retry reclaims this exact run idempotently.
      update_run(run, status: :failed, error: error)
      {:retry, reason}
    else
      update_run(run, status: :failed, error: error, finished_at: now)
      :failed
    end
  end

  defp permanent_error?(reason) when reason in [:gone, :archived], do: true
  defp permanent_error?({:refused, _}), do: true
  defp permanent_error?(_), do: false

  # A run is sent once, however often its tick tried, so here it counts.
  defp sent(run, changes) do
    {:ok, _run} =
      Repo.transaction(fn ->
        Repo.update_all(from(s in Schedule, where: s.id == ^run.schedule_id),
          inc: [runs_count: 1]
        )

        update_run(run, [status: :sent] ++ changes)
      end)
  end

  defp update_run(run, changes), do: run |> Ecto.Changeset.change(changes) |> Repo.update!()

  defp thread_of({:thread, id}), do: id
  defp thread_of(_target), do: nil

  defp finish(%Schedule{id: id}) do
    Schedules.prune_runs(id)
    Schedules.broadcast(id)
  end
end
