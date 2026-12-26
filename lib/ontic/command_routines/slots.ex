defmodule Ontic.CommandRoutines.Slots do
  @moduledoc """
  When a command routine runs next (ontic.command_routines.req.one_run): its
  `next_run_at`, the one tick that waits for it, and what happens when it comes.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.CommandRoutines
  alias Ontic.CommandRoutines.{Keeper, Routine, Run, Runs}
  alias Ontic.Jobs.CommandTick
  alias Ontic.Projects.LeadRecord
  alias Ontic.Repo
  alias Ontic.Schedules.{Cadence, Reconcile}

  @waiting ~w(available scheduled retryable)

  @doc """
  Cancels the waiting tick of `routine` and, while it has a cron and is neither
  paused nor deleted, waits for its first slot after `now`. Runs inside the caller's
  transaction.
  """
  @spec wait!(Routine.t(), DateTime.t()) :: Routine.t()
  def wait!(%Routine{} = routine, now) do
    cancel(routine.id)
    advance!(routine, now)
  end

  @doc "Inserts the tick for the slot `routine` waits for."
  @spec enqueue(Routine.t()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue(%Routine{id: id, next_run_at: %DateTime{} = at}),
    do: Oban.insert(CommandTick.job(id, at))

  @doc """
  Takes the `slot` of routine `id` at `now`. In one transaction the routine moves to
  its next slot and gets that tick, and this slot becomes one run. While another run
  is open it adds to that one's count. A slot over two hours late becomes a closed
  run that says so. A routine that was moved, paused or deleted takes nothing, and
  neither does one whose project another machine leads.
  """
  @spec claim(String.t(), DateTime.t(), DateTime.t()) ::
          {:started | :passed | :missed, Run.t()} | :not_due
  def claim(id, slot, now) do
    {:ok, result} =
      Repo.transaction(fn ->
        routine = Runs.lock(id)

        cond do
          not due?(routine, slot) -> :not_due
          led_elsewhere?(routine) -> pass!(routine, slot, now)
          true -> take!(routine, slot, now)
        end
      end)

    with {what, run} <- result, do: announce(what, run)
    result
  end

  defp due?(%Routine{enabled: true, deleted_at: nil, next_run_at: %DateTime{} = at}, slot),
    do: DateTime.compare(at, slot) == :eq

  defp due?(_routine, _slot), do: false

  defp led_elsewhere?(routine),
    do: !!LeadRecord.paused_by(routine.project_id, routine.inserted_at)

  defp pass!(routine, slot, now) do
    advance!(routine, Enum.max([slot, now], DateTime))
    :not_due
  end

  # Oban can run a tick a moment early, and the next slot must not be the same one.
  defp take!(routine, slot, now) do
    routine = advance!(routine, Enum.max([slot, now], DateTime))

    case Runs.begin(routine, %{trigger: "scheduled", scheduled_for: slot}) do
      {:running, run} ->
        {:passed, Runs.passed!(run)}

      {:ok, run} ->
        if Reconcile.late?(slot, now), do: missed!(routine, run, now), else: {:started, run}

      :taken ->
        :not_due
    end
  end

  defp missed!(routine, run, now) do
    {:missed,
     Runs.finish!(routine, run, %{
       outcome: "missed",
       exit_code: nil,
       reason: Reconcile.missed(),
       finished_at: now,
       retry?: false
     })}
  end

  defp announce(:started, run) do
    CommandRoutines.broadcast(run.routine_id, run.id)
    Keeper.ensure(run)
  end

  defp announce(:passed, run), do: CommandRoutines.broadcast(run.routine_id, run.id)
  # The end of a run announces itself.
  defp announce(:missed, _run), do: :ok

  defp advance!(routine, from) do
    routine = routine |> Ecto.Changeset.change(next_run_at: next(routine, from)) |> Repo.update!()
    # A tick that could not be inserted comes back with the sweep.
    if routine.next_run_at, do: enqueue(routine)
    routine
  end

  defp next(%Routine{cron: cron, enabled: true, deleted_at: nil}, from) when is_binary(cron),
    do: %{Cadence.next(cron, from) | microsecond: {0, 6}}

  defp next(_routine, _from), do: nil

  defp cancel(id) do
    Oban.cancel_all_jobs(
      from j in Oban.Job,
        where:
          j.worker == ^inspect(CommandTick) and j.state in @waiting and
            fragment("?->>'routine_id'", j.args) == ^id
    )
  end
end
