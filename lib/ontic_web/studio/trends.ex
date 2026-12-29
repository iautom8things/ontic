defmodule OnticWeb.Studio.Trends do
  @moduledoc """
  An agent's results on one task over time (ontic.studio.trends), from the tests the Studio
  has. Only today's side counts, and only when its text is a saved version of the agent's
  instructions: a text that was only tried says nothing about the agent.

  A test runs one task, so each task has a line of its own. A line over a whole folder would
  join other tasks from point to point.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.Agents.{Agent, Version}
  alias Ontic.Evals.{Experiment, Room, Verdict}
  alias Ontic.Harness.Models
  alias Ontic.Repo

  @type point :: %{
          id: String.t(),
          at: DateTime.t(),
          count: OnticWeb.Studio.count(),
          set: term(),
          model: String.t(),
          version: pos_integer()
        }
  @type trend :: %{id: String.t(), title: String.t(), about: String.t(), points: [point()]}

  @doc """
  The trends, the one with the newest test first, each with its points oldest first. `count`
  answers `{passed, scored}` of a test that ended before it had a verdict. `set` differs when
  the task's file or its main check changed, so the points on either side do not compare.
  """
  @spec list((Experiment.t() -> OnticWeb.Studio.count())) :: [trend()]
  def list(count) do
    tests = tests()
    verdicts = verdicts(tests)
    ids = tests |> Enum.map(& &1.agent_id) |> Enum.uniq()
    names = Map.new(Repo.all(from a in Agent, where: a.id in ^ids, select: {a.id, a.name}))
    versions = versions(ids)

    points =
      for %{agent_id: agent} = test when is_map_key(names, agent) <- tests,
          version = version(versions[agent], test),
          {_passed, scored} = counted = counted(verdicts[test.id], test, count),
          scored > 0,
          do: {test, version, counted}

    points
    |> Enum.group_by(fn {%{task: task} = test, _version, _count} ->
      {test.agent_id, task.suite.folder, task.path}
    end)
    |> Enum.map(fn {{agent, _folder, _path}, points} -> trend(names[agent], points) end)
    |> Enum.sort_by(&List.last(&1.points).at, {:desc, DateTime})
  end

  # The known cases test the runs and not the agent. A rule that is never left out has no round.
  defp tests do
    Repo.all(
      from e in Experiment,
        where: e.kind == :change and e.question == :in_your_setup and not e.always_present,
        where: e.status in [:running, :paused, :done, :stopped],
        where: not is_nil(e.agent_id) and not is_nil(e.started_at),
        order_by: [asc: e.started_at],
        preload: [:sides, task: :suite]
    )
  end

  # The newest verdict of each round.
  defp verdicts(tests) do
    Repo.all(
      from v in Verdict,
        where: v.experiment_id in ^Enum.map(tests, & &1.id) and v.round in [:first, :second],
        order_by: [asc: v.inserted_at],
        select: {v.experiment_id, v.round, {v.today_passed, v.today_runs}}
    )
    |> Enum.group_by(&elem(&1, 0), &{elem(&1, 1), elem(&1, 2)})
    |> Map.new(fn {id, rounds} -> {id, rounds |> Map.new() |> Map.values()} end)
  end

  # Both rounds ran the same text on the same task, so they count together.
  defp counted([_ | _] = rounds, _test, _count),
    do: Enum.reduce(rounds, fn {passed, runs}, {p, r} -> {p + passed, r + runs} end)

  # Its count still grows.
  defp counted(nil, %{status: :running}, _count), do: {0, 0}
  defp counted(nil, test, count), do: count.(test)

  defp versions(ids) do
    Repo.all(
      from v in Version,
        where: v.agent_id in ^ids,
        order_by: [desc: v.n],
        select: {v.agent_id, v.n, v.instructions, v.inserted_at}
    )
    |> Enum.group_by(&elem(&1, 0), fn {_agent, n, text, at} ->
      {n, Room.digest(text || ""), at}
    end)
  end

  # A version is saved for a new model or tool too. The number is that of the save that brought
  # the text, so it changes with the text alone.
  defp version(versions, %{sides: sides, inserted_at: at}) do
    %{text_digest: digest} = Enum.find(sides, &(&1.name == :today))

    versions
    |> Enum.drop_while(fn {_n, text, saved} ->
      text != digest or DateTime.after?(saved, at)
    end)
    |> Enum.take_while(fn {_n, text, _saved} -> text == digest end)
    |> List.last()
    |> then(&(&1 && elem(&1, 0)))
  end

  defp trend(name, points) do
    {newest, _version, _count} = List.last(points)
    models = models(Enum.map(points, &elem(&1, 0)))

    %{
      id: newest.task_id <> newest.agent_id,
      title: newest.task.name,
      about: name,
      points:
        for {test, version, count} <- points do
          %{
            id: test.id,
            at: test.started_at,
            count: count,
            set: {test.task.digest, test.main_check},
            model: models[setup(test)],
            version: version
          }
        end
    }
  end

  # A name for each model the points ran on. Effort shows once it changed, and the full id where
  # two releases share a name.
  defp models(tests) do
    setups = tests |> Enum.map(&setup/1) |> Enum.uniq()
    efforts? = setups |> Enum.uniq_by(&elem(&1, 2)) |> length() > 1

    named =
      for {harness, model, effort} = setup <- setups do
        effort = if efforts?, do: effort
        {setup, Models.with_effort(model, effort) || Models.name(harness)}
      end

    shared = named |> Enum.frequencies_by(&elem(&1, 1))

    Map.new(named, fn {{_harness, model, _effort} = setup, name} ->
      {setup, if(shared[name] > 1 and model, do: model, else: name)}
    end)
  end

  defp setup(test), do: {test.harness, test.reported_model || test.model, test.effort}
end
