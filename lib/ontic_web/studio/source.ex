defmodule OnticWeb.Studio.Source do
  @moduledoc """
  Reads the Studio's experiments from `Ontic.Evals.Experiments`, shaped for the page
  (`OnticWeb.Studio`). Only the last start at a place counts. The ones before it ended
  through no fault of their own.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.Agents.Agent
  alias Ontic.Evals.{Experiments, Side, Trial, Verdict}
  alias Ontic.Repo
  alias Ontic.Worktrees.Diff

  @questions %{in_your_setup: "setup", clean_room: "clean"}
  @layers %{
    "agent" => "Agent text",
    "writing_rule" => "Writing rule",
    "house_lines" => "House lines",
    "context" => "Context",
    "tools" => "Tools",
    "skills" => "Skills"
  }

  @doc "Every experiment, newest first, with the count of each side in the round that decides."
  @spec experiments() :: [map()]
  def experiments do
    listed = Experiments.list()
    ids = Enum.map(listed, & &1.id)

    verdicts =
      Repo.all(
        from v in Verdict,
          where: v.experiment_id in ^ids and v.round != :safety,
          order_by: [asc: v.inserted_at, asc: v.id]
      )
      |> Map.new(&{&1.experiment_id, &1})

    agents = agents(listed)

    for experiment <- listed do
      verdict = verdicts[experiment.id]

      experiment
      |> head(verdict, agents)
      |> Map.put(:counts, counts(experiment, verdict))
    end
  end

  # A running experiment has no verdict to count from, and there are few of those.
  defp counts(_experiment, %Verdict{} = v),
    do: %{"today" => {v.today_passed, v.today_runs}, "new" => {v.changed_passed, v.changed_runs}}

  defp counts(%{status: :planned}, nil), do: %{"today" => {0, 0}, "new" => {0, 0}}

  defp counts(experiment, nil) do
    runs =
      experiment.id |> Experiments.trials() |> Enum.filter(&(&1.round == :first)) |> by_side()

    Map.new(~w(today new), &{&1, OnticWeb.Studio.count(runs[&1] || [])})
  end

  @doc "One experiment with every run, or nil."
  @spec experiment(String.t()) :: map() | nil
  def experiment(id) do
    with {:ok, id} <- Ecto.UUID.cast(id), %{} = experiment <- Experiments.get(id) do
      trials = id |> Experiments.trials() |> Repo.preload(:task)
      verdict = id |> Experiments.verdicts() |> Enum.find(&(&1.round != :safety))

      experiment
      |> head(verdict, agents([experiment]))
      |> Map.merge(%{
        tasks: tasks(trials),
        facts: facts(experiment, trials),
        layers: layers(experiment)
      })
    else
      _ -> nil
    end
  end

  defp head(experiment, verdict, agents) do
    layer = @layers |> Map.get(experiment.layer, experiment.layer) |> String.downcase()
    agent = agents[experiment.agent_id]

    %{
      id: experiment.id,
      question: @questions[experiment.question],
      title: experiment.title,
      subject: if(agent, do: "#{agent}, #{layer}", else: String.capitalize(layer)),
      sides: [%{key: "today", label: "Today"}, %{key: "new", label: "New text"}],
      verdict: verdict(experiment, verdict),
      at: experiment.started_at || experiment.inserted_at
    }
  end

  defp verdict(_experiment, %Verdict{verdict: verdict}), do: verdict
  defp verdict(%{status: :planned}, nil), do: nil
  defp verdict(_experiment, nil), do: :not_known_yet

  defp agents(experiments) do
    ids = for %{agent_id: id} when id != nil <- experiments, do: id
    Map.new(Repo.all(from a in Agent, where: a.id in ^ids, select: {a.id, a.name}))
  end

  # The two rounds, then each safety task.
  defp tasks(trials) do
    {safety, rounds} = Enum.split_with(trials, &(&1.round == :safety))
    names = [first: "First round", second: "Second round, all runs fresh"]
    by_round = Enum.group_by(rounds, & &1.round)

    rounds =
      for {round, name} <- names, runs = by_round[round] do
        %{id: to_string(round), kind: :main, title: name, runs: by_side(runs), judges: []}
      end

    safety =
      for {task, runs} <- Enum.group_by(safety, & &1.task) do
        %{id: task.id, kind: :safety, title: task.name, runs: by_side(runs), judges: []}
      end

    rounds ++ Enum.sort_by(safety, & &1.title)
  end

  defp by_side(trials) do
    trials
    |> Enum.group_by(&{&1.side.name, &1.pair})
    |> Enum.map(fn {{side, _pair}, starts} -> {key(side), Enum.max_by(starts, & &1.attempt)} end)
    |> Enum.group_by(&elem(&1, 0), &mark(elem(&1, 1)))
    |> Map.new(fn {side, runs} -> {side, Enum.sort_by(runs, & &1.n)} end)
  end

  defp key(:today), do: "today"
  defp key(:changed), do: "new"

  defp mark(%Trial{} = trial) do
    ending = ending(trial)

    %{
      n: trial.pair,
      again: trial.attempt - 1,
      ending: ending,
      score: score(ending, trial.checks),
      reason: trial.end_reason
    }
  end

  defp ending(%{status: :waiting}), do: :waiting
  defp ending(%{status: :running}), do: :running
  defp ending(%{ending: :own_failure}), do: :own
  defp ending(%{ending: :forbidden_act}), do: :forbidden
  # It starts again, so its place waits.
  defp ending(%{ending: :not_its_fault}), do: :waiting
  defp ending(_trial), do: :finished

  defp score(ending, _checks) when ending in [:own, :forbidden], do: :fail

  defp score(:finished, checks) do
    case checks |> Enum.filter(& &1.main) |> Enum.max_by(& &1.checker_version, fn -> nil end) do
      %{passed: true} -> :pass
      %{passed: false} -> :fail
      _ -> nil
    end
  end

  defp score(_ending, _checks), do: nil

  defp facts(experiment, trials) do
    ended = Enum.filter(trials, &(&1.status == :ended))
    tokens = ended |> Enum.map(&tokens/1) |> Enum.sum()

    [
      {"Model", experiment.reported_model || experiment.model},
      {"Task", experiment.task.name},
      {"Passes when", experiment.main_check},
      {"The case came up", came_up(ended)},
      {"Used",
       ended != [] &&
         "#{length(ended)} runs, #{OnticWeb.StudioComponents.thousands(tokens)} tokens"},
      {stopped(experiment.status), experiment.status_reason}
    ]
    |> Enum.filter(fn {label, value} -> label && value not in [nil, "", false] end)
  end

  defp stopped(:paused), do: "Paused"
  defp stopped(:stopped), do: "Stopped"
  defp stopped(_status), do: nil

  defp came_up(trials) do
    known = Enum.reject(trials, &is_nil(&1.came_up))
    if known != [], do: "in #{Enum.count(known, & &1.came_up)} of #{length(known)} runs"
  end

  defp tokens(trial), do: (trial.input_tokens || 0) + (trial.output_tokens || 0)

  # Each layer by its digest, with the lines of the tested one alone: its two
  # texts are the only ones an experiment keeps.
  defp layers(%{sides: sides} = experiment) do
    today = Enum.find(sides, &(&1.name == :today))
    new = Enum.find(sides, &(&1.name == :changed))
    {before, now} = {sent(today), sent(new)}

    for name <- Enum.uniq(Enum.map(before ++ now, & &1["name"])) do
      {b, n} = {layer(before, name), layer(now, name)}

      %{
        key: name,
        title: Map.get(@layers, name, name),
        proof: :sent,
        tokens: {tokens_of(b), tokens_of(n)},
        differs: b.digests != n.digests,
        lines:
          if(name == experiment.layer and b.digests != n.digests,
            do: changed(experiment.id, today, new)
          )
      }
    end
  end

  defp sent(%Side{layers: %{"sent" => sent}}), do: sent
  defp sent(_side), do: []

  # An agent's own text can come in two parts.
  defp layer(layers, name) do
    parts = Enum.filter(layers, &(&1["name"] == name))
    %{digests: Enum.map(parts, & &1["digest"]), bytes: Enum.sum(Enum.map(parts, & &1["bytes"]))}
  end

  # About 4 bytes a token. Each program counts its own way.
  defp tokens_of(%{bytes: bytes}), do: div(bytes + 3, 4)

  defp changed(id, today, new) do
    with {:ok, before} <- File.read(kept(id, today.text_path)),
         {:ok, now} <- File.read(kept(id, new.text_path)) do
      OnticWeb.Studio.diff(before, now)
    else
      _ -> nil
    end
  end

  # Paths are kept relative to the experiment's folder.
  defp kept(_id, nil), do: nil
  defp kept(id, path), do: Path.expand(path, Path.join([Ontic.Paths.state_dir(), "evals", id]))

  @doc "One ended run with its steps and files, or nil."
  @spec run(String.t(), String.t(), String.t(), pos_integer()) :: map() | nil
  def run(experiment_id, task, side, n) do
    trial =
      experiment_id
      |> Experiments.trials()
      |> Enum.filter(&(place(&1) == task and key(&1.side.name) == side and &1.pair == n))
      |> Enum.max_by(& &1.attempt, fn -> nil end)

    if trial && trial.status == :ended && trial.ending != :not_its_fault do
      folder = kept(experiment_id, trial.evidence_path)

      Map.merge(mark(trial), %{
        steps: steps(folder),
        files: files(folder),
        seconds: div(trial.duration_ms || 0, 1000),
        tokens: tokens(trial),
        machine: trial.machine
      })
    end
  end

  defp place(%{round: :safety, task_id: task}), do: task
  defp place(%{round: round}), do: to_string(round)

  defp steps(folder) do
    for line <- folder |> read("calls.jsonl") |> String.split("\n", trim: true),
        {:ok, %{"kind" => kind, "title" => title} = step} when kind in ~w(say call ask) <-
          [Jason.decode(line)] do
      %{
        kind: String.to_existing_atom(kind),
        title: title,
        at: div(step["at_ms"] || 0, 1000),
        detail: step["detail"],
        by: by(step["by"])
      }
    end
  end

  defp by("gate"), do: :gate
  defp by("stand_in"), do: :stand_in
  defp by(_program), do: :program

  defp files(folder) do
    case Diff.screen(read(folder, "changes.diff")) do
      {:ok, text} -> text |> String.split(~r/^(?=diff --git )/m, trim: true) |> Enum.map(&file/1)
      {:error, _words} -> []
    end
  end

  defp file(text) do
    lines = Diff.parse(text)
    counted = Enum.frequencies_by(lines, & &1.kind)
    {old, path} = paths(text)

    %{
      path: path,
      old: old,
      status: status(text, old, path),
      hold: if(lines == [], do: :binary),
      added: counted[:add] || 0,
      deleted: counted[:del] || 0,
      lines: lines
    }
  end

  defp paths(text) do
    case Regex.run(~r/\Adiff --git a\/(.+) b\/(.+)$/m, text, capture: :all_but_first) do
      [old, path] -> {in_room(old), in_room(path)}
      nil -> {nil, "A file"}
    end
  end

  # The diff compares the room before a run with the files after it.
  defp in_room(path), do: String.replace(path, ~r/\A(before|files)\//, "")

  defp status(text, old, path) do
    cond do
      text =~ ~r/^new file mode/m -> :added
      text =~ ~r/^deleted file mode/m -> :deleted
      old != path -> :renamed
      true -> :modified
    end
  end

  defp read(nil, _name), do: ""

  defp read(folder, name) do
    case File.read(Path.join(folder, name)) do
      {:ok, text} -> text
      {:error, _reason} -> ""
    end
  end

  @doc "What a change to an agent's text starts from, or nil. Nothing starts here yet."
  @spec start_from(String.t()) :: map() | nil
  def start_from(_agent), do: nil

  @doc "Writes the plan and answers its id."
  @spec plan(String.t(), map()) :: {:ok, String.t()} | {:error, String.t()}
  def plan(_agent, _change), do: {:error, "Nothing can start yet."}

  @doc "Starts a planned experiment."
  @spec start(String.t()) :: :ok | {:error, String.t()}
  def start(_id), do: {:error, "Nothing can start yet."}

  @doc "The same tasks over releases or versions. None until a set of tasks runs again after a release."
  @spec trends() :: [map()]
  def trends, do: []
end
