defmodule Ontic.Jobs.WatchTick do
  @moduledoc """
  Runs one watch's due run (ontic.runtime.session.req.watch_wake). One job
  waits per active watch (unique on its id), so a Mac that slept through
  several runs wakes the session once, and the next run counts from then.

  Until Recovery has reconciled watches since this VM started
  (`Ontic.Watches.ready?/0`) a tick snoozes 5 seconds, so no run lands in
  a session Recovery is still bringing back.

  Each tick uses short transactions. Delivery runs outside any row lock.

    1. Under the watch's row lock it ends a watch whose target is gone
       (`Ontic.Watches.gone/1`) or expires one past `expires_at`, with a
       notice to the target's live session only, puts an early job back at
       `next_run_at`, and defers a worker's run 60 seconds while every
       worker slot is busy (`Ontic.Workers.active_count/0` against
       `Ontic.Workers.cap/0`) and the worker has no live session.
    2. Before dispatching a repeat, it commits the recipient and run
       to the next job so a crash cannot free a wake still in the mailbox.
    3. After `Ontic.Watches.Deliver.watch/4`, it records the run and
       inserts the next job, or ends the watch after its last run (whose
       text says it is the last). A timeout keeps the reservation while the
       original process can still accept the call. A failed delivery waits 60, 180, then
       600 seconds and fails the watch on the fourth failure in a row. A timer
       goes on every 15 minutes until it is a day late, then the owner reads it
       under Needs you.
       While Ontic waits to restart for an update, every run waits 30 seconds.

  A run's message starts with "Watch" and carries the id
  `watch-<id>-<run>`, so it never reads as a harness command and a retry
  of the same run starts no second turn. Nothing here runs bw or polls
  GitHub.
  """
  use Oban.Worker,
    queue: :watches,
    max_attempts: 2,
    unique: [
      period: :infinity,
      keys: [:watch_id],
      states: [:available, :scheduled, :retryable]
    ]

  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ontic.{Repo, Runtime, Watches, Workers}
  alias Ontic.Agents.Rest
  alias Ontic.Watches.{Deliver, Governance, Watch}

  @error_waits [60, 180, 600]
  @worker_wait 60
  @drain_wait 30
  # A timer tries every 15 minutes until it is a day late.
  @timer_wait 900
  @move_wait 60
  # A watch set in the last turn of a chief of staff that rests now.
  @rest_wait 3600
  @timer_give_up 86_400

  @impl Oban.Worker
  def perform(%Oban.Job{id: job_id, args: %{"watch_id" => id}}) do
    if Watches.ready?(), do: {:ok, run(id, DateTime.utc_now(), job_id)}, else: {:snooze, 5}
  end

  @doc "Runs watch `id`'s tick at `now`. Returns what it did."
  @spec run(String.t(), DateTime.t()) ::
          :delivered | :failed_delivery | :deferred | :ended | :expired | :early | :skipped
  def run(id, now), do: run(id, now, nil)

  defp run(id, now, job_id) do
    drained = Governance.drained(id, job_id)

    case Repo.transaction(fn -> claim(id, now, job_id, drained) end) do
      {:ok, {:accepted, watch}} ->
        run = watch.runs_count + 1
        record(watch.id, run, {:sent, last?(watch, run, now)}, now)

      {:ok, {:failed, watch}} ->
        record(watch.id, watch.runs_count + 1, :failed, now)

      {:ok, {:deliver, watch, run}} ->
        deliver(watch, run, now)

      {:ok, {:ended, watch}} ->
        Watches.broadcast(target(watch))
        notice(watch, ended_text(watch), "ended")
        :ended

      {:ok, {:expired, watch}} ->
        Watches.broadcast(target(watch))
        notice(watch, expired_text(watch), "expired")
        :expired

      {:ok, {:held, watch}} ->
        Watches.broadcast(target(watch))
        Ontic.Attention.broadcast()
        notice(watch, held_text(watch), "held-budget")
        :deferred

      {:ok, other} ->
        other
    end
  end

  defp claim(id, now, job_id, drained) do
    watch = Repo.one(from w in Watch, where: w.id == ^id, lock: "FOR UPDATE")

    cond do
      watch == nil ->
        :skipped

      watch.status != :active ->
        Governance.resolve_reservation(watch, job_id, drained)
        :skipped

      reason = Watches.gone(watch) ->
        {:ended,
         Watches.finish!(
           Governance.resolve_reservation(watch, job_id, drained),
           :cancelled,
           reason,
           now
         )}

      watch.kind != :timer and not is_nil(watch.expires_at) and
          DateTime.compare(watch.expires_at, now) != :gt ->
        {:expired,
         Watches.finish!(
           Governance.resolve_reservation(watch, job_id, drained),
           :expired,
           :expired,
           now
         )}

      # An inbox deduplicates per session. A retry may now target a different session.
      watch.reserved and Governance.recover_accepted?(watch) ->
        {:accepted, watch}

      pending = Governance.pending_session(watch, job_id, drained) ->
        case pending do
          :gone ->
            {:failed, watch}

          recipient ->
            Governance.await_delivery(watch, recipient, now)
            :deferred
        end

      DateTime.diff(watch.next_run_at, now, :millisecond) > 1_000 ->
        cancel_stray_available(watch.id, job_id)
        schedule_or_log(watch, watch.next_run_at)
        :early

      Ontic.Ops.Quiet.draining?() ->
        put_off(watch, DateTime.add(now, @drain_wait, :second))

      Rest.resting?({watch.target_type, watch.target_id}) ->
        # It stays due, so it runs as soon as its chief is back.
        schedule_or_log(watch, DateTime.add(now, @rest_wait, :second))
        :deferred

      slots_full?(watch) ->
        put_off(watch, DateTime.add(now, @worker_wait, :second))

      true ->
        case Governance.reserve(watch, now) do
          :ok ->
            {:deliver, watch, watch.runs_count + 1}

          {:hold, at} ->
            {:held, Governance.hold(watch, at)}
        end
    end
  end

  defp wait_for_move(id, now) do
    case Repo.one(from w in Watch, where: w.id == ^id, lock: "FOR UPDATE") do
      %Watch{status: :active} = watch ->
        if watch.reserved, do: Governance.clear_pending(watch)
        watch |> Governance.release() |> put_off(DateTime.add(now, @move_wait, :second))

      _over ->
        :skipped
    end
  end

  defp put_off(watch, at) do
    watch = watch |> Ecto.Changeset.change(next_run_at: at) |> Repo.update!()
    schedule_or_log(watch, at)
    :deferred
  end

  # Resuming an ended worker takes a slot, so it waits while none is free.
  # A Recovery-idle worker already holds a DB-live slot (Runtime.live?/1 == true)
  # and must not self-starve.
  defp slots_full?(%Watch{target_type: :worker, target_id: ref}),
    do: not Runtime.live?({:worker, ref}) and Workers.active_count() >= Workers.cap()

  defp slots_full?(_watch), do: false

  defp deliver(watch, run, now) do
    last? = last?(watch, run, now)

    message = text(watch, run, last?) <> expiry_note(watch, run, now, last?) <> late(watch, now)

    prepare = fn id, pid -> Governance.prepare_delivery(watch, id, pid, now) end

    case Deliver.watch(watch, message, "watch-#{watch.id}-#{run}", prepare) do
      {:error, :pending} ->
        :deferred

      # Its thread is on the way to another machine. That is no failure of the watch.
      {:error, :moving} ->
        {:ok, result} = Repo.transaction(fn -> wait_for_move(watch.id, now) end)
        result

      {:error, :stopped} ->
        record(watch.id, run, :stopped, now)

      {:error, :rescheduled} ->
        record(watch.id, run, :rescheduled, now)

      :ok ->
        record(watch.id, run, {:sent, last?}, now)

      {:error, {:timeout, recipient}} ->
        record(watch.id, run, {:timeout, recipient}, now)

      {:error, _reason} ->
        record(watch.id, run, :failed, now)
    end
  end

  # A changed report can still restore the original interval after delivery.
  defp last?(%Watch{kind: :timer}, _run, _now), do: true

  defp last?(watch, run, now) do
    (not is_nil(watch.max_runs) and run >= watch.max_runs) or
      (not is_nil(watch.expires_at) and
         DateTime.compare(DateTime.add(now, watch.interval_seconds), watch.expires_at) != :lt)
  end

  defp expiry_note(%Watch{expires_at: %DateTime{} = expiry} = watch, run, now, false) do
    quiet = %{watch | quiet_streak: watch.quiet_streak + 1}

    if DateTime.compare(next_at(quiet, run, now), expiry) == :eq,
      do: " This is its last run unless you report a change before it expires.",
      else: ""
  end

  defp expiry_note(_, _, _, _), do: ""

  # copy: agent
  defp late(watch, now) do
    minutes = if due = Watches.due_at(watch), do: DateTime.diff(now, due, :minute), else: 0

    cond do
      minutes < 1 -> ""
      minutes < 120 -> " It is #{minutes} #{if minutes == 1, do: "minute", else: "minutes"} late."
      minutes < 2880 -> " It is #{div(minutes, 60)} hours late."
      true -> " It is #{div(minutes, 1440)} days late."
    end
  end

  defp next_at(watch, run, now) do
    wait =
      if watch.changed_run == run, do: watch.interval_seconds, else: Watches.wait(watch, run + 1)

    at = DateTime.add(now, wait, :second)
    if watch.expires_at && DateTime.after?(at, watch.expires_at), do: watch.expires_at, else: at
  end

  @doc false
  def record(id, run, result, now) do
    {:ok, watch} =
      Repo.transaction(fn ->
        case Repo.one(from w in Watch, where: w.id == ^id, lock: "FOR UPDATE") do
          %Watch{runs_count: count} = w when count < run ->
            settled = settle(w, run, result, now)

            if w.reserved and not settled.reserved do
              Governance.clear_pending(w)
              if settled.status != :active, do: Watches.cancel_jobs([id])
            end

            settled

          other ->
            other
        end
      end)

    if watch, do: Watches.broadcast(target(watch))

    cond do
      watch && watch.runs_count >= run -> :delivered
      result == :stopped -> :skipped
      result == :rescheduled -> :early
      match?({:timeout, _}, result) -> :deferred
      true -> :failed_delivery
    end
  end

  # Cancellation can win the row lock while the delivery is in flight.
  defp settle(watch, run, {:timeout, recipient}, now) do
    if Governance.recover_accepted?(watch),
      do: settle(watch, run, {:sent, last?(watch, run, now)}, now),
      else: Governance.await_delivery(watch, recipient, now)
  end

  defp settle(watch, run, reason, now) when reason in [:stopped, :rescheduled] do
    if Governance.recover_accepted?(watch) do
      settle(watch, run, {:sent, last?(watch, run, now)}, now)
    else
      watch = Governance.release(watch)

      if reason == :rescheduled and watch.status == :active,
        do: schedule_or_log(watch, watch.next_run_at)

      watch
    end
  end

  defp settle(watch, run, :failed, now) do
    if Governance.recover_accepted?(watch) do
      settle(watch, run, {:sent, last?(watch, run, now)}, now)
    else
      watch = Governance.release(watch)

      if watch.status == :active, do: missed(watch, now), else: watch
    end
  end

  defp settle(%Watch{status: :active} = watch, run, {:sent, last?}, now),
    do: ran(watch, run, last?, now)

  defp settle(watch, run, {:sent, _}, now) do
    watch
    |> Ecto.Changeset.change(reserved: false, runs_count: run, last_run_at: now)
    |> Repo.update!()
  end

  defp ran(watch, run, last?, now) do
    changes =
      Map.merge(Governance.outcome(watch, run, now), %{
        runs_count: run,
        last_run_at: now,
        consecutive_errors: 0
      })

    if last? do
      reason =
        if not is_nil(watch.max_runs) and run >= watch.max_runs, do: :max_runs, else: :expired

      status = if reason == :max_runs, do: :done, else: :expired

      watch
      |> Ecto.Changeset.change(
        Map.merge(changes, %{status: status, end_reason: reason, ended_at: now})
      )
      |> Repo.update!()
    else
      at = next_at(struct!(watch, changes), run, now)
      watch = watch |> Ecto.Changeset.change(Map.put(changes, :next_run_at, at)) |> Repo.update!()
      schedule_or_log(watch, at)
      watch
    end
  end

  defp missed(%Watch{consecutive_errors: errors} = watch, now) when errors >= 3 do
    due = Watches.due_at(watch)

    cond do
      is_nil(due) ->
        Watches.finish!(watch, :failed, :errors, now)

      DateTime.diff(now, due) < @timer_give_up ->
        try_again(watch, errors, @timer_wait, now)

      # An agent may sleep until its timer, so a timer never fails in silence.
      true ->
        Ontic.Pending.undelivered(
          "watch-#{watch.id}",
          "The timer \"#{watch.label}\" could not reach the agent that set it.",
          watch.created_by_session_id
        )

        Watches.finish!(watch, :failed, :errors, now)
    end
  end

  defp missed(%Watch{consecutive_errors: errors} = watch, now),
    do: try_again(watch, errors + 1, Enum.at(@error_waits, errors), now)

  defp try_again(watch, errors, wait, now) do
    at = DateTime.add(now, wait, :second)

    watch =
      watch
      |> Ecto.Changeset.change(consecutive_errors: errors, next_run_at: at)
      |> Repo.update!()

    schedule_or_log(watch, at)
    watch
  end

  defp schedule_or_log(watch, at) do
    case Watches.schedule_confirmed(watch, at) do
      {:ok, _job} ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "Watch #{watch.id} next tick schedule contended (#{inspect(reason)}); ReliabilitySweep will recover"
        )

        :ok
    end
  end

  defp cancel_stray_available(watch_id, current_job_id) do
    query =
      from j in Oban.Job,
        where:
          j.worker == ^inspect(__MODULE__) and j.state == "available" and
            fragment("?->>'watch_id'", j.args) == ^to_string(watch_id) and
            is_nil(fragment("?->>'pending_session'", j.args))

    query = if current_job_id, do: from(j in query, where: j.id != ^current_job_id), else: query
    Oban.cancel_all_jobs(query)
  end

  # Only a live session hears why its watch ended; nothing wakes for it.
  defp notice(watch, text, suffix) do
    from = %{
      session_id: watch.created_by_session_id,
      via: "watches",
      watch_domain: watch.domain,
      watch_label: watch.label
    }

    _ = Deliver.if_live(target(watch), text, from, "watch-#{watch.id}-#{suffix}")
    :ok
  end

  defp target(%Watch{target_type: type, target_id: id}), do: {type, id}

  @doc "The text of `watch`'s run `run`; `last?` says the watch ends after it."
  @spec text(Watch.t(), pos_integer(), boolean()) :: String.t()
  # copy: agent
  def text(%Watch{kind: :timer} = watch, _run, _last?),
    do:
      "Watch \"#{watch.label}\": the time you set is up. Check on it now." <>
        prompt_line(watch) <> stop_line(watch)

  # copy: agent
  def text(watch, run, last?) do
    "Watch \"#{watch.label}\": run #{Watches.progress(watch, run)}. Check on it now." <>
      held_line(watch.held) <>
      prompt_line(watch) <>
      check_in_line(watch) <>
      stop_line(watch) <>
      if(last?,
        do:
          " This is its last run, so the watch ends after it. Set a new one with watches_create if you still need to check back.",
        else: ""
      )
  end

  defp check_in_line(%Watch{backoff: :none}), do: ""

  defp check_in_line(_watch),
    do: " Call watches_check_in with result changed or quiet. No report counts as quiet."

  defp prompt_line(%Watch{prompt: prompt}) when is_binary(prompt) and prompt != "",
    do: " Instructions: #{prompt}"

  defp prompt_line(_watch), do: ""

  # copy: agent
  defp held_text(watch),
    do:
      "Watch \"#{watch.label}\" waits because this chat, thread or worker reached the owner's limit of wakes a day. It goes on by itself."

  # copy: agent
  defp held_line(:budget), do: " It waited for the owner's limit of wakes a day."
  defp held_line(_held), do: ""

  # copy: agent
  defp stop_line(%Watch{stop_condition: nil}), do: ""

  # copy: agent
  defp stop_line(watch),
    do:
      " Stop when: #{watch.stop_condition}. Once that holds, call watches_cancel with id #{watch.id}."

  # copy: agent
  defp ended_text(watch),
    do:
      "Watch \"#{watch.label}\" ended because #{Watches.why(watch.end_reason)}, so it will not wake you again."

  # copy: agent
  defp expired_text(watch),
    do:
      "Watch \"#{watch.label}\" expired after #{Watches.progress(watch, watch.runs_count)} runs, so it will not wake you again. Set a new one with watches_create if you still need it."
end
