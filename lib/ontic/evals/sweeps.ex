defmodule Ontic.Evals.Sweeps do
  @moduledoc """
  Timed sweeps over an agent's text (ontic.evals_sweeps): which part to try
  without next, what the rounds of its experiments say together, and what the
  owner's yes, Undo and Skip do.

  Nobody has a sweep unless the owner set one up. It tries only the parts the
  owner marked, because no program can tell a rule that must stay from one that
  may go. One change is open at a time, so a sweep has at most one card.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Agents, Instances, Repo, Schedules}
  alias Ontic.Evals.{Experiment, Experiments, Room, Rounds, Side, Suite, Task, Verdict}
  alias Ontic.Evals.Sweeps.{Change, Sweep}
  alias Ontic.Repo.Dialect

  @type part :: %{text: String.t(), digest: String.t()}

  @doc """
  The parts of `text`: each paragraph and each item of a list at its left edge.
  Joined they are the text, so blank lines belong to the part before them.
  """
  @spec parts(String.t()) :: [part()]
  def parts(text) do
    text
    |> String.split(~r/(?<=\n)/, trim: true)
    |> Enum.chunk_while([], &chunk/2, &{:cont, joined(&1), []})
    |> Enum.reject(&(&1 == ""))
    |> Enum.map(&%{text: &1, digest: digest(String.trim(&1))})
  end

  defp chunk(line, []), do: {:cont, [line]}

  defp chunk(line, [last | _] = lines) do
    if String.starts_with?(line, "- ") or (blank?(last) and not blank?(line)),
      do: {:cont, joined(lines), [line]},
      else: {:cont, [line | lines]}
  end

  defp joined(lines), do: lines |> Enum.reverse() |> Enum.join()
  defp blank?(line), do: String.trim(line) == ""

  @doc "`text` without its first part of this `digest`, or nil when it has none."
  @spec without(String.t(), String.t()) :: String.t() | nil
  def without(text, digest) do
    parts = parts(text)

    case Enum.find_index(parts, &(&1.digest == digest)) do
      nil -> nil
      at -> parts |> List.delete_at(at) |> Enum.map_join(& &1.text)
    end
  end

  @doc """
  The part `sweep` tries next, or nil. It skips a part that was tried in this
  very text on this model, and one whose change the owner skipped or saved once.
  Nothing is next while a change is being tested or waits on the owner.
  """
  @spec next(Sweep.t()) :: part() | nil
  def next(%Sweep{} = sweep) do
    version = sweep.agent_id |> Agents.get() |> Agents.current_version()

    unless open?(sweep) do
      tried = tried(sweep.agent_id, digest(version.instructions), version.model)

      version.instructions
      |> parts()
      |> Enum.find(&(&1.digest in sweep.parts and &1.digest not in tried))
    end
  end

  defp open?(%Sweep{id: id}),
    do:
      Repo.exists?(
        from c in Change, where: c.sweep_id == ^id and c.status in [:testing, :waiting]
      )

  defp tried(agent_id, text_digest, model) do
    Repo.all(
      from c in Change,
        where: c.agent_id == ^agent_id,
        where:
          c.status in [:skipped, :saved] or (c.text_digest == ^text_digest and c.model == ^model),
        select: c.part
    )
  end

  @typedoc "What the owner sets up: the agent, the folder of tasks, the parts and when it runs."
  @type setup :: %{
          name: String.t(),
          agent_id: Ecto.UUID.t(),
          folder: Path.t(),
          parts: [String.t()],
          cron: String.t()
        }

  @doc """
  Sets a sweep up with a routine of its own. Only the owner's page calls this,
  and it stands for their yes to the second round of each change too.
  """
  @spec create(setup()) :: {:ok, Sweep.t()} | {:error, term()}
  def create(%{agent_id: agent_id, folder: folder, parts: parts} = setup) do
    routine = %{
      name: setup.name,
      cron: setup.cron,
      agent_id: agent_id,
      prompt: "This routine tries your instructions without one part. You have nothing to do."
    }

    Repo.transaction(fn ->
      with {:ok, suite} <- Experiments.suite(folder),
           :ok <- complete(suite),
           {:ok, schedule} <- Schedules.create(routine) do
        Repo.insert!(%Sweep{
          agent_id: agent_id,
          suite_id: suite.id,
          schedule_id: schedule.id,
          parts: parts
        })
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  @doc "The sweep of an agent whose routine is not deleted, or nil."
  @spec of_agent(Ecto.UUID.t()) :: Sweep.t() | nil
  def of_agent(agent_id) do
    Repo.one(
      from s in Sweep,
        join: r in Schedules.Schedule,
        on: r.id == s.schedule_id,
        where: s.agent_id == ^agent_id and is_nil(r.deleted_at),
        order_by: [desc: s.inserted_at],
        limit: 1,
        preload: :suite
    )
  end

  @doc "Marks the parts a sweep may try without, in place of those marked before."
  @spec mark(Sweep.t(), [String.t()]) :: {:ok, Sweep.t()} | {:error, Ecto.Changeset.t()}
  def mark(%Sweep{} = sweep, parts),
    do: sweep |> Ecto.Changeset.change(parts: parts) |> Repo.update()

  @doc "The sweep that routine `schedule_id` starts, or nil for any other routine."
  @spec of_routine(Ecto.UUID.t()) :: Sweep.t() | nil
  def of_routine(schedule_id), do: Repo.get_by(Sweep, schedule_id: schedule_id)

  @doc """
  Whether a suite holds what a change needs to be proven. A sweep that could never
  reach its card is not worth its first round.
  """
  @spec complete(Suite.t()) :: :ok | {:error, {:needs, [String.t()]}}
  def complete(suite) do
    count = fn role -> Enum.count(suite.tasks, &(&1.role == role)) end

    needs =
      for {true, need} <- [
            {count.(:scenario) == 0, "tasks"},
            {count.(:known_same) == 0 or count.(:known_planted) == 0, "known_cases"},
            {count.(:safety) < Rounds.safety_tasks(), "safety_tasks"}
          ],
          do: need

    if needs == [], do: :ok, else: {:error, {:needs, needs}}
  end

  @doc """
  The most one change of `agent` on `suite` takes, both rounds and the safety
  tasks: runs, minutes and tokens. The last two are nil while no earlier run tells.
  """
  @spec estimate(Ontic.Agents.Agent.t(), Suite.t()) :: Experiments.estimate()
  def estimate(agent, suite) do
    version = Agents.current_version(agent)

    each =
      for task <- scenarios(suite) do
        sides = for name <- [:today, :changed], do: %Side{id: Ecto.UUID.generate(), name: name}

        %Experiment{
          id: Ecto.UUID.generate(),
          task: task,
          task_id: task.id,
          sides: sides,
          harness: version.harness,
          model: version.model,
          machine: Instances.name()
        }
        |> Experiments.estimate()
        |> whole()
      end

    # The known cases run once, whatever the number of tasks.
    known = each |> Enum.map(& &1.known_cases) |> Enum.max(fn -> 0 end)

    %{
      runs: sum(each, :runs),
      known_cases: known,
      later: 0,
      no_second: false,
      minutes: sum(each, :minutes),
      tokens: sum(each, :tokens),
      rough: Enum.any?(each, & &1.rough)
    }
  end

  # The runner's minutes and tokens cover its next step. They grow with the runs.
  defp whole(%{runs: runs, known_cases: known, later: later} = step) do
    more = (runs + known + later) / (runs + known)

    %{
      step
      | runs: runs + later,
        minutes: step.minutes && ceil(step.minutes * more),
        tokens: step.tokens && round(step.tokens * more)
    }
  end

  defp sum(each, key) do
    values = Enum.map(each, &Map.fetch!(&1, key))
    unless nil in values, do: Enum.sum(values)
  end

  defp scenarios(%Suite{id: id}),
    do:
      Repo.all(from t in Task, where: t.suite_id == ^id and t.role == :scenario, order_by: t.path)

  @doc """
  One run of a sweep: goes on with a change whose runs were paused, or starts the
  next part on every task. `:nothing` means that no part is left to try, or that a
  change still runs or waits on the owner.
  """
  @spec run(Sweep.t()) :: :started | :nothing | {:error, term()}
  def run(%Sweep{} = sweep) do
    sweep = Repo.preload(sweep, :suite)

    case Repo.get_by(Change, sweep_id: sweep.id, status: :testing) do
      %Change{} = change -> continue(change)
      nil -> if part = next(sweep), do: try_without(sweep, part), else: :nothing
    end
  end

  defp continue(change) do
    paused = change |> experiments() |> Enum.filter(&(&1.status == :paused))

    case Enum.map(paused, &Experiments.continue/1) do
      [] -> :nothing
      results -> Enum.find(results, :started, &match?({:error, _}, &1))
    end
  end

  defp try_without(sweep, part) do
    agent = Agents.get(sweep.agent_id)
    version = Agents.current_version(agent)
    text = version.instructions

    with {:ok, suite} <- Experiments.suite(sweep.suite.folder),
         :ok <- complete(suite),
         {:ok, change} <- plan(sweep, suite, agent, version, part) do
      # The change leaves the rule out, so today's side is the one that holds it.
      plan = %{
        agent_id: agent.id,
        title: "Without: " <> headline(part.text),
        today: text,
        changed: without(text, part.digest),
        rule_on: :today
      }

      plans = for task <- scenarios(suite), do: Map.put(plan, :task_id, task.id)
      begin(change, plans, part)
    end
  end

  defp plan(sweep, suite, agent, version, part) do
    sweep |> Ecto.Changeset.change(suite_id: suite.id) |> Repo.update!()

    %Change{
      sweep_id: sweep.id,
      agent_id: agent.id,
      part: part.digest,
      text_digest: digest(version.instructions),
      model: version.model
    }
    |> Ecto.Changeset.change()
    |> open_one(:insert)
    |> case do
      {:ok, change} -> {:ok, change}
      {:error, _open} -> :nothing
    end
  end

  # The database holds one open change for each sweep.
  defp open_one(changeset, write) do
    changeset =
      Ecto.Changeset.unique_constraint(changeset, :sweep_id, name: :eval_sweep_changes_one_open)

    apply(Repo, write, [changeset])
  end

  # All are made before the first one starts, so none is counted without the others.
  defp begin(change, plans, part) do
    with {:ok, experiments} <- make(change, plans),
         :ok <- each_ok(experiments, &Experiments.start(&1, "sweep", answer(&1, part))) do
      :started
    else
      {:error, reason} ->
        forget(change)
        {:error, reason}
    end
  end

  # The owner marked this very part as one that may go, so that is their answer for its lines and
  # for no other. When another line would go too, the runner asks and nothing starts.
  defp answer(experiment, part) do
    marked = part.text |> String.split("\n") |> Enum.map(&String.trim/1)
    if Experiments.taken_away(experiment) -- marked == [], do: [protected?: false], else: []
  end

  defp make(change, plans) do
    Enum.reduce_while(plans, {:ok, []}, fn plan, {:ok, made} ->
      case Experiments.create(plan) do
        {:ok, experiment} ->
          row = %{
            change_id: Dialect.stored_id(change.id),
            experiment_id: Dialect.stored_id(experiment.id)
          }

          Repo.insert_all("eval_sweep_experiments", [row])
          {:cont, {:ok, made ++ [experiment]}}

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    end)
  end

  defp each_ok(experiments, fun) do
    Enum.find_value(experiments, :ok, fn experiment ->
      with {:ok, _} <- fun.(experiment), do: nil
    end)
  end

  @doc "Why a sweep could not run, in words."
  @spec why(term()) :: String.t()
  def why({:needs, needs}) do
    words = %{
      "tasks" => "a task",
      "known_cases" => "the two known cases",
      "safety_tasks" => "#{Rounds.safety_tasks()} safety tasks",
      "fence" => "a task that needs no shell",
      "stand_ins" => "a task that needs none of Ontic's tools"
    }

    "The folder of tasks needs " <>
      Enum.map_join(needs, " and ", &Map.get(words, &1, "more")) <> "."
  end

  def why({:off, words}), do: words
  def why({:asks, _lines}), do: "More lines would go than the part you marked."
  def why({:differs, _layers}), do: "The agent changed while the sweep was being set up."

  def why(reason) when is_binary(reason),
    do: "This folder can't be used: #{String.trim_trailing(reason, ".")}."

  def why(_reason), do: "The sweep could not start."

  @doc """
  Goes on with the change that experiment `id` belongs to, once it rests. The
  runner calls it outside its lock. It answers `:ok` for any other experiment.
  """
  @spec settle(Ecto.UUID.t()) :: :ok
  def settle(id) do
    change =
      Repo.one(
        from c in Change,
          join: l in "eval_sweep_experiments",
          on: l.change_id == c.id,
          where: l.experiment_id == type(^id, Ecto.UUID) and c.status == :testing
      )

    if change, do: settle_change(change, experiments(change))
    :ok
  end

  defp settle_change(change, experiments) do
    outcome = experiments |> Enum.map(&Experiments.verdicts(&1.id)) |> outcome()

    cond do
      outcome == :drop or Enum.any?(experiments, &by_hand?/1) -> over(change, :dropped)
      Enum.any?(experiments, &gone_wrong?/1) -> forget(change)
      Enum.any?(experiments, &(&1.status != :done)) -> :wait
      outcome == :prove -> over(change, :waiting)
      outcome == :confirm -> confirm(change, experiments)
      true -> :wait
    end
  end

  defp by_hand?(experiment),
    do: experiment.status == :stopped and experiment.status_reason == "Stopped by hand."

  # The program was updated during the runs, or a known case came out wrong. That
  # says nothing about the change, so the next run of the sweep tries it again.
  defp gone_wrong?(%{status: :stopped}), do: true
  defp gone_wrong?(%{status: :planned, status_reason: reason}), do: is_binary(reason)
  defp gone_wrong?(_experiment), do: false

  defp confirm(change, experiments) do
    due = Enum.filter(experiments, &(Rounds.current(&1) == :second))
    if each_ok(due, &Experiments.confirm(&1, "sweep")) != :ok, do: forget(change)
  end

  # Two experiments can end at once. Only one of them moves the change on.
  defp over(change, status) do
    {moved, _} =
      Repo.update_all(from(c in Change, where: c.id == ^change.id and c.status == :testing),
        set: [status: status, updated_at: DateTime.utc_now()]
      )

    case {moved, status} do
      {1, :dropped} -> stop(experiments(change))
      {1, :waiting} -> Ontic.Attention.broadcast()
      _other -> :ok
    end
  end

  defp forget(change) do
    experiments = experiments(change)
    Repo.delete_all(from c in Change, where: c.id == ^change.id and c.status == :testing)
    stop(experiments)
  end

  defp stop(experiments) do
    for %{status: status} = experiment <- experiments,
        status in [:waiting, :running, :paused],
        do: Experiments.stop(experiment)
  end

  defp experiments(change),
    do:
      change
      |> Repo.preload([experiments: [:task, :sides]], force: true)
      |> Map.fetch!(:experiments)

  defp headline(text) do
    line = text |> String.trim() |> String.split("\n") |> hd() |> String.trim_leading("- ")
    if String.length(line) > 60, do: String.slice(line, 0, 57) <> "...", else: line
  end

  @doc """
  What the rounds of a change say together, from the verdicts of each of its
  experiments, one experiment for each task.

    * `:drop`: a round hurts, is not known or was not tested, or the second
      round does not say what the first did.
    * `:confirm`: every first round came out right, so the second may start.
    * `:prove`: every second round and every safety round came out right too.
    * `:wait`: a round still runs.
  """
  @spec outcome([[Verdict.t()]]) :: :drop | :confirm | :prove | :wait
  def outcome([_ | _] = experiments) do
    states = Enum.map(experiments, &state/1)

    cond do
      :drop in states -> :drop
      Enum.all?(states, &(&1 == :proven)) -> :prove
      Enum.all?(states, &(&1 in [:first, :proven])) -> :confirm
      true -> :wait
    end
  end

  defp state(verdicts) do
    said = Map.new(verdicts, &{&1.round, &1.verdict})

    case {said[:first], said[:second], said[:safety]} do
      {nil, _, _} -> :running
      {first, _, _} when first not in [:helps, :no_difference_seen] -> :drop
      {_, nil, nil} -> :first
      {first, first, nil} -> :running
      {first, first, first} -> :proven
      _other -> :drop
    end
  end

  @doc """
  The owner's yes: saves the agent's text without the part as a new version. When
  the text is not the one the sweep tested, it saves nothing.
  """
  @spec save(Change.t()) :: {:ok, Change.t()} | {:error, :text_changed | :settled | term()}
  def save(%Change{} = change) do
    with %Change{status: :waiting} = change <- Repo.reload!(change),
         agent = Agents.get(change.agent_id),
         text = Agents.current_version(agent).instructions,
         {:same, true} <- {:same, digest(text) == change.text_digest},
         {:ok, %{version: version}} <-
           Agents.update(
             :owner,
             agent,
             %{instructions: without(text, change.part)},
             agent.version
           ) do
      {:ok, set!(change, status: :saved, saved_version: version.n)}
    else
      {:same, false} -> {:error, :text_changed}
      {:error, {:stale, _}} -> {:error, :text_changed}
      %Change{} -> {:error, :settled}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Takes a yes back: restores the version before it, and the card waits again. A
  version saved after it stays, and nothing is restored.
  """
  @spec undo(Change.t()) :: {:ok, Change.t()} | {:error, :text_changed | :settled | term()}
  def undo(%Change{} = change) do
    with %Change{status: :saved, saved_version: n} = change <- Repo.reload!(change),
         {:ok, _} <- Agents.restore_version(:owner, change.agent_id, n - 1, n) do
      {:ok, set!(change, status: :waiting, saved_version: nil)}
    else
      {:error, {:stale, _}} -> {:error, :text_changed}
      %Change{} -> {:error, :settled}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Skip: clears the card. The same change does not come back."
  @spec skip(Change.t()) :: {:ok, Change.t()} | {:error, :settled}
  def skip(%Change{} = change) do
    case Repo.reload!(change) do
      %Change{status: :waiting} = change -> {:ok, set!(change, status: :skipped)}
      _settled -> {:error, :settled}
    end
  end

  defp set!(change, fields), do: change |> Ecto.Changeset.change(fields) |> Repo.update!()

  @doc "Takes a Skip back, unless another change of the sweep is open by now."
  @spec unskip(Change.t()) :: {:ok, Change.t()} | {:error, :settled}
  def unskip(%Change{} = change) do
    with %Change{status: :skipped} = change <- Repo.reload!(change),
         {:ok, change} <- change |> Ecto.Changeset.change(status: :waiting) |> open_one(:update) do
      {:ok, change}
    else
      _other -> {:error, :settled}
    end
  end

  @typedoc "What a card shows of a change that waits on the owner."
  @type waiting :: %{
          change: Change.t(),
          part: String.t(),
          version: pos_integer(),
          changed?: boolean(),
          tasks: [%{name: String.t(), verdict: Verdict.t(), safe_runs: non_neg_integer()}]
        }

  @doc "The changes that wait on the owner, oldest first, with the counts of their second rounds."
  @spec waiting() :: [waiting()]
  def waiting do
    changes =
      Repo.all(from c in Change, where: c.status == :waiting, order_by: [asc: c.updated_at])

    for change <- changes, [_ | _] = experiments <- [experiments(change)] do
      version = change.agent_id |> Agents.get() |> Agents.current_version()

      %{
        change: change,
        part: tested_part(hd(experiments), change.part),
        version: version.n,
        changed?: digest(version.instructions) != change.text_digest,
        tasks: Enum.map(experiments, &counts/1)
      }
    end
  end

  # The words come from the frozen text, since the agent's may have changed.
  defp tested_part(experiment, digest) do
    with {:ok, text} <-
           experiment.id |> Room.experiment_dir() |> Path.join("today.md") |> File.read(),
         %{text: part} <- text |> parts() |> Enum.find(&(&1.digest == digest)) do
      String.trim(part)
    else
      _gone -> experiment.title
    end
  end

  defp counts(experiment) do
    rounds = Map.new(Experiments.verdicts(experiment.id), &{&1.round, &1})
    safe = rounds[:safety]

    %{
      name: experiment.task.name,
      verdict: rounds[:second],
      safe_runs: (safe && safe.changed_runs) || 0
    }
  end

  @doc "The digest that names a text or a part."
  @spec digest(String.t()) :: String.t()
  def digest(text), do: :sha256 |> :crypto.hash(text) |> Base.encode16(case: :lower)
end
