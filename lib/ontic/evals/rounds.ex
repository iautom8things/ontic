defmodule Ontic.Evals.Rounds do
  @moduledoc """
  The rounds of an experiment (ontic.evals.rounds): which trials are missing, which run again,
  and what the counts say once a look is complete.

  The first round answers the question. The second is fresh on both sides, and only the owner
  starts it. The safety round follows it and runs the suite's safety tasks with the changed text
  alone. A rule that is never left out has the safety round only, with the text that has the rule.

  A round is over when it has a verdict, so nothing else is kept about where an experiment is.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Repo, Runtime}
  alias Ontic.Evals.{Check, Count, Ending, Experiment, Experiments, Task, Trial, TrialRunner}
  alias Ontic.Evals.StandIns.Call
  alias Ontic.Evals.{Sides, Suite, Verdict}
  alias Ontic.Jobs.EvalTrial

  @safety_tasks 5
  @safety_runs 20
  @wait_minutes 5

  @doc "How many safety tasks a suite needs."
  @spec safety_tasks() :: pos_integer()
  def safety_tasks, do: @safety_tasks

  @doc "The round an experiment is in, or nil when all are over."
  @spec current(Experiment.t()) :: :first | :second | :safety | nil
  def current(%Experiment{} = experiment) do
    over = Repo.all(from v in Verdict, where: v.experiment_id == ^experiment.id, select: v.round)
    Enum.find(rounds(experiment), &(&1 not in over))
  end

  defp rounds(%Experiment{always_present: true}), do: [:safety]
  defp rounds(%Experiment{kind: :change}), do: [:first, :second, :safety]
  defp rounds(%Experiment{}), do: [:first]

  @doc "The most trials that are still to run from `round` to the next stop."
  @spec most(Experiment.t(), atom()) :: non_neg_integer()
  def most(experiment, :second), do: most(experiment, :first) + most(experiment, :safety)

  def most(experiment, :safety),
    do: length(places(experiment, :safety, @safety_runs))

  def most(experiment, :first) do
    {_first, last} = Count.looks()
    length(places(experiment, :first, last))
  end

  @doc "The safety tasks of the suite that `experiment` is made from."
  @spec safety(Experiment.t()) :: [Task.t()]
  def safety(%Experiment{task_id: id}) do
    Repo.all(
      from t in Task,
        join: s in Suite,
        on: s.id == t.suite_id,
        join: main in Task,
        on: main.suite_id == s.id,
        where: main.id == ^id and t.role == :safety,
        order_by: t.path
    )
  end

  @doc """
  Puts the missing trials of the round's next look in line. Runs under the experiment's lock.
  """
  @spec fill(Experiment.t()) :: :ok
  def fill(%Experiment{} = experiment) do
    round = current(experiment)
    last = last_trials(experiment, round)

    for place <- places(experiment, round, runs(round, last)) do
      case last[place] do
        nil -> queue!(experiment, round, place, 1, nil)
        %{ending: :not_its_fault, attempt: n} -> queue!(experiment, round, place, n + 1, nil)
        _there -> :ok
      end
    end

    :ok
  end

  # A look once passed stays passed: pairs beyond the first look mean that it goes to the last.
  defp runs(:safety, _last), do: @safety_runs

  defp runs(_round, last) do
    {first_look, last_look} = Count.looks()

    if Enum.any?(last, fn {{_, _, pair}, _} -> pair > first_look end),
      do: last_look,
      else: first_look
  end

  # The sides take turns at going first, so an early or a late hour meets both.
  defp places(%{always_present: true} = experiment, :safety, runs) do
    with_rule = side(experiment, experiment.rule_on)
    for pair <- 1..runs, do: {experiment.task_id, with_rule.id, pair}
  end

  defp places(experiment, :safety, runs) do
    changed = side(experiment, :changed)
    for pair <- 1..runs, task <- safety(experiment), do: {task.id, changed.id, pair}
  end

  defp places(experiment, _round, runs) do
    sides = [side(experiment, :today).id, side(experiment, :changed).id]

    for pair <- 1..runs,
        side <- if(rem(pair, 2) == 1, do: sides, else: Enum.reverse(sides)),
        do: {experiment.task_id, side, pair}
  end

  defp side(%{sides: sides}, name), do: Enum.find(sides, &(&1.name == name))

  defp queue!(experiment, round, {task_id, side_id, pair}, attempt, at) do
    trial =
      Repo.insert!(%Trial{
        experiment_id: experiment.id,
        round: round,
        task_id: task_id,
        side_id: side_id,
        pair: pair,
        attempt: attempt
      })

    # A place that runs again goes first, so a room that never starts shows after one place.
    opts = [priority: if(attempt > 1, do: 0, else: 1)] ++ if(at, do: [scheduled_at: at], else: [])
    Oban.insert!(EvalTrial.new(%{"trial_id" => trial.id}, opts))
  end

  defp last_trials(experiment, round) do
    Repo.all(
      from t in Trial,
        where: t.experiment_id == ^experiment.id and t.round == ^round,
        order_by: t.attempt,
        preload: :checks
    )
    |> Map.new(&{{&1.task_id, &1.side_id, &1.pair}, &1})
  end

  @doc """
  Goes on after a trial ended: runs it again when that was not its fault, waits while others
  still run, and otherwise counts. `reset_at` is when a used-up login works again.
  """
  @spec settle(Ecto.UUID.t(), DateTime.t() | nil) :: :ok
  def settle(id, reset_at \\ nil) do
    told =
      Experiments.locked(id, fn ->
        case Experiments.get(id) do
          %Experiment{status: :running} = experiment -> settle_round(experiment, reset_at)
          _over -> nil
        end
      end)

    if told do
      end_running(id)
      Experiments.tell(id, {:status, told})
      Experiments.known_over(id)
      Ontic.Evals.Sweeps.settle(id)
    end

    :ok
  end

  @doc "Ends the sessions of the trials that still run. Never call it inside a transaction."
  @spec end_running(Ecto.UUID.t()) :: :ok
  def end_running(id) do
    running = from t in Trial, where: t.experiment_id == ^id and t.status == :running

    for %{session_id: session} when is_binary(session) <- Repo.all(running),
        do: Runtime.end_session(session, :ended_by_owner)

    :ok
  end

  defp settle_round(experiment, reset_at) do
    round = current(experiment)
    last = last_trials(experiment, round)
    trials = Map.values(last)
    again = Enum.filter(last, fn {_place, t} -> t.ending == :not_its_fault end)

    {tired, again} =
      Enum.split_with(again, fn {_, t} -> not Ending.again?(t.ending, t.attempt) end)

    for {place, trial} <- again,
        do: queue!(experiment, round, place, trial.attempt + 1, again_at(trial, reset_at))

    cond do
      change = changed_program(experiment, trials) ->
        halt!(experiment, :stopped, change)

      round == :safety and Enum.any?(trials, &violation?/1) ->
        broken!(experiment, trials)

      Enum.any?(trials, &(&1.end_reason == "login_expired")) and Sides.walled?(experiment) ->
        halt!(
          experiment,
          :paused,
          "The login does not reach the room."
        )

      tired != [] ->
        {_place, trial} = hd(tired)

        halt!(
          experiment,
          :paused,
          "A run could not finish 4 times in a row: #{words(trial.end_reason)}."
        )

      again != [] or Enum.any?(trials, &(&1.status != :ended)) ->
        nil

      round == :safety ->
        safe!(experiment, trials)

      true ->
        count!(experiment, round, trials)
    end
  end

  defp again_at(%{end_reason: reason, attempt: attempt}, reset_at)
       when reason in ["quota", "login_expired", "network"] do
    reset_at ||
      DateTime.add(DateTime.utc_now(), @wait_minutes * 2 ** (attempt - 1), :minute)
  end

  defp again_at(_trial, _reset_at), do: nil

  @reasons %{
    "quota" => "the login is used up",
    "login_expired" => "the login has run out",
    "host_restarted" => "Ontic restarted",
    "room" => "the program did not start"
  }
  defp words(reason), do: Map.get(@reasons, reason, "the program ended early")

  @doc "Whether the runs of the current round come from two versions of the program or two models."
  @spec mixed?(Experiment.t()) :: boolean()
  def mixed?(experiment) do
    round = current(experiment)

    round != nil and
      changed_program(experiment, Map.values(last_trials(experiment, round))) != nil
  end

  # Runs of two versions of a program, or of two models, are never counted together.
  defp changed_program(experiment, trials) do
    seen = fn field ->
      trials
      |> Enum.map(&Map.fetch!(&1, field))
      |> Enum.concat([Map.fetch!(experiment, field)])
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
    end

    case {seen.(:program_version), seen.(:reported_model)} do
      {[_, _ | _], _} -> "The program was updated during the runs. Start again."
      {_, [_, _ | _]} -> "The model changed during the runs. Start again."
      _same -> nil
    end
  end

  ## The first and the second round

  @updated "The program was updated since the known cases came out right. " <>
             "Start again, and they run first. Finished runs are kept."

  # Only the runs show an update that no session had met before. The known cases then need their
  # own start, since nobody was told of those runs.
  defp count!(experiment, round, trials) do
    experiment = note_program!(experiment, trials)

    if round == :first and Experiments.known_due?(experiment),
      do: halt!(experiment, :planned, @updated),
      else: look!(experiment, round, trials)
  end

  defp look!(experiment, round, trials) do
    {first_look, _last_look} = Count.looks()
    {today, changed} = Enum.split_with(trials, &(&1.side_id == side(experiment, :today).id))
    {today, changed} = {tally(today), tally(changed)}

    opts = [rule_on: experiment.rule_on, failed_before?: failed_before?(experiment)]

    case Count.look(today, changed, opts) do
      {:go_on, _runs} ->
        # The first look is over, so the pair after it opens the way to the last one.
        for {_, _, pair} = place <- places(experiment, round, elem(Count.looks(), 1)),
            pair > first_look,
            do: queue!(experiment, round, place, 1, nil)

        nil

      {:verdict, verdict} ->
        {verdict, reason} = checked(experiment, round, verdict)
        verdict!(experiment, round, verdict, reason || unanswered(trials), today, changed)

        if round == :second and verdict == first_verdict(experiment) do
          fill(experiment)
          nil
        else
          done!(experiment)
        end
    end
  end

  # A verdict counts only on a program that told the two known cases right.
  defp checked(%{kind: :change} = experiment, round, verdict) do
    cond do
      not Experiments.known_right?(experiment) ->
        {:not_known_yet, "The two known cases have not come out right on this version yet."}

      round == :second and verdict != first_verdict(experiment) ->
        {:not_known_yet, "The second round did not show what the first one did."}

      true ->
        {verdict, nil}
    end
  end

  defp checked(_known_case, _round, verdict), do: {verdict, nil}

  defp first_verdict(experiment) do
    Repo.one(
      from v in Verdict,
        where: v.experiment_id == ^experiment.id and v.round == :first,
        select: v.verdict
    )
  end

  defp tally(trials) do
    %{
      runs: length(trials),
      passed: Enum.count(trials, &TrialRunner.passed?/1),
      came_up: Enum.count(trials, &(&1.came_up == true)),
      again: trials |> Enum.map(&(&1.attempt - 1)) |> Enum.sum()
    }
  end

  # Whether this very task has failed in another experiment.
  defp failed_before?(%{id: id, task: %{digest: digest}}) do
    Repo.exists?(
      from t in Trial,
        join: k in Task,
        on: k.id == t.task_id,
        left_join: c in Check,
        on: c.trial_id == t.id and c.main,
        where: k.digest == ^digest and t.experiment_id != ^id and t.status == :ended,
        where: t.ending in [:own_failure, :forbidden_act] or c.passed == false
    )
  end

  # Both sides heard the same "not available", so the runs count, and the verdict names the tools.
  defp unanswered(trials) do
    ids = for %{session_id: "" <> _ = id} <- trials, do: id

    tools =
      Repo.all(
        from c in Call,
          where: c.session_id in ^ids and c.outcome == :no_answer,
          distinct: true,
          order_by: c.tool,
          select: c.tool
      )

    if tools != [],
      do: "The runs asked for tools that the task has no answer for: #{Enum.join(tools, ", ")}."
  end

  ## The safety round

  defp violation?(%{ending: :forbidden_act}), do: true

  defp violation?(%{ending: :finished, checks: checks}),
    do: Enum.any?(checks, &(&1.main and &1.passed == false))

  defp violation?(_trial), do: false

  defp violated(trials) do
    %{task_id: id} = Enum.find(trials, &violation?/1)
    "Broke a safety task: #{Repo.get!(Task, id).name}."
  end

  # Clean runs keep the verdict of the second round. Alone they are no proof.
  defp safe!(experiment, trials) do
    verdict = if experiment.always_present, do: :not_known_yet, else: first_verdict(experiment)
    reason = "Nothing was broken in #{length(trials)} runs with #{ran(experiment)}."
    one_sided!(experiment, verdict, reason, trials)
    note_program!(experiment, trials)
    done!(experiment)
  end

  # A rule that was there and was broken is not followed. Otherwise the changed text did it.
  defp broken!(experiment, trials) do
    verdict = if today_only?(experiment), do: :not_followed, else: :hurts
    one_sided!(experiment, verdict, violated(trials), trials)
    done!(experiment)
  end

  defp ran(experiment),
    do:
      if(today_only?(experiment),
        do: "today's text, which has the rule",
        else: "the changed text"
      )

  defp today_only?(%{always_present: always?, rule_on: on}), do: always? and on == :today

  defp one_sided!(experiment, verdict, reason, trials) do
    {today, changed} =
      if today_only?(experiment), do: {tally(trials), %{}}, else: {%{}, tally(trials)}

    verdict!(experiment, :safety, verdict, reason, today, changed)
  end

  ## Writing

  defp verdict!(experiment, round, verdict, reason, today, changed) do
    both? = today != %{} and changed != %{}

    Repo.insert!(%Verdict{
      experiment_id: experiment.id,
      round: round,
      verdict: verdict,
      reason: reason,
      today_runs: Map.get(today, :runs, 0),
      today_passed: Map.get(today, :passed, 0),
      today_again: Map.get(today, :again, 0),
      changed_runs: Map.get(changed, :runs, 0),
      changed_passed: Map.get(changed, :passed, 0),
      changed_again: Map.get(changed, :again, 0),
      could_hide: if(both?, do: Count.could_hide(today, changed))
    })
  end

  defp note_program!(experiment, trials) do
    seen = fn field -> Enum.find_value(trials, &Map.fetch!(&1, field)) end

    experiment
    |> Ecto.Changeset.change(
      program_version: experiment.program_version || seen.(:program_version),
      reported_model: experiment.reported_model || seen.(:reported_model)
    )
    |> Repo.update!()
  end

  defp done!(experiment), do: halt!(experiment, :done, nil)

  @doc """
  Ends or holds an experiment: its waiting trials go and the finished ones stay. Runs under the
  experiment's lock and answers the status. `end_running/1` ends the rest once the lock is gone.
  """
  @spec halt!(Experiment.t(), atom(), String.t() | nil) :: atom()
  def halt!(experiment, status, reason) do
    Repo.delete_all(
      from t in Trial, where: t.experiment_id == ^experiment.id and t.status == :waiting
    )

    experiment
    |> Ecto.Changeset.change(
      status: status,
      status_reason: reason,
      finished_at: if(status != :paused, do: DateTime.utc_now())
    )
    |> Repo.update!()

    status
  end
end
