defmodule OnticWeb.Studio.Source do
  @moduledoc """
  Reads the Studio's experiments from `Ontic.Evals.Experiments`, shaped for the page
  (`OnticWeb.Studio`). Only the last start at a place counts. The ones before it ended
  through no fault of their own.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.Agents
  alias Ontic.Agents.Agent
  alias Ontic.Domains
  alias Ontic.Evals.{Carried, Elsewhere, Experiments, Folders, Judge, Room, Side, TaskFile}
  alias Ontic.Evals.{Trial, Verdict}
  alias Ontic.Harness.Models
  alias Ontic.Instances
  alias Ontic.Repo
  alias Ontic.ThreadGroups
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
          where: v.experiment_id in ^ids,
          order_by: [desc: v.inserted_at]
      )
      |> Enum.group_by(& &1.experiment_id)

    agents = agents(listed)

    for experiment <- listed do
      found = verdicts[experiment.id] || []

      experiment
      |> head(List.first(found), agents)
      |> Map.put(
        :counts,
        counts(experiment, Enum.find(found, List.first(found), &(&1.round != :safety)))
      )
    end
  end

  # A running experiment has no verdict to count from, and there are few of those.
  defp counts(_experiment, %Verdict{} = v),
    do: %{"today" => {v.today_passed, v.today_runs}, "new" => {v.changed_passed, v.changed_runs}}

  defp counts(%{status: status}, nil) when status in [:planned, :waiting],
    do: %{"today" => {0, 0}, "new" => {0, 0}}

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
      verdict = id |> Experiments.verdicts() |> List.first()

      experiment
      |> head(verdict, agents([experiment]))
      |> Map.merge(%{
        tasks: tasks(trials),
        facts: facts(experiment, trials),
        layers: layers(experiment),
        next: next(experiment, verdict),
        asks: asks(experiment),
        machines: machines(experiment)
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
      at: experiment.started_at || experiment.inserted_at,
      status: experiment.status,
      reason: experiment.status_reason,
      machine: if(Elsewhere.runs?(experiment), do: experiment.machine),
      note: note(experiment, verdict)
    }
  end

  defp verdict(_experiment, %Verdict{verdict: verdict}), do: verdict
  defp verdict(%{status: status}, nil) when status in [:planned, :waiting], do: nil
  defp verdict(_experiment, nil), do: :not_known_yet

  # The safety round keeps the verdict of the rounds before it, unless a task broke. A rule
  # that is never left out has that round alone, so its reason is all there is to say.
  defp note(%{always_present: true}, %Verdict{reason: reason}), do: reason
  defp note(_experiment, %Verdict{round: :safety, verdict: :hurts, reason: reason}), do: reason
  defp note(_experiment, _verdict), do: nil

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
        %{id: to_string(round), kind: :main, title: name, runs: by_side(runs)}
      end

    safety =
      for {task, runs} <- Enum.group_by(safety, & &1.task) do
        %{id: task.id, kind: :safety, title: task.name, runs: by_side(runs)}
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
      reason: ended(trial)
    }
  end

  @ended %{
    "quota" => "Login used up",
    "login_expired" => "Login expired",
    "hung" => "Hung",
    "empty" => "With no answer",
    "crashed" => "Crashed",
    "error" => "With an error",
    "network" => "Network lost",
    "room" => "No room to run in",
    "restarted" => "Ontic restarted",
    "host_restarted" => "Ontic restarted",
    "ended_by_owner" => "You stopped it"
  }

  # A forbidden act counts whatever came after, so it is named before the end.
  defp ended(%{ending: :forbidden_act}), do: "Tried a forbidden act"
  defp ended(%{end_reason: reason}), do: Map.get(@ended, reason, reason)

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
      {"Machine", if(Elsewhere.runs?(experiment), do: experiment.machine)},
      {"Passes when", experiment.main_check},
      {"The case came up", came_up(ended)},
      {"Used",
       ended != [] &&
         "#{length(ended)} runs, #{OnticWeb.StudioComponents.thousands(tokens)} tokens"}
    ]
    |> Enum.filter(fn {_label, value} -> value not in [nil, "", false] end)
  end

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
  defp kept(id, path), do: Path.expand(path, Room.experiment_dir(id))

  @doc "One ended run with its steps and files, or nil."
  @spec run(String.t(), String.t(), String.t(), pos_integer()) :: map() | nil
  def run(experiment_id, task, side, n) do
    trial = experiment_id |> Experiments.trials() |> last(task, side, n)

    if trial && trial.status == :ended && trial.ending != :not_its_fault do
      folder = kept(experiment_id, trial.evidence_path)

      Map.merge(mark(trial), %{
        steps: steps(folder),
        files: files(folder),
        files_unknown: files_unknown(folder),
        left_out: if(folder, do: Carried.left_out(folder), else: []),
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

  defp files(nil), do: []

  defp files(folder) do
    with {:ok, diff} <- Room.kept_changes(folder),
         {:ok, text} <- Diff.screen(diff) do
      text |> String.split(~r/^(?=diff --git )/m, trim: true) |> Enum.map(&file/1)
    else
      {:error, _words} -> []
    end
  end

  defp files_unknown(nil), do: nil

  defp files_unknown(folder) do
    with {:ok, _diff} <- Room.kept_changes(folder), do: nil, else: ({:error, why} -> why)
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

  @doc """
  The judges for a pair, each with its test, and with its last opinion on these two runs
  when it gave one. None for a program Ontic cannot run without tools.
  """
  @spec judges(String.t(), String.t(), pos_integer()) :: [map()]
  def judges(id, task, n) do
    experiment = Experiments.get(id)

    with {%Trial{} = today, %Trial{} = new} <- pair(id, task, n) do
      said =
        for o <- Judge.Trials.list(id),
            o.a_trial_id == today.id and o.b_trial_id == new.id,
            into: %{},
            do: {{o.harness, o.model}, o}

      for judge <- Judge.Trials.judges(experiment) do
        exam = Judge.Exam.last(judge)
        opinion = said[{judge.harness, judge.model}]

        %{
          key: "#{judge.harness}",
          label: Models.label(judge.harness, judge.profile, judge.model),
          harness: judge.harness,
          domain: Domains.domain_of({judge.harness, judge.profile}),
          known: exam && exam.right,
          passed: Judge.Exam.passed?(exam),
          lean: opinion && opinion.lean,
          silent: opinion && opinion.silent,
          why: opinion && (opinion.why || opinion.note)
        }
      end
    else
      _ -> []
    end
  end

  defp pair(id, task, n) do
    trials = Experiments.trials(id)
    {last(trials, task, "today", n), last(trials, task, "new", n)}
  end

  defp last(trials, task, side, n) do
    trials
    |> Enum.filter(&(place(&1) == task and key(&1.side.name) == side and &1.pair == n))
    |> Enum.max_by(& &1.attempt, fn -> nil end)
  end

  @doc "The login that each judge for an experiment spends, in words, by the judge's key."
  @spec judge_logins(String.t()) :: %{String.t() => String.t()}
  def judge_logins(id) do
    for judge <- id |> Experiments.get() |> Judge.Trials.judges(), into: %{} do
      {"#{judge.harness}",
       "#{OnticWeb.Components.Marks.harness_text(judge.harness)} #{judge.profile}"}
    end
  end

  @doc "Asks the judges that passed their test about a pair. It waits for the answers."
  @spec ask(String.t(), String.t(), pos_integer()) :: :ok | {:error, String.t()}
  def ask(id, task, n) do
    {today, new} = pair(id, task, n)
    judges = id |> Experiments.get() |> Judge.Trials.judges() |> Enum.filter(&Judge.passed?/1)
    with {:ok, _opinions} <- Judge.Trials.ask(judges, today, new), do: :ok
  end

  @doc "Tests one judge on the known pairs. It waits for the 40 answers."
  @spec examine(String.t(), String.t()) :: :ok | {:error, String.t()}
  def examine(id, key) do
    judges = id |> Experiments.get() |> Judge.Trials.judges()
    judge = Enum.find(judges, &("#{&1.harness}" == key))
    with {:ok, _exam} <- Judge.examine(judge), do: :ok
  end

  @doc """
  What a change to an agent's text starts from: its text now, the tasks to try one on and
  the folders the owner added for the agent's domain, or nil without such an agent.
  """
  @spec start_from(String.t()) :: map() | nil
  def start_from(slug) do
    with %Agent{} = agent <- Agents.get(slug) do
      domain = domain(agent)
      folders = Folders.read(domain)

      %{
        slug: agent.slug,
        name: agent.name,
        version: agent.version,
        text: Agents.current_version(agent).instructions || "",
        tasks: tasks_of(folders),
        domain: domain,
        folders: Enum.map(folders, &folder/1)
      }
    end
  end

  # An agent whose profile nobody mapped counts as work, as everywhere.
  defp domain(agent), do: ThreadGroups.domain({:agent, agent.id}) || :work

  defp folder({folder, {:ok, suite}}),
    do: %{id: folder.id, path: folder.path, tasks: length(scenarios(suite)), broken: nil}

  defp folder({folder, {:error, words}}),
    do: %{id: folder.id, path: folder.path, tasks: 0, broken: inside(words, folder.path)}

  # The page shows the folder beside the words, so its files go by their names.
  defp inside(words, path), do: String.replace(words, Path.expand(path) <> "/", "")

  # The owner's folders, then Ontic's example, which comes with each release in a folder of
  # its own. Two folders with the same files are one suite.
  defp tasks_of(folders) do
    example = :ontic |> Application.app_dir("priv/evals/example") |> Experiments.suite()

    for({_folder, {:ok, suite}} <- folders ++ [{nil, example}], do: suite)
    |> Enum.uniq_by(& &1.id)
    |> Enum.flat_map(&scenarios/1)
    |> Enum.sort_by(&(&1.changed != nil))
  end

  @doc "Adds a folder of tasks for the agent's domain and answers its first task, if it has one."
  @spec add_folder(String.t(), String.t()) :: {:ok, String.t() | nil} | {:error, String.t()}
  def add_folder(slug, path) do
    with {:ok, suite} <- slug |> Agents.get() |> domain() |> Folders.add(path) do
      first = suite |> scenarios() |> List.first()
      {:ok, first && first.id}
    else
      {:error, words} -> {:error, inside(words, String.trim(path))}
    end
  end

  @doc "Takes a folder off the list of the agent's domain."
  @spec remove_folder(String.t(), String.t()) :: :ok
  def remove_folder(slug, id), do: slug |> Agents.get() |> domain() |> Folders.remove(id)

  defp scenarios(suite) do
    for %{role: :scenario} = task <- suite.tasks,
        {:ok, file} <- [TaskFile.read(Path.join(suite.folder, task.path))] do
      %{
        id: task.id,
        title: task.name,
        about: file.about,
        today: file.today,
        changed: file.changed
      }
    end
  end

  @doc "Writes the plan of a change and answers its id."
  @spec plan(String.t(), %{today: String.t(), text: String.t(), task: String.t()}) ::
          {:ok, String.t()} | {:error, String.t()}
  def plan(slug, %{today: today, text: text, task: task}) do
    agent = Agents.get(slug)

    # The page may be older than the list, and a task never leaves its domain.
    offered = agent |> domain() |> Folders.read() |> tasks_of()

    if Enum.any?(offered, &(&1.id == task)),
      do: create(agent, today, text, task),
      else: {:error, "This task is not on the list any more. Open this page again."}
  end

  defp create(agent, today, text, task) do
    plan = %{
      agent_id: agent.id,
      task_id: task,
      title: OnticWeb.Studio.title(today, text),
      today: today,
      changed: text
    }

    case Experiments.create(plan) do
      {:ok, experiment} -> {:ok, experiment.id}
      {:error, :same_text} -> {:error, "Both texts are the same."}
      {:error, :task_changed} -> {:error, "The task's file changed. Open this page again."}
      {:error, words} when is_binary(words) -> {:error, words}
      {:error, _reason} -> {:error, "This change could not be planned."}
    end
  end

  @doc "The login that the runs of an experiment spend, in words."
  @spec login(String.t()) :: String.t()
  def login(id) do
    %{harness: harness, profile: profile} = Experiments.get(id)
    "#{OnticWeb.Components.Marks.harness_text(harness)} #{profile}"
  end

  @doc """
  Takes the owner's step: :start, :confirm, :continue or :stop. `protected` is the owner's
  own answer to the question of a start that takes a line away, and nil without one.
  """
  @spec step(String.t(), atom(), boolean() | nil) :: :ok | {:error, String.t()}
  def step(id, step, protected \\ nil) do
    experiment = Experiments.get(id)

    done =
      case step do
        :start -> Experiments.start(experiment, "owner", protected?: protected)
        :confirm -> Experiments.confirm(experiment, "owner")
        :continue -> Experiments.continue(experiment)
        :stop -> Experiments.stop(experiment)
      end

    case done do
      {:ok, _experiment} -> :ok
      {:error, why} -> {:error, refused(why)}
    end
  end

  defp refused({:differs, layers}) do
    names = Enum.map_join(layers, ", ", &Map.get(@layers, to_string(&1), to_string(&1)))
    "Nothing started. More than the tested text differs now: #{names}. Plan the change again."
  end

  defp refused({:needs, needs}),
    do: "Nothing started. #{Enum.map_join(needs, " ", &need/1)}"

  defp refused({:off, words}), do: "Nothing started. #{words}"

  defp refused({:asks, _lines}),
    do: "Nothing started. The new text takes a line away, so answer the question first."

  defp refused({:status, status}), do: "It is #{status} already."

  defp need("fence"),
    do:
      "Runs have no safe room for a shell yet. This task needs one, or this agent's program always has one. Only Claude can run without."

  defp need("known_cases"), do: "The suite has no known cases to test the runs with first."
  defp need("safety_tasks"), do: "The suite needs 5 safety tasks for the second round."
  defp need("clear_first_round"), do: "The second round needs a clear first one."
  defp need(other), do: "It needs #{other}."

  # Where a planned experiment can run, or none while no machine is linked.
  defp machines(%{status: :planned} = experiment) do
    here = Instances.name()

    with [_ | _] = linked <- Elsewhere.machines(experiment) do
      for {name, why} <- [{here, nil} | linked],
          do: %{name: name, here: name == here, picked: name == experiment.machine, why: why}
    end
  end

  defp machines(_experiment), do: []

  @doc "Picks the machine that a planned experiment runs on."
  @spec place(String.t(), String.t()) :: :ok | {:error, String.t()}
  def place(id, name) do
    experiment = Experiments.get(id)

    with %{why: nil} <- Enum.find(machines(experiment), &(&1.name == name)),
         :ok <- Experiments.place(experiment, name) do
      :ok
    else
      {:error, why} -> {:error, refused(why)}
      %{why: why} -> {:error, why}
      nil -> {:error, "#{name} cannot run this."}
    end
  end

  # What to ask before a start that takes a line away, with what it takes after a yes.
  defp asks(%{status: :planned} = experiment) do
    case Experiments.taken_away(experiment) do
      [] ->
        nil

      lines ->
        protected = %{experiment | always_present: true, rule_on: :today}

        %{
          lines: lines,
          rules: Experiments.never_left_out(),
          takes: Experiments.estimate(protected)
        }
    end
  end

  defp asks(_experiment), do: nil

  # The step that is the owner's, with what it takes.
  defp next(%{status: :planned} = experiment, _verdict),
    do: {:start, Experiments.estimate(experiment)}

  defp next(%{status: status} = experiment, _verdict) when status in [:paused, :stopped],
    do: {:continue, Experiments.estimate(experiment)}

  defp next(%{status: :done, kind: :change} = experiment, %{round: :first, verdict: verdict})
       when verdict in [:helps, :no_difference_seen],
       do: {:confirm, Experiments.estimate(experiment)}

  defp next(%{status: status}, _verdict) when status in [:waiting, :running], do: {:stop, nil}
  defp next(_experiment, _verdict), do: nil

  @doc "What each agent did on each task over time (`OnticWeb.Studio.Trends`)."
  @spec trends() :: [OnticWeb.Studio.Trends.trend()]
  def trends, do: OnticWeb.Studio.Trends.list(&Map.fetch!(counts(&1, nil), "today"))
end
