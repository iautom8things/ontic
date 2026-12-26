defmodule Ontic.CommandRoutines.Reconcile do
  @moduledoc """
  Puts runs, ticks and messages back on their feet after a restart, a crash or a
  time asleep (ontic.command_routines.req.boot). Both functions do nothing unless
  `Ontic.CommandRoutines.background?/0`, since a stage runs beside the live Ontic on
  the same database. They rescue and log each step, so a failure here stops nothing
  else.
  """
  import Ecto.Query, only: [from: 2]
  import Ontic.Repo.Dialect, only: [greatest: 2]

  require Logger

  alias Ontic.{Attention, CommandRoutines, Repo}
  alias Ontic.CommandRoutines.{Exec, Keeper, Limits, Routine, Run, Slots}
  alias Ontic.Jobs.{CommandTell, CommandTick}

  @live ~w(available scheduled executing retryable)
  @undo_seconds 86_400
  @not_sent "It was still not sent after 24 hours."

  @doc "Recovery's step at boot. Options: `:before` (default: when this VM started) and `:now`."
  @spec boot(keyword()) :: :ok
  def boot(opts \\ []) do
    if CommandRoutines.background?() do
      now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
      before = Keyword.get_lazy(opts, :before, &vm_started_at/0)

      step("old deletes", fn -> prune(now) end)
      step("interrupted jobs", fn -> requeue(before, now) end)
      repair(now, boot?: true)
    end

    :ok
  end

  @doc "The reliability sweep's step, every two minutes."
  @spec sweep(DateTime.t()) :: :ok
  def sweep(now \\ DateTime.utc_now()) do
    if CommandRoutines.background?(), do: repair(now, [])
    :ok
  end

  defp repair(now, keeper) do
    each("open runs", &open_runs/0, &Keeper.ensure(&1, keeper))
    each("messages", &unsent/0, &send_or_give_up(&1, now))
    each("slots", &tickless/0, &wait(&1, now))
  end

  # One row that can't be repaired must not keep the others from it.
  defp each(name, rows, fun),
    do: step(name, fn -> Enum.each(rows.(), &step(name, fn -> fun.(&1) end)) end)

  # The message of an error can quote a script, so only its name is logged.
  defp step(name, fun) do
    fun.()
  catch
    kind, reason ->
      what = if kind == :error, do: Exception.normalize(kind, reason).__struct__, else: kind
      Logger.error("command routines, #{name} not repaired: #{inspect(what)}")
  end

  # Past any Undo. The runs go with their routine, and their folders after them.
  defp prune(now) do
    cutoff = DateTime.add(now, -@undo_seconds)
    open = from r in Run, where: is_nil(r.finished_at) and not is_nil(r.routine_id)
    busy = from r in open, select: r.routine_id

    ids =
      Repo.all(
        from r in Routine,
          where: r.deleted_at < ^cutoff and r.id not in subquery(busy),
          select: r.id
      )

    runs = Repo.all(from r in Run, where: r.routine_id in ^ids, select: r.id)
    Repo.delete_all(from r in Routine, where: r.id in ^ids)
    Enum.each(runs, &Exec.impl().remove(&1))
  end

  defp requeue(before, now) do
    workers = Enum.map([CommandTick, CommandTell], &inspect/1)

    Repo.update_all(
      from(j in Oban.Job,
        where: j.worker in ^workers and j.state == "executing" and j.attempted_at < ^before,
        update: [
          set: [state: "available", scheduled_at: ^now, attempt: greatest(j.attempt - 1, 0)]
        ]
      ),
      []
    )
  end

  defp open_runs, do: Repo.all(from r in Run, where: is_nil(r.finished_at))

  defp unsent do
    live =
      from j in Oban.Job,
        where:
          j.worker == ^inspect(CommandTell) and j.state in @live and
            fragment("?->>'run_id'", j.args) == type(parent_as(:run).id, :string)

    Repo.all(
      from r in Run,
        as: :run,
        where: r.tell == "pending" and not is_nil(r.finished_at) and not exists(live)
    )
  end

  defp send_or_give_up(run, now) do
    if DateTime.diff(now, run.finished_at, :hour) >= Limits.pending_hours() do
      run |> Ecto.Changeset.change(tell: "failed", tell_error: @not_sent) |> Repo.update!()
      CommandRoutines.broadcast(run.routine_id, run.id)
      Attention.broadcast()
    else
      Oban.insert!(CommandTell.job(run.id, last_message_id(run)))
    end
  end

  # Send again gave the message a new id, and the inbox drops the first one in silence.
  defp last_message_id(run) do
    Repo.one(
      from j in Oban.Job,
        where: j.worker == ^inspect(CommandTell) and fragment("?->>'run_id'", j.args) == ^run.id,
        order_by: [desc: j.inserted_at],
        limit: 1,
        select: fragment("?->>'message_id'", j.args)
    ) || Run.message_id(run)
  end

  defp tickless do
    live =
      from j in Oban.Job,
        where:
          j.worker == ^inspect(CommandTick) and j.state in @live and
            fragment("?->>'routine_id'", j.args) == type(parent_as(:routine).id, :string)

    Repo.all(
      from r in Routine,
        as: :routine,
        where: r.enabled and is_nil(r.deleted_at) and not is_nil(r.cron) and not exists(live)
    )
  end

  # The tick decides what a slot that passed becomes: a run, or a missed one.
  defp wait(%Routine{next_run_at: nil} = routine, now),
    do: Repo.transaction(fn -> Slots.wait!(routine, now) end)

  defp wait(%Routine{} = routine, _now), do: Slots.enqueue(routine)

  defp vm_started_at do
    age =
      System.monotonic_time(:microsecond) -
        :erlang.convert_time_unit(:erlang.system_info(:start_time), :native, :microsecond)

    DateTime.add(DateTime.utc_now(), -age, :microsecond)
  end
end
