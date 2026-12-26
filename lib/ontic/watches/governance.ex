defmodule Ontic.Watches.Governance do
  @moduledoc """
  Counts the repeating wakes of a day for each chat, thread or worker, holds one
  that goes over the owner's limit (`watch_daily_cap`, off unless they set it) and
  records how each ended.
  """
  import Ecto.Query
  import Ontic.Repo.Dialect, only: [json_text: 2]

  require Logger

  alias Ontic.{House, Repo, Runtime, Settings, Watches}
  alias Ontic.Jobs.WatchTick
  alias Ontic.Runtime.Inbox.Row
  alias Ontic.Sessions.{Session, Turn}
  alias Ontic.Watches.{Deliver, Watch}

  @min_interval 15
  @quiet_backoff_after 10
  # A held watch looks again this often, so a new limit works without a restart.
  @recheck_seconds 300

  defp budget_lock(%Watch{target_type: type, target_id: id}),
    do: "watch_daily_budget:#{type}:#{id}"

  @doc "How often a day watches may wake one chat, thread or worker, or nil without a limit."
  @spec daily_cap() :: pos_integer() | nil
  def daily_cap do
    case Settings.limit(:watch_daily_cap) do
      0 -> nil
      cap -> cap
    end
  end

  @doc "How often `watch` woke its chat, thread or worker today."
  @spec wakes_today(Watch.t(), DateTime.t()) :: non_neg_integer()
  def wakes_today(%Watch{} = watch, now \\ DateTime.utc_now()),
    do: if(watch.budget_until == midnight(now), do: watch.budget_count, else: 0)

  @doc "The most wakes one chat, thread or worker had from its watches today."
  @spec most_wakes_today(DateTime.t()) :: non_neg_integer()
  def most_wakes_today(now \\ DateTime.utc_now()) do
    Repo.all(
      from w in Watch,
        where: w.budget_until == ^midnight(now),
        group_by: [w.target_type, w.target_id],
        select: sum(w.budget_count)
    )
    |> Enum.max(fn -> 0 end)
  end

  @doc "Minimum watch interval in seconds (15s)."
  def min_interval, do: @min_interval

  @doc "Number of consecutive quiet wakes before exponential backoff engages (10)."
  def quiet_backoff_after, do: @quiet_backoff_after

  def midnight(now) do
    now = DateTime.truncate(now, :second)

    DateTime.add(now, House.until_midnight(now))
    |> DateTime.to_unix(:microsecond)
    |> DateTime.from_unix!(:microsecond)
  end

  # A retry of the same run after a crash owns its original reservation.
  def reserve(%Watch{kind: :timer}, _now), do: :ok

  def reserve(%Watch{reserved: true} = watch, now) do
    if watch.budget_until == midnight(now), do: :ok, else: reserve(release(watch), now)
  end

  def reserve(watch, now) do
    until = midnight(now)
    Repo.advisory_lock!(budget_lock(watch))

    {used, reserved} =
      Repo.one(
        from w in Watch,
          where:
            w.budget_until == ^until and w.target_type == ^watch.target_type and
              w.target_id == ^watch.target_id,
          select: {coalesce(sum(w.budget_count), 0), filter(count(w.id), w.reserved)}
      )

    cap = daily_cap()

    cond do
      cap && used - reserved >= cap ->
        {:hold, Enum.min([DateTime.add(now, @recheck_seconds), until], DateTime)}

      cap && used >= cap ->
        # A delivery still in flight can refund its wake.
        {:hold, Enum.min([DateTime.add(now, 60), until], DateTime)}

      true ->
        count = if watch.budget_until == until, do: watch.budget_count, else: 0
        update!(watch, budget_until: until, budget_count: count + 1, reserved: true)
        :ok
    end
  end

  def hold(watch, at) do
    watch = update!(watch, held: :budget, next_run_at: at)

    case Watches.schedule_confirmed(watch, at) do
      {:ok, _} ->
        watch

      {:error, err} ->
        Logger.warning("Watch #{watch.id} hold schedule contended: #{inspect(err)}")
        watch
    end
  end

  # Take the same locks as a claim: the affected watch rows before the budget.
  def finish_all(query, changes) do
    drained =
      Map.new(Repo.all(from w in query, where: w.reserved, select: w.id), &{&1, drained(&1)})

    {:ok, count} =
      Repo.transaction(fn ->
        {count, watches} =
          Repo.update_all(
            from(w in query,
              select:
                struct(w, [
                  :id,
                  :reserved,
                  :target_type,
                  :target_id,
                  :budget_until,
                  :budget_count,
                  :runs_count,
                  :status,
                  :domain,
                  :kind
                ])
            ),
            set: changes
          )

        Enum.each(watches, &resolve_reservation(&1, nil, drained[&1.id]))
        count
      end)

    count
  end

  def resolve_reservation(%Watch{reserved: false} = watch, _current_job, _drained), do: watch

  def resolve_reservation(watch, current_job, drained) do
    Repo.advisory_lock!(budget_lock(watch))

    executing = executing?(watch.id, current_job)
    pending = pending_session(watch, current_job, drained)

    cond do
      recover_accepted?(watch) ->
        clear_pending(watch)
        update!(watch, reserved: false)

      is_map(pending) ->
        await_delivery(watch, pending, DateTime.utc_now())

      executing ->
        watch

      true ->
        clear_pending(watch)
        release(watch)
    end
  end

  @doc "Whether the next unrecorded run reached a live recipient or was delivered."
  def accepted?(watch) do
    run = watch.runs_count + 1
    message_id = "watch-#{watch.id}-#{run}"

    Repo.exists?(
      from r in Row,
        join: s in Session,
        on: s.id == r.session_id,
        where:
          r.message_id == ^message_id and r.via == "watches" and
            (not is_nil(r.delivered_at) or s.status != :ended)
    ) or
      Repo.exists?(from t in Turn, where: t.watch_id == ^watch.id and t.watch_run == ^run)
  end

  def recover_accepted?(watch) do
    if accepted?(watch) do
      Deliver.restore({watch.target_type, watch.target_id})
      true
    else
      false
    end
  end

  # Commit the recipient before the call can enter its mailbox. Both timers and
  # repeating watches re-verify under FOR UPDATE that the watch is still active
  # and due, preventing a replaced/cancelled watch from firing mid-delivery.
  def prepare_delivery(%Watch{kind: :timer} = watch, _id, _pid, now) do
    {:ok, result} =
      Repo.transaction(fn ->
        current = Repo.one(from w in Watch, where: w.id == ^watch.id, lock: "FOR UPDATE")

        cond do
          is_nil(current) or current.status != :active ->
            {:error, :stopped}

          current.runs_count != watch.runs_count ->
            {:error, :pending}

          DateTime.diff(current.next_run_at, now, :millisecond) > 1_000 ->
            {:error, :rescheduled}

          true ->
            :ok
        end
      end)

    result
  end

  def prepare_delivery(watch, id, pid, now) do
    {:ok, result} =
      Repo.transaction(fn ->
        current = Repo.one(from w in Watch, where: w.id == ^watch.id, lock: "FOR UPDATE")

        cond do
          is_nil(current) or current.status != :active ->
            {:error, :stopped}

          current.runs_count != watch.runs_count or not current.reserved ->
            {:error, :pending}

          DateTime.diff(current.next_run_at, now, :millisecond) > 1_000 ->
            {:error, :rescheduled}

          is_nil(pid) ->
            :ok

          Repo.exists?(pending_jobs(current)) or accepted?(current) ->
            {:error, :pending}

          true ->
            case persist_await_delivery(current, recipient(id, pid), now) do
              {:ok, _watch} -> :ok
              {:error, :conflict_locked} -> {:error, :pending}
            end
        end
      end)

    result
  end

  defp pending_jobs(watch) do
    from j in Oban.Job,
      where:
        j.worker == ^inspect(WatchTick) and
          j.state in ["available", "scheduled", "executing", "retryable"] and
          fragment("?->>'watch_id'", j.args) == ^watch.id and
          json_text(j.args, "pending_run") == ^to_string(watch.runs_count + 1)
  end

  def clear_pending(watch) do
    Repo.update_all(pending_jobs(watch), set: [args: %{"watch_id" => watch.id}])
  end

  @doc """
  Asks the recipient of a pending wake to work through its mailbox. Call it
  before the transaction that settles the watch, since the answer can take
  250 ms. Returns the run and recipient that answered, or nil.
  """
  def drained(id, job_id \\ nil) do
    # A barrier cannot rule out a sender that has yet to enqueue its call.
    # After the sender exits, only a stalled mailbox remains uncertain.
    with %Watch{reserved: true} = watch <- Repo.get(Watch, id),
         %{"id" => session_id} = recipient <- pending_recipient(watch),
         pid when is_pid(pid) <- Runtime.whereis(session_id),
         true <- recipient == recipient(session_id, pid) and not executing?(id, job_id),
         answer when answer != {:error, :timeout} <- Runtime.watch_barrier(pid) do
      {watch.runs_count, recipient}
    else
      _ -> nil
    end
  end

  defp pending_recipient(watch) do
    Repo.one(
      from j in pending_jobs(watch),
        select: type(fragment("(?->'pending_session')", j.args), :map),
        limit: 1
    )
  end

  def pending_session(%Watch{reserved: false}, _job_id, _drained), do: nil

  # A live recipient that `drained/2` did not hear from stays pending.
  def pending_session(watch, job_id, drained) do
    case pending_recipient(watch) do
      nil ->
        nil

      %{"id" => id} = recipient ->
        pid = Runtime.whereis(id)

        cond do
          is_nil(pid) or recipient != recipient(id, pid) -> :gone
          executing?(watch.id, job_id) -> recipient
          drained == {watch.runs_count, recipient} -> :gone
          true -> recipient
        end
    end
  end

  defp recipient(id, pid) do
    %{
      "id" => id,
      "boot" => Ontic.Application.boot_id(),
      "pid" => List.to_string(:erlang.pid_to_list(pid))
    }
  end

  def await_delivery(watch, {id, pid}, now), do: await_delivery(watch, recipient(id, pid), now)

  def await_delivery(watch, recipient, now) do
    case persist_await_delivery(watch, recipient, now) do
      {:ok, updated} ->
        updated

      {:error, :conflict_locked} ->
        at = DateTime.add(now, 60)

        Logger.warning(
          "Watch #{watch.id} delivery check schedule contended on unique lock; deferring"
        )

        if watch.status == :active, do: update!(watch, next_run_at: at), else: watch
    end
  end

  defp persist_await_delivery(watch, recipient, now) do
    at = DateTime.add(now, 60)
    args = %{"pending_session" => recipient, "pending_run" => watch.runs_count + 1}

    case Watches.schedule_confirmed(watch, at, args) do
      {:ok, %Oban.Job{args: %{"pending_session" => ^recipient}}} ->
        {:ok, if(watch.status == :active, do: update!(watch, next_run_at: at), else: watch)}

      {:ok, _other} ->
        {:error, :conflict_locked}

      {:error, _reason} ->
        {:error, :conflict_locked}
    end
  end

  # A retry checking its own expiry cannot have a delivery in flight itself.
  defp executing?(id, current_job) do
    jobs =
      from j in Oban.Job,
        where:
          j.worker == ^inspect(WatchTick) and j.state == "executing" and
            fragment("?->>'watch_id'", j.args) == ^id

    Repo.exists?(if current_job, do: from(j in jobs, where: j.id != ^current_job), else: jobs)
  end

  def release(%Watch{reserved: true} = w),
    do: update!(w, reserved: false, budget_count: w.budget_count - 1)

  def release(w), do: w

  def outcome(%Watch{kind: :timer}, _run, _now), do: %{}

  def outcome(%Watch{backoff: :none}, _run, _now) do
    %{
      quiet_streak: 0,
      quiet_since: nil,
      held: nil,
      reserved: false
    }
  end

  def outcome(w, run, now) do
    quiet = if w.changed_run == run, do: 0, else: w.quiet_streak + 1

    %{
      quiet_streak: quiet,
      quiet_since: if(quiet > 0, do: w.quiet_since || now),
      held: nil,
      reserved: false
    }
  end

  def check_in(session, result, explicit_watch_id \\ nil)

  def check_in(session, result, explicit_watch_id) when result in ["changed", "quiet"] do
    with {:ok, target} <- Watches.target(session),
         {:ok, {id, run}} <- resolve_check_in(session, target, explicit_watch_id),
         {:ok, :ok} <-
           Repo.transaction(fn ->
             w = Repo.one(from w in Watch, where: w.id == ^id, lock: "FOR UPDATE")

             unless w && w.kind == :interval && {w.target_type, w.target_id} == target &&
                      Ontic.Domains.allowed?(w.domain, {session.harness, session.profile}),
                    do: Repo.rollback(:invalid)

             if result == "changed" and run > w.changed_run, do: changed(w, run)
             :ok
           end) do
      Watches.broadcast(target)
      {:ok, %{result: result}}
    else
      _ -> {:error, "Only a repeating watch can check in during its own turn."}
    end
  end

  def check_in(_, _, _), do: {:error, "Report changed or quiet."}

  defp resolve_check_in(session, target, explicit_watch_id) do
    open_turn = Ontic.Runtime.Records.open_turn(session.id)

    cond do
      is_binary(explicit_watch_id) and String.trim(explicit_watch_id) != "" ->
        resolve_explicit_watch(String.trim(explicit_watch_id), target, open_turn)

      match?(%{watch_id: id, watch_run: run} when is_binary(id) and is_integer(run), open_turn) ->
        {:ok, {open_turn.watch_id, open_turn.watch_run}}

      match?(%{via: "recovery"}, open_turn) ->
        resolve_recovery_watch(session.id, target)

      true ->
        :error
    end
  end

  defp resolve_explicit_watch(watch_id, {type, target_id}, open_turn) do
    with {:ok, uuid} <- Ecto.UUID.cast(watch_id),
         %Watch{kind: :interval, runs_count: runs} = w when runs > 0 <-
           Repo.get_by(Watch, id: uuid, target_type: type, target_id: target_id) do
      run =
        if match?(%{watch_id: ^uuid, watch_run: r} when is_integer(r), open_turn),
          do: open_turn.watch_run,
          else: w.runs_count

      {:ok, {w.id, run}}
    else
      _ -> :error
    end
  end

  defp resolve_recovery_watch(session_id, {type, target_id}) do
    prior =
      Repo.one(
        from t in Turn,
          join: w in Watch,
          on: w.id == t.watch_id,
          where:
            t.session_id == ^session_id and not is_nil(t.watch_id) and
              not is_nil(t.watch_run) and w.kind == :interval and
              w.target_type == ^type and w.target_id == ^target_id,
          order_by: [desc: t.seq],
          limit: 1,
          select: {t.watch_id, t.watch_run}
      )

    case prior do
      {id, run} -> {:ok, {id, run}}
      nil -> :error
    end
  end

  defp changed(w, run) do
    remaining = max(w.runs_count - run, 0)

    changes = [
      changed_run: run,
      quiet_streak: remaining,
      quiet_since: if(remaining > 0, do: w.last_run_at)
    ]

    if w.status == :active and run <= w.runs_count and is_nil(w.held) and not w.reserved and
         w.consecutive_errors == 0 do
      wait =
        if remaining == 0,
          do: w.interval_seconds,
          else: Watches.wait(%{w | quiet_streak: remaining}, w.runs_count + 1)

      at = DateTime.add(w.last_run_at, wait)
      at = if w.expires_at && DateTime.after?(at, w.expires_at), do: w.expires_at, else: at
      update!(w, [next_run_at: at] ++ changes)

      case Watches.schedule_confirmed(w, at) do
        {:ok, _} ->
          :ok

        {:error, err} ->
          Logger.warning("Watch #{w.id} check-in reschedule contended: #{inspect(err)}")
      end
    else
      update!(w, changes)
    end
  end

  defp update!(w, changes), do: w |> Ecto.Changeset.change(changes) |> Repo.update!()
end
