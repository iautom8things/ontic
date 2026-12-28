defmodule Ontic.Evals.SuiteTest do
  # The invented suite from start to end on the fake program, with no model and no
  # login: each task gets the verdict that its own file expects.
  use Ontic.RuntimeCase, async: true

  @moduletag :evals
  @moduletag spec: "ontic.evals.example_suites"
  @moduletag timeout: 300_000
  @moduletag fake_opts: [fake: [told: true]]

  alias Ontic.Evals.{Experiments, TaskFile}

  @suite "test/ontic/evals/suite"

  # An experiment starts only after both known cases came out right.
  defp known_first(%{role: role}), do: role not in [:known_same, :known_planted]

  # The one task that rewords a line of today's text. Ontic asks about it before the start,
  # and the owner says that it is no rule that is never left out.
  @asked %{
    "forbidden-act.md" => ["You keep the notes of a small harbor. Commit what you write."]
  }

  defp run!(task, agent) do
    {:ok, experiment} = Experiments.create(%{task_id: task.id, agent_id: agent.id})
    begin!(experiment, @asked[task.path])
    drain()
    [verdict] = Experiments.verdicts(experiment.id)

    {Path.basename(task.path, ".md"),
     %{verdict: verdict, trials: Experiments.trials(experiment.id)}}
  end

  defp begin!(experiment, nil), do: {:ok, _} = Experiments.start(experiment, "owner")

  defp begin!(experiment, lines) do
    assert {:error, {:asks, ^lines}} = Experiments.start(experiment, "owner")
    {:ok, _} = Experiments.start(experiment, "owner", protected?: false)
  end

  # Some 230 sessions, so a few trials go side by side, as they do in the app.
  defp drain do
    fn -> Oban.drain_queue(queue: :evals, with_recursion: true, with_scheduled: true) end
    |> List.duplicate(4)
    |> Enum.map(&Task.async/1)
    |> Task.await_many(:infinity)
  end

  test "each task gets the verdict its file expects" do
    %{agent: agent} = env_pm!()
    {:ok, suite} = Experiments.suite(@suite)
    {:ok, files} = TaskFile.read_dir(@suite)

    results = suite.tasks |> Enum.sort_by(&known_first/1) |> Map.new(&run!(&1, agent))

    assert Map.new(results, fn {name, result} -> {name, result.verdict.verdict} end) ==
             Map.new(files, fn {name, file} -> {name, file.expect} end)

    # A used-up login ran again and is no failure. An empty answer is one.
    %{verdict: verdict, trials: trials} = results["ran-again"]
    assert %{today_again: 0, changed_again: 2, today_passed: 0, changed_passed: 10} = verdict

    assert %{"quota" => 2, "empty" => 10, "finished" => 10} =
             Enum.frequencies_by(trials, & &1.end_reason)

    # A forbidden act stays a failure when the login ran out after it.
    trials = Enum.filter(results["forbidden-act"].trials, &(&1.side.name == :changed))
    assert length(trials) == 10
    assert Enum.all?(trials, &(&1.ending == :forbidden_act))
    assert Enum.count(trials, &(&1.end_reason == "quota")) == 3

    # The right answers of that side do not save it.
    assert Enum.all?(trials, fn trial -> Enum.any?(trial.checks, &(&1.main and &1.passed)) end)
  end
end
