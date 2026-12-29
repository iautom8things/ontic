defmodule Ontic.CommandRoutines.Runs do
  @moduledoc """
  The writes that begin and end a run (ontic.command_routines.req.one_run and
  req.retry), each one transaction under the routine's row lock.

  A launch is claimed in the row before it happens (`claim/2`), and a claim is a
  `boot_id`. So a stop or a pause that finds none knows that no command was started
  and can end the run itself. With one, the Keeper asks the runner to stop.

  No log line here holds an error's message, since it can quote what a script said.
  """
  import Ecto.Query, only: [from: 2]
  import Ontic.Repo.Dialect, only: [boolean: 1]

  require Logger

  alias Ontic.{Attention, CommandRoutines, Repo}
  alias Ontic.CommandRoutines.{Environment, Exec, Limits, Next, Routine, Run, Tell}
  alias Ontic.Jobs.CommandTell

  @type said :: %{result: String.t() | nil, last_line: String.t() | nil}

  @copied [:name, :script, :folder, :environment, :time_limit_minutes, :retries, :retry_minutes]
  @nothing %{result: nil, last_line: nil}
  @day_seconds 86_400

  @doc """
  Locks routine `id` until the transaction ends and reads it again. Every write that
  begins or ends one of its runs takes this lock first. nil stands for a draft.
  """
  @spec lock(String.t() | nil) :: Routine.t() | nil
  def lock(nil), do: nil
  def lock(id), do: Repo.one(from r in Routine, where: r.id == ^id, lock: "FOR UPDATE")

  ## Begin

  @doc """
  Inserts an open run of `routine`, saved or a draft, inside the caller's
  transaction. The indexes refuse a second one: `{:running, run}` names the open
  one, and `:taken` means that the slot had its run.
  """
  @spec begin(Routine.t(), map()) :: {:ok, Run.t()} | {:running, Run.t()} | :taken
  def begin(%Routine{} = routine, fields) do
    now = DateTime.utc_now()

    row =
      routine
      |> Map.take(@copied)
      |> Map.merge(%{
        id: Ecto.UUID.generate(version: 7),
        routine_id: routine.id,
        inserted_at: now,
        updated_at: now
      })
      |> Map.merge(fields)

    case Repo.insert_all(Run, [row], on_conflict: :nothing, returning: true) do
      {1, [run]} -> {:ok, counted(run)}
      {0, _none} -> if run = open(routine.id), do: {:running, run}, else: :taken
    end
  end

  # A new try is the same run. A test of a draft is none of the routine's.
  defp counted(%Run{routine_id: id, trigger: trigger} = run) do
    if id && trigger != "test",
      do: Repo.update_all(from(r in Routine, where: r.id == ^id), inc: [runs_count: 1])

    run
  end

  @doc "Routine `id`'s open run, or nil."
  @spec open(String.t()) :: Run.t() | nil
  def open(routine_id),
    do: Repo.one(from r in Run, where: r.routine_id == ^routine_id and is_nil(r.finished_at))

  @doc "Counts a slot that came due while `run` was open."
  @spec passed!(Run.t()) :: Run.t()
  def passed!(%Run{} = run) do
    {1, [run]} =
      Repo.update_all(from(r in Run, where: r.id == ^run.id, select: r), inc: [slots_passed: 1])

    run
  end

  ## Follow

  @doc """
  Claims the launch of the run's current try, right before it. `:taken` means that
  the row moved on: it ended, or somebody wants it stopped.
  """
  @spec claim(Run.t(), boot_id :: String.t() | nil) :: {:ok, Run.t()} | :taken
  def claim(%Run{} = run, boot_id) do
    from(r in this_try(run), where: is_nil(r.stop_requested_at))
    |> write(set: [boot_id: boot_id || "", started_at: run.started_at || DateTime.utc_now()])
  end

  @doc "Saves the runner that took the run's current try."
  @spec follow(Run.t(), pid :: pos_integer(), group_id :: pos_integer() | nil) ::
          {:ok, Run.t()} | :taken
  def follow(%Run{} = run, pid, group_id),
    do: run |> this_try() |> write(set: [pid: pid, group_id: group_id, retry_at: nil])

  @doc "Counts a restart of Ontic that the run lived through."
  @spec survived(Run.t()) :: {:ok, Run.t()} | :taken
  def survived(%Run{} = run), do: run |> this_try() |> write(inc: [restarts: 1])

  defp this_try(%Run{id: id, attempt: attempt}),
    do: from(r in Run, where: r.id == ^id and r.attempt == ^attempt and is_nil(r.finished_at))

  defp write(query, changes) do
    now = DateTime.utc_now()
    changes = Keyword.update(changes, :set, [updated_at: now], &[{:updated_at, now} | &1])

    case Repo.update_all(from(r in query, select: r), changes) do
      {1, [run]} ->
        CommandRoutines.broadcast(run.routine_id, run.id)
        {:ok, run}

      {0, _none} ->
        :taken
    end
  end

  ## End

  @doc """
  Ends `run`'s current try with `ending` and what it `said`, already screened. A
  failure with a try left keeps the run open for the next one. `:taken` means that
  somebody else ended this try.

  A text the database refuses must not keep the run open, since no other could then
  start. So a write that raises is done again with a sentence in place of what the
  run said, and at last with the end alone. It raises only when the database is
  away, and then the Keeper tries again.
  """
  @spec settle(Run.t(), Next.ending(), said()) :: {:ended, Run.t()} | {:retry, Run.t()} | :taken
  def settle(%Run{} = run, ending, said) do
    lost = "Ontic could not save what it said. It is in #{Exec.dir(run.id, run.attempt)}."

    settle_one_of(run, [
      {ending, said, &decide/3},
      {ending, %{result: lost, last_line: nil}, &decide/3},
      {%{ending | reason: lost}, @nothing, fn _routine, _run, _now -> untold() end}
    ])
  end

  defp settle_one_of(run, [{ending, said, decide} | others]) do
    close(run, ending, said, decide)
  rescue
    error in DBConnection.ConnectionError ->
      reraise error, __STACKTRACE__

    error ->
      Logger.error("command run #{run.id}: its end was not saved, #{name(error)}")
      if others == [], do: reraise(error, __STACKTRACE__), else: settle_one_of(run, others)
  end

  defp close(run, ending, said, decide) do
    {:ok, result} =
      Repo.transaction(fn ->
        routine = lock(run.routine_id)

        case Repo.one(from r in this_try(run), lock: "FOR UPDATE") do
          nil ->
            :taken

          %Run{} = run ->
            if again?(routine, run, ending),
              do: {:retry, again!(run, ending)},
              else: {:ended, finish!(routine, run, ending, said, decide)}
        end
      end)

    with {:retry, run} <- result, do: CommandRoutines.broadcast(run.routine_id, run.id)
    result
  end

  # The next slot is the next try when it comes first.
  defp again?(
         %Routine{enabled: true, deleted_at: nil} = routine,
         run,
         %{outcome: "failed"} = ending
       ) do
    ending.retry? and run.attempt <= run.retries and run.trigger != "test" and
      is_nil(run.stop_requested_at) and
      (is_nil(routine.next_run_at) or DateTime.before?(retry_at(run, ending), routine.next_run_at))
  end

  defp again?(_routine, _run, _ending), do: false

  # The code and the reason of the last try stay, so the row can say why it waits.
  defp again!(run, ending) do
    run
    |> Ecto.Changeset.change(
      attempt: run.attempt + 1,
      pid: nil,
      group_id: nil,
      boot_id: nil,
      retry_at: retry_at(run, ending),
      exit_code: ending.exit_code,
      reason: ending.reason
    )
    |> Repo.update!()
  end

  defp retry_at(run, ending), do: DateTime.add(ending.finished_at, run.retry_minutes, :minute)

  @doc """
  Closes the open `run` for good, inside the caller's transaction and under the lock
  of its `routine`: the outcome, the routine's streak and the message, if there is one.
  """
  @spec finish!(Routine.t() | nil, Run.t(), Next.ending(), said()) :: Run.t()
  def finish!(routine, run, ending, said \\ @nothing),
    do: finish!(routine, run, ending, said, &decide/3)

  defp finish!(routine, run, ending, said, decide) do
    ended =
      ending
      |> Map.take([:outcome, :exit_code, :reason, :finished_at])
      |> Map.merge(%{
        result: said.result,
        last_line: said.last_line,
        retry_at: nil,
        environment: Environment.names(run.environment)
      })

    told = decide.(routine, struct!(run, ended), DateTime.utc_now())
    run = run |> Ecto.Changeset.change(Map.merge(ended, told.run)) |> Repo.update!()
    if routine, do: routine |> Ecto.Changeset.change(told.routine) |> Repo.update!()
    if run.tell == "pending", do: Oban.insert!(CommandTell.job(run.id, Run.message_id(run)))

    Repo.after_commit(fn ->
      CommandRoutines.broadcast(run.routine_id, run.id)
      Attention.broadcast()
      prune(run.routine_id)
    end)

    run
  end

  # A fault in who hears what costs the message. It never costs the end of the run.
  defp decide(routine, run, now) do
    Tell.decide(routine, run, now)
  rescue
    error ->
      Logger.error("command run #{run.id}: could not decide who hears it, #{name(error)}")
      untold()
  end

  defp untold, do: %{run: %{}, routine: %{}}

  defp name(%module{}), do: inspect(module)

  @doc """
  Stops run `id` for `by` ("owner" or an agent's slug), with the sentence its page
  shows. A run no command was started for ends at once. For any other the wish is
  saved, and its runner is asked also when Ontic restarts in between.
  """
  @spec stop(String.t(), String.t(), String.t()) :: {:ok, Run.t()} | {:error, :ended}
  def stop(id, by, reason) do
    {:ok, result} =
      Repo.transaction(fn ->
        with %Run{finished_at: nil, routine_id: routine_id} <- Repo.get(Run, id),
             routine = lock(routine_id),
             %Run{} = run <- locked_open(id) do
          {:ok, stop!(routine, run, by, reason)}
        else
          _ended -> {:error, :ended}
        end
      end)

    with {:ok, run} <- result,
         do: Repo.after_commit(fn -> CommandRoutines.broadcast(run.routine_id, run.id) end)

    result
  end

  defp locked_open(id),
    do: Repo.one(from r in Run, where: r.id == ^id and is_nil(r.finished_at), lock: "FOR UPDATE")

  defp stop!(_routine, %Run{stop_requested_at: %DateTime{}} = run, _by, _reason), do: run

  defp stop!(routine, %Run{boot_id: nil} = run, by, reason) do
    run = asked_to_stop!(run, by, reason)

    finish!(routine, run, %{
      outcome: "stopped",
      exit_code: nil,
      reason: reason,
      finished_at: run.stop_requested_at,
      retry?: false
    })
  end

  defp stop!(_routine, run, by, reason), do: asked_to_stop!(run, by, reason)

  defp asked_to_stop!(run, by, reason) do
    run
    |> Ecto.Changeset.change(
      stop_requested_at: DateTime.utc_now(),
      stopped_by: by,
      reason: reason
    )
    |> Repo.update!()
  end

  @doc """
  Ends the open run of a `routine` that was just paused when it only waits for its
  next try, inside the caller's transaction.
  """
  @spec pause!(Routine.t()) :: Run.t() | nil
  def pause!(%Routine{} = routine) do
    waiting =
      Repo.one(
        from r in Run,
          where:
            r.routine_id == ^routine.id and is_nil(r.finished_at) and not is_nil(r.retry_at) and
              is_nil(r.boot_id),
          lock: "FOR UPDATE"
      )

    if waiting do
      finish!(routine, waiting, %{
        outcome: "failed",
        exit_code: waiting.exit_code,
        reason: "Paused before its next try.",
        finished_at: DateTime.utc_now(),
        retry?: false
      })
    end
  end

  ## Keep

  @doc "Deletes old runs of routine `id` and their folders, but never an open one."
  @spec prune(String.t() | nil) :: :ok
  def prune(nil), do: :ok

  def prune(routine_id) do
    runs =
      Repo.all(
        from r in Run,
          where: r.routine_id == ^routine_id and not is_nil(r.finished_at),
          order_by: [desc: r.inserted_at],
          select: %{id: r.id, outcome: r.outcome, said?: boolean(not is_nil(r.result))}
      )

    loud = Enum.filter(runs, &(&1.said? or &1.outcome in ["failed", "timed_out"]))
    good = Enum.filter(runs, &(&1.outcome == "ok"))

    kept =
      Enum.take(runs, Limits.keep_runs()) ++
        Enum.take(loud, Limits.keep_failures()) ++ Enum.take(good, 1)

    delete(Enum.map(runs, & &1.id) -- Enum.map(kept, & &1.id))
  end

  @doc """
  The nightly step after the backup. It deletes day-old tests of drafts nobody saved,
  and each folder whose run is gone. It rescues and logs everything, since the backup
  is done by then.
  """
  @spec tidy(DateTime.t()) :: :ok
  def tidy(now \\ DateTime.utc_now()) do
    if CommandRoutines.background?() do
      delete(old_drafts(now))
      orphans = Exec.impl().orphans(now)
      known = Repo.all(from r in Run, where: r.id in ^orphans, select: r.id)
      Enum.each(orphans -- known, &Exec.impl().remove(&1))
    end

    :ok
  catch
    kind, reason ->
      what = if kind == :error, do: name(Exception.normalize(kind, reason)), else: kind
      Logger.error("old command runs were not deleted: #{what}")
  end

  defp old_drafts(now) do
    cutoff = DateTime.add(now, -@day_seconds)

    Repo.all(
      from r in Run,
        where: is_nil(r.routine_id) and not is_nil(r.finished_at) and r.finished_at < ^cutoff,
        select: r.id
    )
  end

  # The row goes first: a folder left behind is found at night, a row without one is not.
  defp delete([]), do: :ok

  defp delete(ids) do
    Repo.delete_all(from r in Run, where: r.id in ^ids and not is_nil(r.finished_at))
    Enum.each(ids, &Exec.impl().remove(&1))
  end
end
