defmodule Ontic.Evals.ExperimentsTest do
  use Ontic.DataCase, async: true

  alias Ontic.Evals.{Check, Experiment, Experiments, Side, Suite, Task, Trial, Verdict}
  alias Ontic.Repo

  @moduletag :evals

  test "reads an experiment back with its task, sides, trials, checks and verdict" do
    suite = Repo.insert!(%Suite{name: "Harbor", folder: "harbor", digest: "s1"})

    task =
      Repo.insert!(%Task{
        suite_id: suite.id,
        name: "Tide",
        path: "tide.md",
        digest: "t1",
        needs: ["fence"]
      })

    experiment =
      Repo.insert!(%Experiment{
        title: "Name the tide",
        task_id: task.id,
        main_check: "reply has tide",
        harness: :claude,
        profile: "work"
      })

    [today, _changed] =
      for name <- [:today, :changed] do
        Repo.insert!(%Side{
          experiment_id: experiment.id,
          name: name,
          text_path: "#{name}.md",
          text_digest: "#{name}",
          layers: %{"sent" => [%{"name" => "agent", "digest" => "a", "bytes" => 1}]}
        })
      end

    place = %Trial{experiment_id: experiment.id, side_id: today.id, task_id: task.id, pair: 1}
    trial = Repo.insert!(place)
    Repo.insert!(%Check{trial_id: trial.id, name: "reply has tide", main: true, passed: true})
    assert_raise Ecto.ConstraintError, fn -> Repo.insert!(place) end

    Repo.insert!(%Verdict{
      experiment_id: experiment.id,
      round: :first,
      verdict: :not_known_yet,
      today_runs: 1,
      today_passed: 1,
      changed_runs: 0,
      changed_passed: 0
    })

    assert %{task: %{needs: ["fence"]}, sides: [_, _]} = Experiments.get(experiment.id)
    assert experiment.id in Enum.map(Experiments.list(question: :in_your_setup), & &1.id)
    refute experiment.id in Enum.map(Experiments.list(question: :clean_room), & &1.id)

    assert [%{status: :waiting, ending: nil, side: %{name: :today}, checks: [%{main: true}]}] =
             Experiments.trials(experiment.id)

    assert [%{verdict: :not_known_yet}] = Experiments.verdicts(experiment.id)
  end
end
