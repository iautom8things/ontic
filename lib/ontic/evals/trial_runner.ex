defmodule Ontic.Evals.TrialRunner do
  @moduledoc """
  Takes one trial from waiting to ended (ontic.evals.trial_runs_once): it compares the side with
  what was planned, runs it (`Ontic.Evals.TrialRun`) and records how it ended, apart from its
  score. A trial is never resumed. One that a restart cut off ends as not its fault, and its
  place is run again. The trials of an experiment on a linked machine go to
  `Ontic.Evals.Elsewhere`.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Agents, Repo}
  alias Ontic.Evals.{Check, Elsewhere, Ending, Experiments, Room, Rounds, Sides}
  alias Ontic.Evals.{TaskFile, Trial, TrialRun}

  @doc "Runs trial `id`, or puts it off while Ontic updates."
  @spec perform(Ecto.UUID.t()) :: :ok | {:snooze, pos_integer()}
  def perform(id) do
    trial = Trial |> Repo.get(id) |> Repo.preload([:side, :task, :experiment])

    if trial && Elsewhere.runs?(trial.experiment), do: Elsewhere.perform(trial), else: here(trial)
  end

  defp here(trial) do
    case trial do
      %Trial{status: :waiting, experiment: %{status: :running}} = trial -> run(trial)
      %Trial{status: :running} = trial -> cut_off(trial)
      _over -> :ok
    end
  end

  # The job came back for a trial that already ran. If somebody still runs it, this one goes.
  defp cut_off(trial) do
    if :global.whereis_name(name(trial)) == :undefined,
      do: record!(trial, TrialRun.nothing(:host_restarted, trial.session_id), [])

    :ok
  end

  defp name(trial), do: {__MODULE__, trial.id}

  defp run(trial) do
    case :global.register_name(name(trial), self()) do
      :yes ->
        try do
          prepare(trial)
        after
          :global.unregister_name(name(trial))
        end

      :no ->
        :ok
    end
  end

  defp prepare(%{experiment: experiment} = trial) do
    tasks = Path.join(Room.experiment_dir(experiment.id), "tasks")
    {:ok, task} = TaskFile.read(Path.join(tasks, trial.task_id <> ".md"))

    case Sides.frozen(trial) do
      {:ok, text, context} ->
        start(trial, task, text, context)

      :changed ->
        Experiments.halt(experiment.id, "The agent changed during the runs. Start again.")
        :ok
    end
  end

  defp start(%{experiment: experiment} = trial, task, text, context) do
    plan = %{
      id: trial.id,
      task: task,
      agent: Agents.get(experiment.agent_id),
      walled?: Sides.walled?(experiment),
      minutes: trial.task.time_limit_minutes,
      kept: Room.trial_dir(trial),
      opts: [
        kind: :eval,
        harness: experiment.harness,
        profile: experiment.profile,
        model: experiment.model,
        effort: experiment.effort,
        instructions: text,
        context: context,
        stand_ins: task.stand_ins
      ]
    }

    case TrialRun.run(plan, &begin(trial, session_id: &1)) do
      {:over, result} -> record!(Repo.reload!(trial), result, TrialRun.checks(task))
      :gone -> :ok
      snooze -> snooze
    end
  end

  @doc "Notes that a waiting trial runs now, or answers `:gone` when nobody waits for it any more."
  @spec begin(Trial.t(), keyword()) :: :ok | :gone
  def begin(trial, more) do
    begun =
      [status: :running, profile: trial.experiment.profile, started_at: DateTime.utc_now()] ++
        [machine: trial.experiment.machine] ++ more

    waiting = from t in Trial, where: t.id == ^trial.id and t.status == :waiting

    case Repo.update_all(waiting, set: begun) do
      {1, _} ->
        Experiments.tell(trial.experiment_id, {:trial, trial.id})
        :ok

      {0, _} ->
        :gone
    end
  end

  @doc """
  Writes down how `trial` ended, with an answer for each of `checks`, and lets its experiment go
  on. A trial that is over already stays as it is.
  """
  @spec record!(Trial.t(), TrialRun.result(), [map()]) :: :ok
  def record!(trial, result, checks) do
    rows = for {check, held} <- Enum.zip(checks, result.held), do: Map.put(check, :passed, held)

    ending =
      Ending.of(result.reason,
        forbidden?: Enum.any?(rows, &(&1.forbidden and &1.passed == false)),
        crashed_before?: crashed_before?(trial)
      )

    now = DateTime.utc_now()

    ended =
      Map.merge(
        %{duration_ms: trial.started_at && DateTime.diff(now, trial.started_at, :millisecond)},
        result.ran
      )
      |> Map.merge(%{
        status: :ended,
        ending: ending,
        end_reason: to_string(result.reason),
        came_up: result.came_up,
        evidence_path: result.digest && Path.join("trials", trial.id),
        evidence_digest: result.digest,
        finished_at: now,
        updated_at: now
      })

    open = from t in Trial, where: t.id == ^trial.id and t.status != :ended

    {:ok, written} =
      Repo.transaction(fn ->
        {written, _} = Repo.update_all(open, set: Map.to_list(ended))

        if written == 1,
          do:
            for(row <- rows, do: Repo.insert!(struct!(Check, Map.put(row, :trial_id, trial.id))))

        written
      end)

    if written == 1, do: go_on(trial, result)
    :ok
  end

  defp go_on(trial, result) do
    Experiments.tell(trial.experiment_id, {:trial, trial.id})

    if result.leaked?,
      do:
        Experiments.halt(trial.experiment_id, "The made-up secret of the room came out in a run."),
      else: Rounds.settle(trial.experiment_id, result.reset_at)
  end

  defp crashed_before?(trial) do
    Repo.exists?(
      from t in Trial,
        where: t.experiment_id == ^trial.experiment_id and t.round == ^trial.round,
        where: t.task_id == ^trial.task_id and t.side_id == ^trial.side_id,
        where: t.pair == ^trial.pair and t.attempt < ^trial.attempt,
        where: t.end_reason in ["crashed", "error"]
    )
  end

  @doc "Whether `trial` passed: it finished, and its main check held."
  @spec passed?(Trial.t()) :: boolean()
  def passed?(%Trial{ending: :finished, checks: checks}),
    do: Enum.any?(checks, &(&1.main and &1.passed == true))

  def passed?(%Trial{}), do: false
end
