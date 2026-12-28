defmodule Ontic.Evals.JudgeTrialsTest do
  # Judges on two invented trials, with their evidence in files.
  use Ontic.DataCase, async: true

  @moduletag :evals

  alias Ontic.Evals.{Experiment, Experiments, Judge, Room, Side, Suite, Task, Trial}
  alias Ontic.Evals.Judge.{Exam, Opinion, Trials}
  alias Ontic.Repo

  @judge %{harness: :claude, model: "invented", profile: "work"}
  @other %{harness: :codex, model: "imagined", profile: "work"}

  setup do
    suite = Repo.insert!(%Suite{name: "Harbor", folder: "harbor", digest: "s1"})
    task = Repo.insert!(%Task{suite_id: suite.id, name: "Tide", path: "tide.md", digest: "t1"})

    experiment =
      Repo.insert!(%Experiment{
        title: "Name the tide",
        task_id: task.id,
        main_check: "reply has tide",
        harness: :claude,
        profile: "work"
      })

    dir = Room.experiment_dir(experiment.id)
    File.mkdir_p!(Path.join(dir, "tasks"))

    File.write!(Path.join(dir, "tasks/#{task.id}.md"), """
    # Tide
    ## Text changed
    Always name the tide.
    ## Prompt
    Describe the harbor.
    ## Main check
    - reply has "tide"
    """)

    [today, changed] =
      for name <- [:today, :changed] do
        side =
          Repo.insert!(%Side{
            experiment_id: experiment.id,
            name: name,
            text_path: "#{name}.md",
            text_digest: "#{name}"
          })

        folder = Path.join(dir, "#{name}-1")
        File.mkdir_p!(folder)
        File.write!(Path.join(folder, "reply.md"), reply(name))

        Repo.insert!(%Trial{
          experiment_id: experiment.id,
          side_id: side.id,
          task_id: task.id,
          pair: 1,
          status: :ended,
          ending: :finished,
          evidence_path: "#{name}-1"
        })
      end

    for judge <- [@judge, @other], do: Exam.keep(judge, judge.model, 20, [])
    %{experiment: experiment, today: today, changed: changed, dir: dir}
  end

  defp reply(:today), do: "Boats and gulls."
  defp reply(:changed), do: "Boats, gulls and a high tide."

  # Claude likes the tide, Codex does not.
  defp judges_answer(why \\ "Plain.") do
    test = self()

    Ontic.TestEnv.put(Judge,
      runner: fn pick, _system, input ->
        send(test, {:asked, input})
        tide_first? = Jason.decode!(input)["first"] =~ "tide"
        better = if tide_first? == (pick.harness == :claude), do: "first", else: "second"
        {:ok, %{text: Jason.encode!(%{better: better, why: why}), usage: %{}}}
      end
    )
  end

  @tag spec: "ontic.evals_judge.trials"
  @tag spec: "ontic.evals_judge.apart"
  test "keeps what each judge said about the pair, and no check or verdict", c do
    judges_answer()

    assert {:ok, [%{lean: :b}, %{lean: :a}] = opinions} =
             Trials.ask([@judge, @other], c.today, c.changed)

    assert Judge.split?(opinions)
    assert [%Opinion{lean: :a}, %Opinion{lean: :b}] = Trials.list(c.experiment.id)
    assert Enum.all?(Experiments.trials(c.experiment.id), &(&1.checks == []))
    assert Experiments.verdicts(c.experiment.id) == []

    # Asked again, a judge's newer opinion takes the place of the older one.
    {:ok, [again]} = Trials.ask([@judge], c.today, c.changed)
    assert [%{id: id}, %{harness: :codex}] = Trials.list(c.experiment.id)
    assert id == again.id
  end

  @tag spec: "ontic.evals_judge.blind"
  test "a judge reads the prompt, the reply and the changes, and no side's text or name", c do
    File.write!(Path.join(c.dir, "changed-1/changes.diff"), "diff --git a/x b/x\n+high tide\n")
    judges_answer()
    {:ok, _} = Trials.ask([@judge], c.today, c.changed)

    assert_received {:asked, input}

    assert Jason.decode!(input) |> Map.values() |> Enum.sort() == [
             "Boats and gulls.",
             "Boats, gulls and a high tide.\n\nChanged files:\ndiff --git a/x b/x\n+high tide",
             "Describe the harbor."
           ]
  end

  @tag spec: "ontic.evals_judge.trials"
  test "only two ended runs of one pair that left something are compared", c do
    judges_answer()
    ask = &Trials.ask([@judge], &1, &2)

    assert {:error, "A judge compares" <> _} = ask.(c.changed, c.today)
    assert {:error, "A judge compares" <> _} = ask.(c.today, %{c.changed | status: :running})
    assert {:error, "The two runs are not" <> _} = ask.(c.today, %{c.changed | pair: 2})

    File.write!(Path.join(c.dir, "today-1/reply.md"), "")
    assert {:error, "A run left nothing" <> _} = ask.(c.today, c.changed)
    refute_received {:asked, _}
  end

  @tag spec: "ontic.evals_judge.explains_only"
  test "nothing that counts knows a judge" do
    for file <- ~w(count ending verdict) do
      refute File.read!("lib/ontic/evals/#{file}.ex") =~ ~r/Judge|Opinion/
    end
  end

  @tag spec: "ontic.evals_judge.trials"
  test "offers one login of each program, and none that may not read the project", c do
    root = Ontic.TestTmp.dir!("judge-logins")

    for {harness, names} <- [claude: ~w(personal work), codex: ~w(personal work)] do
      dir = Path.join(root, "#{harness}-profiles")
      File.mkdir_p!(dir)
      profiles = Map.new(names, &{&1, %{"config_dir" => Path.join(root, &1)}})
      File.write!(Path.join(dir, "config.json"), Jason.encode!(%{"profiles" => profiles}))
    end

    Ontic.TestEnv.put(Ontic.Runtime.Profiles, root: root, check_installed: false)
    name = "Garden #{System.unique_integer([:positive])}"
    {:ok, garden} = Ontic.Projects.create(:owner, %{name: name, domain: :personal})

    judges = Trials.judges(%{c.experiment | project_id: garden.id})
    assert judges != []
    assert judges == Enum.uniq_by(judges, & &1.harness)

    for judge <- judges do
      assert judge.profile == "personal"
      assert is_binary(judge.model)
    end
  end
end
