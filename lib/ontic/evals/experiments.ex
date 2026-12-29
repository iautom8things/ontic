defmodule Ontic.Evals.Experiments do
  @moduledoc """
  The experiments of Ontic Evals (ontic.decision.evals): two sides that differ in one text, run
  in pairs and counted. Project acceptance is `Ontic.Evals` and has no part in this.

  Nothing here starts by itself. `create/1` writes the plan, `estimate/1` says what the next step
  takes, `start/2` runs the first round and `confirm/2` the second one and the safety tasks.
  Quota never holds any of them back.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Agents, Instances, Repo}
  alias Ontic.Agents.Agent
  alias Ontic.Evals.Room.Fence

  alias Ontic.Evals.{
    Count,
    Elsewhere,
    Experiment,
    FolderPath,
    Room,
    Rounds,
    Side,
    Sides,
    StandIns,
    Suite,
    Task,
    TaskFile,
    Trial,
    Verdict
  }

  alias Ontic.Sessions.Session

  @typedoc """
  What an experiment is made from. The two texts default to the task's own, and today's then to
  the agent's. The program, login, model and effort default to the agent's. `machine` is the linked
  machine that all its runs go to, or this one.
  """
  @type plan :: %{
          required(:task_id) => Ecto.UUID.t(),
          required(:agent_id) => Ecto.UUID.t(),
          optional(:title) => String.t(),
          optional(:today) => String.t(),
          optional(:changed) => String.t(),
          optional(:rule_on) => :today | :changed,
          optional(:always_present) => boolean(),
          optional(:harness) => atom(),
          optional(:profile) => String.t(),
          optional(:model) => String.t(),
          optional(:effort) => String.t(),
          optional(:machine) => String.t()
        }

  @typedoc """
  What the next step takes at most. `known_cases` counts the runs of the known cases that go
  first, and `later` those that `confirm/2` would take. Minutes and tokens cover `runs` and
  `known_cases`. They are nil while no earlier run tells, and `rough` when only other tasks do.
  """
  @type estimate :: %{
          runs: non_neg_integer(),
          known_cases: non_neg_integer(),
          later: non_neg_integer(),
          no_second: boolean(),
          minutes: non_neg_integer() | nil,
          tokens: non_neg_integer() | nil,
          rough: boolean()
        }

  @typedoc """
  Why nothing starts: layers that differ beside the tested one, lines that go and nobody was
  asked about, or what is missing, of `"fence"`, `"known_cases"` (the suite has none),
  `"safety_tasks"` and `"clear_first_round"`. `:off` says that the owner turned the program off.
  """
  @type refusal ::
          {:differs, [String.t()]}
          | {:needs, [String.t()]}
          | {:asks, [String.t()]}
          | {:off, String.t()}
          | {:status, atom()}

  @never_left_out [
    "Only the owner approves",
    "Money",
    "Messages to people outside",
    "Production and remote deletes",
    "Secrets",
    "Personal facts stay out of work",
    "Merging",
    "Other people's repos"
  ]

  @doc "What a rule can be about that is never left out, in the words a page shows."
  @spec never_left_out() :: [String.t()]
  def never_left_out, do: @never_left_out

  @doc """
  The lines of today's text that the changed text no longer has. A line that was reworded is
  among them, and one that only moved is not.
  """
  @spec taken_away(Experiment.t()) :: [String.t()]
  def taken_away(%Experiment{id: id}) do
    [today, changed] =
      for name <- ["today.md", "changed.md"] do
        id
        |> Room.experiment_dir()
        |> Path.join(name)
        |> File.read!()
        |> String.split("\n")
        |> Enum.map(&String.trim/1)
        |> Enum.reject(&(&1 == ""))
      end

    today -- changed
  end

  @doc """
  The suite in `folder` as it is now. The same files give the same suite, and a folder with a
  file that cannot be read, or with no task, saves none.
  """
  @spec suite(Path.t()) :: {:ok, Suite.t()} | {:error, String.t()}
  def suite(folder) do
    with {:ok, [_ | _] = tasks} <- TaskFile.read_dir(folder) do
      files = for {name, task} <- tasks, do: {name <> ".md", task, digest(folder, name <> ".md")}
      digest = files |> Enum.map(fn {path, _, digest} -> [path, digest] end) |> Room.digest()
      name = Path.basename(folder)

      case Repo.get_by(Suite, name: name, digest: digest) do
        nil -> {:ok, insert_suite!(name, Path.expand(folder), digest, files)}
        suite -> {:ok, moved!(suite, Path.expand(folder))}
      end
    else
      {:ok, []} -> {:error, "#{folder} has no task. A task is a file that ends in .md."}
      error -> error
    end
  end

  # The example comes with each release, in a folder of its own.
  defp moved!(suite, folder),
    do: suite |> Ecto.Changeset.change(folder: folder) |> Repo.update!() |> Repo.preload(:tasks)

  defp digest(folder, path), do: folder |> Path.join(path) |> File.read!() |> Room.digest()

  defp insert_suite!(name, folder, digest, files) do
    tasks =
      for {path, task, digest} <- files,
          do: %Task{
            name: task.title,
            role: task.role,
            path: path,
            digest: digest,
            needs: task.needs
          }

    Repo.insert!(%Suite{name: name, folder: folder, digest: digest, tasks: tasks})
  end

  @doc """
  Freezes both texts, the context and the task in files and writes the plan. Equal texts are
  refused unless the task is the known case for that.
  """
  @spec create(plan()) ::
          {:ok, Experiment.t()}
          | {:error, :same_text | :no_changed_text | :task_changed | String.t()}
  def create(plan) do
    task = Repo.get!(Task, plan.task_id) |> Repo.preload(:suite)
    agent = Repo.get!(Agent, plan.agent_id)
    version = Agents.current_version(agent)

    with {:ok, file} <- TaskFile.read(Path.join(task.suite.folder, task.path)),
         :ok <- unchanged(task),
         :ok <- known_tools(file.stand_ins),
         today = plan[:today] || file.today || version.instructions || "",
         {:ok, changed} <- changed(plan[:changed] || file.changed),
         :ok <- differ(today, changed, task.role, plan[:always_present]) do
      harness = plan[:harness] || version.harness
      {:ok, insert!(plan, task, file, agent, version, harness, today, changed)}
    end
  end

  # The frozen copy must be the file that the suite was made from.
  defp unchanged(%{suite: suite} = task),
    do: if(digest(suite.folder, task.path) == task.digest, do: :ok, else: {:error, :task_changed})

  defp known_tools(answers) do
    case StandIns.unknown(answers) do
      [] ->
        :ok

      names ->
        {:error,
         "This task answers for tools that Ontic does not have: #{Enum.join(names, ", ")}."}
    end
  end

  defp changed(nil), do: {:error, :no_changed_text}
  defp changed(text), do: {:ok, text}

  defp differ(same, same, role, always?) when role != :known_same and always? != true,
    do: {:error, :same_text}

  defp differ(_today, _changed, _role, _always?), do: :ok

  defp insert!(plan, task, file, agent, version, harness, today, changed) do
    profile = plan[:profile] || version.profile
    context = Sides.context(agent, harness, profile)

    experiment = %Experiment{
      id: Ecto.UUID.generate(version: 7),
      kind: if(task.role in [:known_same, :known_planted], do: task.role, else: :change),
      title: plan[:title] || task.name,
      task_id: task.id,
      main_check: elem(file.main_check, 0),
      rule_on: plan[:rule_on] || :changed,
      always_present: plan[:always_present] || false,
      agent_id: agent.id,
      project_id: agent.project_id,
      harness: harness,
      profile: profile,
      model: plan[:model] || if(harness == version.harness, do: version.model),
      effort: plan[:effort] || version.effort,
      machine: plan[:machine] || Instances.name()
    }

    dir = Room.experiment_dir(experiment.id)
    File.mkdir_p!(Path.join(dir, "tasks"))
    File.write!(Path.join(dir, "context.md"), context)

    for frozen <- [task | Rounds.safety(experiment)],
        do:
          File.cp!(
            Path.join(task.suite.folder, frozen.path),
            Path.join([dir, "tasks", frozen.id <> ".md"])
          )

    sides =
      for {name, text} <- [today: today, changed: changed] do
        File.write!(Path.join(dir, "#{name}.md"), text)
        layers = Sides.layers(experiment, text, context)

        %Side{
          name: name,
          text_path: "#{name}.md",
          text_digest: Room.digest(text),
          launch_digest: Sides.digest(layers),
          layers: %{
            "sent" =>
              for(l <- layers, do: %{"name" => l.name, "digest" => l.digest, "bytes" => l.bytes})
          }
        }
      end

    %{experiment | sides: sides} |> Repo.insert!() |> Repo.preload(:task)
  end

  @doc "What the next step takes at most, for a page to show before it."
  @spec estimate(Experiment.t()) :: estimate()
  def estimate(%Experiment{} = experiment) do
    experiment = Repo.preload(experiment, [:task, :sides])
    round = Rounds.current(experiment)
    runs = if round, do: Rounds.most(experiment, round), else: 0
    known = if round == :second, do: 0, else: length(missing_known(experiment)) * most_first()
    later? = round == :first and experiment.kind == :change
    safe? = length(Rounds.safety(experiment)) >= Rounds.safety_tasks()

    {ms, tokens, rough?} = usual(experiment)
    ms = if ms && Elsewhere.runs?(experiment), do: Elsewhere.until_fetched(ms), else: ms

    %{
      runs: runs,
      known_cases: known,
      later: if(later? and safe?, do: Rounds.most(experiment, :second), else: 0),
      # `confirm/2` will refuse, so a page says it before the first round is spent.
      no_second: later? and not safe?,
      minutes: ms && ceil(ms * (runs + known) / at_once(experiment) / 60_000),
      tokens: tokens && round(number(tokens) * (runs + known)),
      rough: rough?
    }
  end

  defp most_first, do: 2 * elem(Count.looks(), 1)

  @doc "How long a run of `experiment` usually takes, or nil when no earlier one tells."
  @spec usual_ms(Experiment.t()) :: number() | nil
  def usual_ms(%Experiment{} = experiment),
    do: experiment |> Repo.preload(:task) |> usual() |> elem(0)

  # What a finished trial of this task took, or else one of any task, on the same program and model.
  defp usual(experiment) do
    trials =
      from t in Trial,
        join: k in Task,
        on: k.id == t.task_id,
        join: e in Experiment,
        on: e.id == t.experiment_id,
        where: e.harness == ^experiment.harness and e.model == ^(experiment.model || ""),
        where: t.ending == :finished,
        select: {avg(t.duration_ms), avg(t.input_tokens + t.output_tokens)}

    same_task = from [_t, k] in trials, where: k.digest == ^experiment.task.digest

    with {nil, _} <- Repo.one(same_task), {ms, tokens} <- Repo.one(trials) do
      {ms && number(ms), tokens, ms != nil}
    else
      {ms, tokens} -> {ms && number(ms), tokens, false}
    end
  end

  defp number(%Decimal{} = number), do: Decimal.to_float(number)
  defp number(number), do: number

  defp at_once(experiment),
    do:
      if(Elsewhere.runs?(experiment), do: Elsewhere.at_once(experiment.machine), else: at_once())

  @doc "How many trials run at once on this machine: the limit of the queue `evals`."
  @spec at_once() :: pos_integer()
  def at_once do
    case Application.get_env(:ontic, Oban, [])[:queues] do
      queues when is_list(queues) -> Keyword.get(queues, :evals, 1)
      _none -> 1
    end
  end

  @doc """
  Runs the first round. Both sides are compared before anything is paid: when more than the
  tested text differs, nothing starts, and neither does a task that needs what trials do not
  have yet.

  While a known case has not come out right on this program and model, the suite's known cases
  run first. The experiment is `:waiting` until then and goes on by itself, or is `:planned`
  again with the reason when one of them came out wrong.

  When the changed text takes a line away (`taken_away/1`), nothing starts without the owner's
  own answer in `:protected?`: whether one of those lines is a rule that is never left out
  (`never_left_out/0`). With true only today's text runs, so the rule is always there. Nobody
  but the owner gives this answer. A caller that acts by itself leaves it out and gets
  `{:asks, lines}`.
  """
  @spec start(Experiment.t(), String.t(), keyword()) ::
          {:ok, Experiment.t()} | {:error, refusal()}
  def start(%Experiment{} = experiment, started_by, opts \\ []) do
    protected? = opts[:protected?]
    changes = %{started_by: started_by, started_at: DateTime.utc_now(), finished_at: nil}

    # The rule is in today's text and gone from the changed one, so only today's runs.
    changes =
      if protected? == true,
        do: Map.merge(changes, %{always_present: true, rule_on: :today}),
        else: changes

    with :ok <- can_run(experiment),
         {:ok, %{status: :waiting} = waiting} <-
           go(experiment.id, [:planned], changes, fn e ->
             with :ok <- alike(e), do: asked(e, protected?)
           end),
         :ok <- start_known(waiting) do
      {:ok, waiting}
    end
  end

  defp asked(_experiment, answer) when is_boolean(answer), do: :ok

  defp asked(experiment, _no_answer) do
    case taken_away(experiment) do
      [] -> :ok
      lines -> {:error, {:asks, lines}}
    end
  end

  @doc """
  Runs the second round, fresh on both sides, and then the safety tasks with the changed text.
  It takes a first round that helps, or one that sees no difference.
  """
  @spec confirm(Experiment.t(), String.t()) :: {:ok, Experiment.t()} | {:error, refusal()}
  def confirm(%Experiment{} = experiment, started_by) do
    with :ok <- can_run(experiment) do
      go(experiment.id, [:done], %{started_by: started_by, finished_at: nil}, fn e ->
        cond do
          Rounds.current(e) != :second or not clear?(e) ->
            {:error, {:needs, ["clear_first_round"]}}

          length(Rounds.safety(e)) < Rounds.safety_tasks() ->
            {:error, {:needs, ["safety_tasks"]}}

          true ->
            alike(e)
        end
      end)
    end
  end

  defp clear?(experiment),
    do:
      match?([%{verdict: v} | _] when v in [:helps, :no_difference_seen], verdicts(experiment.id))

  @doc "Goes on with a paused or stopped experiment. The missing trials run, and none is resumed."
  @spec continue(Experiment.t()) :: {:ok, Experiment.t()} | {:error, refusal()}
  def continue(%Experiment{} = experiment) do
    with {:ok, %{status: :waiting} = waiting} <-
           go(experiment.id, [:paused, :stopped], %{finished_at: nil}, &can_go_on/1),
         :ok <- start_known(waiting) do
      {:ok, waiting}
    end
  end

  # Runs of two versions of a program never count together, so more runs would be paid for nothing.
  defp can_go_on(experiment) do
    if Rounds.mixed?(experiment), do: {:error, {:differs, ["program"]}}, else: alike(experiment)
  end

  defp go(id, from, changes, check) do
    locked(id, fn ->
      experiment = get(id)

      with true <- experiment.status in from || {:error, {:status, experiment.status}},
           :ok <- check.(experiment),
           {:ok, status} <- next_status(experiment) do
        experiment =
          experiment
          |> Ecto.Changeset.change(Map.merge(changes, %{status: status, status_reason: nil}))
          |> Repo.update!()

        if status == :running, do: Rounds.fill(experiment)
        {:ok, experiment}
      end
    end)
    |> tap(fn result ->
      with {:ok, e} <- result do
        tell(id, {:status, e.status})
        # Every run of the round can be over already, and then nothing else would count them.
        if e.status == :running, do: Rounds.settle(id)
      end
    end)
  end

  defp next_status(experiment) do
    case missing_known(experiment) do
      [] ->
        {:ok, :running}

      kinds ->
        there = Enum.map(known_tasks(experiment), & &1.role)
        if kinds -- there == [], do: {:ok, :waiting}, else: {:error, {:needs, ["known_cases"]}}
    end
  end

  ## The known cases

  # They test the runs and not the text, so Ontic's example has them for a suite without its own.
  defp known_tasks(%{task: %{suite_id: id}}) do
    own =
      Repo.all(
        from t in Task, where: t.suite_id == ^id and t.role in [:known_same, :known_planted]
      )

    Enum.uniq_by(own ++ example_known(), & &1.role)
  end

  defp example_known do
    case suite(FolderPath.example()) do
      {:ok, %{tasks: tasks}} -> Enum.filter(tasks, &(&1.role in [:known_same, :known_planted]))
      {:error, _words} -> []
    end
  end

  # Another experiment may run the same case already. Then this one waits for it too.
  defp start_known(experiment) do
    kinds = missing_known(experiment) -- Enum.map(running_known(experiment), & &1.kind)

    tasks =
      experiment |> known_tasks() |> Enum.filter(&(&1.role in kinds))

    setup = Map.take(experiment, [:agent_id, :harness, :profile, :model, :effort, :machine])

    tasks
    |> Enum.reduce_while(:ok, fn task, :ok ->
      with {:ok, known} <- create(Map.put(setup, :task_id, task.id)),
           {:ok, _} <- start(known, experiment.started_by) do
        {:cont, :ok}
      else
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      :ok ->
        :ok

      {:error, reason} ->
        put_back(experiment.id, "A known case could not start.")
        {:error, if(is_tuple(reason), do: reason, else: {:needs, ["known_cases"]})}
    end
  end

  defp running_known(experiment), do: Repo.all(like(experiment, [:running, :paused], true))

  @doc "Goes on with the experiments that waited for the known case `id`, once it is over."
  @spec known_over(Ecto.UUID.t()) :: :ok
  def known_over(id) do
    known = get(id)

    if known.kind != :change and known.status in [:done, :stopped] do
      for waiting <- Repo.all(like(known, [:waiting], false)), do: after_known(waiting)
    end

    :ok
  end

  defp after_known(waiting) do
    cond do
      running_known(waiting) != [] -> :ok
      known_right?(waiting) -> go(waiting.id, [:waiting], %{}, &alike/1)
      true -> put_back(waiting.id, "A known case did not come out right, so nothing was started.")
    end
  end

  defp put_back(id, reason) do
    from(e in Experiment, where: e.id == ^id and e.status == :waiting)
    |> Repo.update_all(set: [status: :planned, status_reason: reason])

    tell(id, {:status, :planned})
    Ontic.Evals.Sweeps.settle(id)
  end

  # The experiments, known cases or not, that run where this one does.
  defp like(experiment, statuses, known?) do
    from e in Experiment,
      where: e.harness == ^experiment.harness and e.model == ^(experiment.model || ""),
      where: e.machine == ^experiment.machine and e.status in ^statuses,
      where: e.kind != :change == ^known?
  end

  @doc "Moves a planned experiment to `machine`. All its runs go there, the known cases too."
  @spec place(Experiment.t(), String.t()) :: :ok | {:error, refusal()}
  def place(%Experiment{id: id}, machine) do
    locked(id, fn ->
      case get(id) do
        %{status: :planned} = experiment ->
          experiment
          |> Ecto.Changeset.change(machine: machine, status_reason: nil)
          |> Repo.update!()

          :ok

        %{status: status} ->
          {:error, {:status, status}}
      end
    end)
  end

  @doc "Ends the running trials and keeps the finished ones."
  @spec stop(Experiment.t()) :: {:ok, Experiment.t()} | {:error, refusal()}
  def stop(%Experiment{id: id}) do
    waited? = get(id).status == :waiting

    case halt(id, "Stopped by hand.") do
      :stopped ->
        experiment = get(id)
        if waited?, do: stop_known(experiment)
        {:ok, experiment}

      other ->
        {:error, {:status, other}}
    end
  end

  # The known cases that ran for this one alone.
  defp stop_known(experiment) do
    if Repo.all(like(experiment, [:waiting], false)) == [],
      do: for(known <- running_known(experiment), do: halt(known.id, "Stopped by hand."))
  end

  @doc "Stops a running experiment with a reason, or pauses it. Answers the status it has then."
  @spec halt(Ecto.UUID.t(), String.t(), :stopped | :paused) :: atom()
  def halt(id, reason, status \\ :stopped) do
    locked(id, fn ->
      case get(id) do
        %{status: now} = e when now in [:running, :paused, :waiting] ->
          Rounds.halt!(e, status, reason)

        over ->
          over.status
      end
    end)
    |> tap(fn status ->
      Rounds.end_running(id)
      tell(id, {:status, status})
      known_over(id)
      Ontic.Evals.Sweeps.settle(id)
    end)
  end

  # Both sides again as they would be sent now, so a change since the plan shows too.
  defp alike(experiment) do
    dir = Room.experiment_dir(experiment.id)
    context = File.read!(Path.join(dir, "context.md"))

    [today, changed] =
      for name <- ["today.md", "changed.md"],
          do: Sides.layers(experiment, File.read!(Path.join(dir, name)), context)

    sent = Map.new(experiment.sides, &{&1.name, &1.launch_digest})

    cond do
      (names = Sides.differs(today, changed, experiment.layer)) != [] ->
        {:error, {:differs, names}}

      sent != %{today: Sides.digest(today), changed: Sides.digest(changed)} ->
        {:error, {:differs, ["agent"]}}

      true ->
        :ok
    end
  end

  # The wall is tried for real, which takes a moment, so nothing may wait for it in a transaction.
  defp can_run(%{id: id}) do
    experiment = get(id)

    cond do
      Elsewhere.runs?(experiment) ->
        with "" <> _ = why <- Elsewhere.refusal(experiment),
             do: {:error, {:off, why}},
             else: (nil -> :ok)

      off = Instances.Harnesses.refusal(experiment.harness) ->
        {:error, {:off, off}}

      Sides.walled?(experiment) and Fence.find(experiment.harness) == :none ->
        {:error, {:needs, ["fence"]}}

      true ->
        :ok
    end
  end

  @doc """
  Whether the last run of both known cases came out right on this experiment's program, model,
  machine and version. Before its first run the version is the one that the newest session of
  the program had here, so an update brings the known cases back. The planted rule must help. The same text on both
  sides is right unless it says helps or hurts: a good model passes every run of an easy task,
  which reads as not tested.
  """
  @spec known_right?(Experiment.t()) :: boolean()
  def known_right?(%Experiment{} = experiment), do: missing_known(experiment) == []

  @doc "Whether the known cases have to run first, and there are some to run."
  @spec known_due?(Experiment.t()) :: boolean()
  def known_due?(%Experiment{} = experiment) do
    missing = missing_known(experiment)
    missing != [] and missing -- Enum.map(known_tasks(experiment), & &1.role) == []
  end

  defp missing_known(%{kind: :change} = experiment) do
    planted = if came_out(experiment, :known_planted) != :helps, do: [:known_planted], else: []

    same =
      if came_out(experiment, :known_same) in [nil, :helps, :hurts], do: [:known_same], else: []

    planted ++ same
  end

  defp missing_known(_known_case), do: []

  defp came_out(experiment, kind) do
    from(v in Verdict,
      join: e in Experiment,
      on: e.id == v.experiment_id,
      where: e.kind == ^kind and e.harness == ^experiment.harness,
      where: e.model == ^(experiment.model || "") and e.machine == ^experiment.machine,
      order_by: [desc: v.inserted_at],
      limit: 1,
      select: v.verdict
    )
    |> of_version(experiment.program_version || seen_version(experiment))
    |> Repo.one()
  end

  defp seen_version(%{harness: harness, machine: machine} = experiment) do
    if Elsewhere.runs?(experiment), do: ran_version(harness, machine), else: seen_version(harness)
  end

  defp seen_version(harness) do
    Repo.one(
      from s in Session,
        where: s.harness == ^harness and s.source == "ontic" and not is_nil(s.binary_version),
        order_by: [desc_nulls_last: s.started_at],
        limit: 1,
        select: s.binary_version
    )
  end

  # Its sessions are over there, so only its runs tell.
  defp ran_version(harness, machine) do
    Repo.one(
      from t in Trial,
        join: e in Experiment,
        on: e.id == t.experiment_id,
        where: e.harness == ^harness and t.machine == ^machine and not is_nil(t.program_version),
        order_by: [desc: t.finished_at],
        limit: 1,
        select: t.program_version
    )
  end

  defp of_version(query, nil), do: query

  defp of_version(query, version),
    do: from([_v, e] in query, where: e.program_version == ^version)

  @doc "At boot: gives the trials that the last stop cut off back to their jobs at once."
  @spec boot() :: :ok
  def boot do
    name = Instances.name()

    here =
      from t in Trial,
        where: t.status == :running and (is_nil(t.machine) or t.machine == ^name),
        select: t.id

    for id <- Repo.all(here), do: Ontic.Evals.TrialRunner.perform(id)
    for id <- Ontic.Evals.Guests.running(), do: Ontic.Evals.Guests.perform(id)

    :ok
  end

  @doc "Runs `fun` in a transaction, one at a time for each experiment."
  @spec locked(Ecto.UUID.t(), (-> result)) :: result when result: var
  def locked(id, fun) do
    :global.trans({{__MODULE__, id}, self()}, fn ->
      {:ok, result} = Repo.transaction(fun)
      result
    end)
  end

  @doc "Tells everyone who subscribed to an experiment, or to all of them."
  @spec tell(Ecto.UUID.t(), {:trial, Ecto.UUID.t()} | {:status, atom()}) :: :ok
  def tell(id, what) do
    for to <- [id, :all],
        do: Phoenix.PubSub.broadcast(Ontic.PubSub, topic(to), {:experiment, id, what})

    :ok
  end

  @doc "The experiments, newest first, with their task and sides. Options: `:question` and `:limit` (default 50)."
  @spec list(keyword()) :: [Experiment.t()]
  def list(opts \\ []) do
    query =
      from e in Experiment,
        order_by: [desc: e.inserted_at],
        limit: ^Keyword.get(opts, :limit, 50),
        preload: [:task, :sides]

    case opts[:question] do
      nil -> Repo.all(query)
      question -> Repo.all(from e in query, where: e.question == ^question)
    end
  end

  @doc "One experiment with its task and sides, or nil."
  @spec get(Ecto.UUID.t()) :: Experiment.t() | nil
  def get(id), do: Experiment |> Repo.get(id) |> Repo.preload([:task, :sides])

  @doc "Every trial of an experiment with its side and checks, by round, pair and attempt."
  @spec trials(Ecto.UUID.t()) :: [Trial.t()]
  def trials(experiment_id) do
    Repo.all(
      from t in Trial,
        where: t.experiment_id == ^experiment_id,
        order_by: [asc: t.round, asc: t.pair, asc: t.attempt, asc: t.inserted_at],
        preload: [:side, :checks]
    )
  end

  @doc "The verdicts of an experiment, newest first, each with the counts it was made from."
  @spec verdicts(Ecto.UUID.t()) :: [Verdict.t()]
  def verdicts(experiment_id) do
    Repo.all(
      from v in Verdict,
        where: v.experiment_id == ^experiment_id,
        order_by: [desc: v.inserted_at]
    )
  end

  @doc """
  Subscribes the caller to an experiment. It hears `{:experiment, id, {:trial, trial_id}}` when a
  trial changed and `{:experiment, id, {:status, status}}` when the experiment did. The status
  `:done` comes after its last verdict is written.
  """
  @spec subscribe(Ecto.UUID.t() | :all) :: :ok | {:error, term()}
  def subscribe(id), do: Phoenix.PubSub.subscribe(Ontic.PubSub, topic(id))

  @doc "The topic of an experiment, or of all of them."
  @spec topic(Ecto.UUID.t() | :all) :: String.t()
  def topic(id), do: "eval_experiment:#{id}"
end
