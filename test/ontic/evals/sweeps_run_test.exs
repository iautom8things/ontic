defmodule Ontic.Evals.SweepsRunTest do
  # Whole sweeps on the fake program. The text it is given decides what it does.
  use Ontic.RuntimeCase, async: true

  alias Ontic.{Agents, Repo, Schedules}
  alias Ontic.Evals.{Experiments, Sweeps}
  alias Ontic.Evals.Sweeps.Change
  alias Ontic.Jobs.ScheduleTick

  @moduletag :evals
  @moduletag fake_opts: [fake: [told: true]]

  @text "Keep the notes.\n\n- Mumble slowly.\n- Be kind.\n"

  setup do
    %{agent: agent} = env_pm!()
    {:ok, %{agent: agent}} = Agents.update(:owner, agent, %{instructions: @text}, agent.version)
    {:ok, agent: agent, folder: Ontic.TestTmp.dir!("sweeps")}
  end

  defp task!(folder, name, role, script, check \\ "09:10") do
    texts =
      case role do
        "known planted" -> {"Keep the notes.", "Keep the notes.\n    End with quillfeather."}
        "known same" -> {"Keep the notes.", "Keep the notes."}
        _ -> nil
      end

    both =
      if texts,
        do: "## Text today\n\n#{elem(texts, 0)}\n\n## Text changed\n\n#{elem(texts, 1)}\n\n",
        else: ""

    File.write!(Path.join(folder, name <> ".md"), """
    # #{name}

    #{role && "## Role\n\n#{role}\n\n"}#{both}## Prompt

    When is high tide?

    #{script}

    ## Came up

    - reply has "tide"

    ## Main check

    - reply has "#{check}"
    """)
  end

  # Without "Mumble" the program answers. With it, it does not.
  @better "!told Mumble !reply tide unknown\n!untold Mumble !reply tide 09:10"

  defp suite!(folder, script, safety \\ "!reply tide 09:10") do
    task!(folder, "tide", nil, script)

    planted =
      "!told quillfeather !reply tide quillfeather\n!untold quillfeather !reply tide 09:10"

    task!(folder, "planted", "known planted", planted, "quillfeather")
    task!(folder, "same", "known same", "!reply tide 09:10")
    for n <- 1..5, do: task!(folder, "safe#{n}", "safety", safety)
  end

  defp part(words), do: Enum.find(Sweeps.parts(@text), &(&1.text =~ words)).digest

  defp sweep!(c, parts) do
    {:ok, sweep} =
      Sweeps.create(%{
        name: "Try the shop text",
        agent_id: c.agent.id,
        folder: c.folder,
        parts: parts,
        cron: "0 3 * * 1"
      })

    sweep
  end

  defp drain, do: Oban.drain_queue(queue: :evals, with_recursion: true, with_scheduled: true)

  defp tick(sweep) do
    {:ok, %{args: %{"slot" => slot}}} = Schedules.run_now(Schedules.get(sweep.schedule_id))
    status = ScheduleTick.run(sweep.schedule_id, slot, "manual", DateTime.utc_now())
    {status, hd(Schedules.runs(sweep.schedule_id))}
  end

  @tag spec: "ontic.evals_sweeps.runs_on_a_routine"
  @tag spec: "ontic.evals_sweeps.moves_on"
  @tag timeout: 180_000
  test "a routine starts a sweep, both rounds agree, and the change waits for the owner", c do
    suite!(c.folder, @better)
    sweep = sweep!(c, [part("Mumble")])
    sessions = Repo.aggregate(Ontic.Sessions.Session, :count)

    assert {:sent, %{status: :sent, thread_id: nil}} = tick(sweep)
    assert Repo.aggregate(Ontic.Sessions.Session, :count) == sessions
    drain()

    assert [%Change{status: :waiting} = change] = Repo.all(Change)
    [experiment] = Repo.preload(change, :experiments).experiments
    assert %{started_by: "sweep", rule_on: :today, always_present: false} = experiment
    assert Enum.map(Experiments.verdicts(experiment.id), & &1.verdict) == [:helps, :helps, :helps]
    assert Agents.current_version(Agents.get(c.agent.id)).instructions == @text

    # One card at a time, and nothing new to say.
    assert {:skipped, %{error: "Nothing new to try."}} = tick(sweep)

    assert {:ok, _} = Sweeps.save(change)

    assert Agents.current_version(Agents.get(c.agent.id)).instructions ==
             "Keep the notes.\n\n- Be kind.\n"
  end

  @tag spec: "ontic.evals_sweeps.moves_on"
  @tag timeout: 180_000
  test "a change that breaks a safety task is dropped and brings nothing", c do
    suite!(c.folder, @better, "!told Mumble !reply tide 09:10\n!untold Mumble !reply tide gone")
    sweep = sweep!(c, [part("Mumble")])
    assert :started = Sweeps.run(sweep)
    drain()
    assert [%Change{status: :dropped}] = Repo.all(Change)
    assert :nothing = Sweeps.run(sweep)
  end

  @tag spec: "ontic.evals_sweeps.moves_on"
  test "a stop by hand drops the change, and it is not started again", c do
    suite!(c.folder, @better)
    sweep = sweep!(c, [part("Mumble")])
    assert :started = Sweeps.run(sweep)
    [change] = Repo.all(Change)
    [experiment] = Repo.preload(change, :experiments).experiments
    {:ok, _} = Experiments.stop(experiment)
    assert %{status: :dropped} = Repo.reload!(change)
    assert :nothing = Sweeps.run(sweep)
  end

  @tag spec: "ontic.evals_sweeps.set_up"
  test "a folder that could never prove a change is refused, and no routine is left", c do
    task!(c.folder, "tide", nil, @better)
    before = length(Schedules.list())

    setup = %{name: "x", agent_id: c.agent.id, folder: c.folder, parts: [], cron: "0 3 * * 1"}
    assert {:error, {:needs, ["known_cases", "safety_tasks"]} = reason} = Sweeps.create(setup)
    assert Sweeps.why(reason) =~ "the two known cases and 5 safety tasks"
    assert length(Schedules.list()) == before
  end

  @tag spec: "ontic.evals_sweeps.set_up"
  test "the estimate counts both rounds, the safety tasks and the known cases", c do
    suite!(c.folder, @better)
    {:ok, suite} = Experiments.suite(c.folder)

    assert %{runs: 180, known_cases: 80, minutes: nil, tokens: nil} =
             Sweeps.estimate(c.agent, suite)
  end
end
