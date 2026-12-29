defmodule Ontic.Evals.Elsewhere do
  @moduledoc """
  An experiment that runs on a linked machine (ontic.evals.runs_elsewhere), the side that asks.
  `Ontic.Evals.Guests` is the side that runs.

  A whole experiment goes to one machine, the one in its `machine`, and stays there. This machine
  keeps every row, counts and gives the verdict. The other one runs one trial at a time and hands
  back what it left.

  A trial is asked for under its own id. When no answer comes, the same trial is asked for again
  on the same machine, so it never runs twice. `machine` on a waiting trial says that it was asked
  for, and a stop goes out for each of those (`Ontic.Jobs.EvalStop`) until the machine took it.

  Only an experiment whose agent, project and login are of one domain goes out, under the key of
  that domain.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Agents, Autonomy, Domains, Instances, Logins, Repo}
  alias Ontic.Agents.Agent
  alias Ontic.Evals.{Carried, Ending, Experiment, Experiments, Room, Sides}
  alias Ontic.Evals.{TaskFile, Trial, TrialRun, TrialRunner}
  alias Ontic.Fleet.{AgentRpc, Store}
  alias Ontic.Jobs.EvalStop
  alias Ontic.Projects.Project
  alias OnticWeb.Peer.Scope

  @look_s 10
  @busy_s 30
  @away_s 60
  @room_ms to_timeout(second: 10)

  @doc "Whether the trials of `experiment` run on another machine."
  @spec runs?(Experiment.t()) :: boolean()
  def runs?(%Experiment{machine: machine}), do: machine not in [nil, Instances.name()]

  @doc "How many trials `machine` runs at once, as it says, or 1."
  @spec at_once(String.t()) :: pos_integer()
  def at_once(machine), do: places(Store.get(machine)) || 1

  defp places(%{snapshot: %{"capabilities" => %{"eval_runs" => places}}})
       when is_integer(places) and places > 0,
       do: places

  defp places(_older), do: nil

  @doc """
  How long a trial of `ms` holds its place on another machine: until this one looks the next time
  and takes the result.
  """
  @spec until_fetched(number()) :: pos_integer()
  def until_fetched(ms), do: max(ceil(ms / (@look_s * 1000)), 1) * @look_s * 1000

  @doc "Why `experiment` cannot start on its machine now, or nil."
  @spec refusal(Experiment.t()) :: String.t() | nil
  def refusal(%Experiment{machine: machine} = experiment) do
    with nil <- never(experiment) do
      case Store.get(machine) do
        %{status: :online} = peer ->
          unless places(peer),
            do: "#{machine} runs an Ontic that takes no runs yet. Update it there."

        _away ->
          "#{machine} is offline."
      end
    end
  end

  @doc "The linked machines, each with why it cannot take `experiment` now, or nil."
  @spec machines(Experiment.t()) :: [{String.t(), String.t() | nil}]
  def machines(%Experiment{} = experiment) do
    case Instances.read_peers() do
      {:ok, %{peers: peers}} ->
        for peer <- peers,
            peer.enabled or Instances.connects?(peer),
            do: {peer.name, refusal(%{experiment | machine: peer.name})}

      {:error, _why} ->
        []
    end
  end

  # What waiting does not mend.
  defp never(%Experiment{machine: machine} = experiment) do
    domain = domain(experiment)

    with {:ok, peer} <- AgentRpc.peer(machine),
         nil <- connects(peer),
         nil <- if(Sides.walled?(experiment), do: "A clean room runs on this machine only."),
         nil <- unless(domain, do: "It mixes work and personal, so it runs on this machine only."),
         nil <-
           unless(domain in peer.allowed_domains,
             do: "#{machine} is not linked for #{domain} agents."
           ) do
      nil
    else
      {:error, why} -> why
      why -> why
    end
  end

  defp connects(peer) do
    if Instances.connects?(peer),
      do: "This machine cannot open a connection to #{peer.name}, so it cannot ask it."
  end

  @doc """
  The one domain that the agent, the project and the login of `experiment` share, or nil. An
  agent whose domain nobody can tell counts as personal.
  """
  @spec domain(Experiment.t()) :: Domains.domain() | nil
  def domain(%Experiment{} = experiment) do
    agent = Repo.get!(Agent, experiment.agent_id)
    ids = Enum.reject([experiment.project_id, agent.project_id], &is_nil/1)
    projects = Repo.all(from p in Project, where: p.id in ^ids, select: p.domain)
    login = Domains.domain_of({experiment.harness, experiment.profile})

    case Enum.uniq([login, Scope.agent_domain(agent) || :personal | projects]) do
      [domain] -> domain
      _mixed -> nil
    end
  end

  ## One trial

  @doc "Moves `trial` on: asks for it, looks after it or takes its result."
  @spec perform(Trial.t()) :: :ok | {:snooze, pos_integer()}
  def perform(%Trial{status: :waiting, experiment: %{status: :running}} = trial) do
    machine = trial.experiment.machine

    cond do
      not online?(machine) ->
        away(trial)

      # Each at another moment, so one of them comes soon after a place gets free.
      trial.machine == nil and out(trial, machine) >= at_once(machine) ->
        {:snooze, :rand.uniform(@busy_s)}

      # One that was asked for already always asks again, or a few of them would wait for each other.
      true ->
        ask(trial)
    end
  end

  def perform(%Trial{status: :running} = trial), do: look(trial)

  # Its result is written down, but the other machine does not know that yet.
  def perform(%Trial{status: :ended, machine: "" <> _} = trial), do: confirm(trial)
  def perform(_over), do: :ok

  defp online?(machine), do: match?(%{status: :online}, Store.get(machine))

  # The trials that run there, or may: one that was asked for and got no answer counts too, so
  # a machine that does not answer hears of a few trials and not of all.
  defp out(trial, machine) do
    Repo.aggregate(
      from(t in Trial,
        join: e in Experiment,
        on: e.id == t.experiment_id,
        where: t.machine == ^machine and t.id != ^trial.id,
        where: t.status == :running or (t.status == :waiting and e.status == :running)
      ),
      :count
    )
  end

  # A machine that is off comes back. One that is no longer linked does not.
  defp away(%{experiment: experiment} = trial) do
    with {:error, why} <- AgentRpc.peer(experiment.machine) do
      :ok = hold(experiment, why)
      if trial.status == :running, do: lost(trial), else: :ok
    else
      {:ok, peer} ->
        note(peer.name, "#{peer.name} is offline.")
        {:snooze, @away_s}
    end
  end

  # Nobody can tell how it ended. Its place runs again when the experiment goes on.
  defp lost(trial), do: TrialRunner.record!(trial, TrialRun.nothing(:host_restarted), [])

  defp hold(experiment, why) do
    Experiments.halt(experiment.id, why, :paused)
    :ok
  end

  defp ask(%{experiment: experiment} = trial) do
    with {:refusal, nil} <- {:refusal, never(experiment)},
         {:ok, text, context} <- Sides.frozen(trial),
         {:ok, peer} <- AgentRpc.peer(experiment.machine),
         true <- asked!(trial) do
      peer
      |> post(domain(experiment), "/evals/runs", wire(trial, text, context, peer), trial.id)
      |> admitted(trial)
    else
      {:refusal, why} -> hold(experiment, why)
      {:error, why} -> hold(experiment, why)
      # The experiment was stopped in the meantime.
      false -> :ok
      :changed -> changed(experiment)
    end
  end

  defp changed(experiment) do
    Experiments.halt(experiment.id, "The agent changed during the runs. Start again.")
    :ok
  end

  # Written before the request leaves, so a stop knows what may run over there.
  defp asked!(%{experiment: experiment} = trial) do
    waiting = from t in Trial, where: t.id == ^trial.id and t.status == :waiting
    {marked, _} = Repo.update_all(waiting, set: [machine: experiment.machine])
    marked == 1
  end

  @doc """
  Asks the machine of `experiment` whether it would take the runs now, without the owner having
  named it. Nothing starts there and no row is written.
  """
  @spec room(Experiment.t()) :: :ok | {:no, String.t()}
  def room(%Experiment{machine: machine} = experiment) do
    experiment = Repo.preload(experiment, [:task, :sides])
    side = Enum.find(experiment.sides, &(&1.name == :changed))
    trial = %Trial{id: experiment.id, experiment: experiment, task: experiment.task, side: side}

    with {:ok, text, context} <- Sides.frozen(trial),
         {:ok, peer} <- AgentRpc.peer(machine),
         body = wire(trial, text, context, peer),
         {:ok, %{"admission" => "accepted"}} <-
           soon(fn -> post(peer, domain(experiment), "/evals/room", body, experiment.id) end) do
      :ok
    else
      {:ok, %{"message" => why}} when is_binary(why) -> {:no, why}
      {word, why} when word in [:error, :unsure] and is_binary(why) -> {:no, why}
      :changed -> {:no, "The agent changed since this was planned."}
      _no_answer -> {:no, "#{machine} did not answer."}
    end
  end

  # The owner waits for this answer, and nothing runs there whether it comes or not.
  defp soon(ask) do
    task = Task.async(ask)

    case Task.yield(task, @room_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, answer} -> answer
      _late -> :late
    end
  end

  # The task goes by its digest alone. Its checks can be commands, and none crosses the link.
  defp wire(%{experiment: experiment} = trial, text, context, peer) do
    agent = Repo.get!(Agent, experiment.agent_id)
    version = Agents.current_version(agent)
    project = agent.project_id && Repo.get!(Project, agent.project_id)

    %{
      id: trial.id,
      experiment_id: experiment.id,
      task: trial.task.digest,
      digest: trial.side.launch_digest,
      text: text,
      context: context,
      tools: version.tools,
      autonomy: Autonomy.effective(project, version),
      harness: experiment.harness,
      model: experiment.model,
      effort: experiment.effort,
      profile: experiment.profile,
      account: Logins.key_for({experiment.harness, experiment.profile}, peer),
      minutes: trial.task.time_limit_minutes
    }
  end

  defp admitted({:ok, %{"admission" => word}}, trial) when word in ["accepted", "existing"] do
    note(trial.experiment.machine, nil)
    _ = TrialRunner.begin(trial, [])
    {:snooze, @look_s}
  end

  defp admitted({:ok, %{"admission" => "ineligible", "message" => why}}, trial)
       when is_binary(why),
       do: hold(trial.experiment, why)

  # Busy, or no answer. The same trial is asked for again, and the page says why it waits.
  defp admitted(answer, trial) do
    note(trial.experiment.machine, why(answer))
    {:snooze, @busy_s}
  end

  defp why({word, why}) when word in [:error, :unsure] and is_binary(why), do: why
  defp why(_busy), do: nil

  # Why everything that goes to `machine` waits, the experiments behind a known case too, or nil
  # once it answers.
  defp note(machine, why) do
    open = from e in Experiment, where: e.machine == ^machine and e.status in [:waiting, :running]

    other =
      if why,
        do: from(e in open, where: is_nil(e.status_reason) or e.status_reason != ^why),
        else: from(e in open, where: not is_nil(e.status_reason))

    for {id, status} <- Repo.all(from e in other, select: {e.id, e.status}) do
      Repo.update_all(from(e in other, where: e.id == ^id), set: [status_reason: why])
      Experiments.tell(id, {:status, status})
    end

    :ok
  end

  defp look(trial) do
    if online?(trial.machine) do
      case each_domain(trial.machine, &get(&1, &2, "/evals/runs/" <> trial.id, trial.id)) do
        {:ok, answer} ->
          note(trial.machine, nil)
          answered(trial, answer)

        no_answer ->
          if why = why(no_answer), do: note(trial.machine, why)
          unanswered(trial)
      end
    else
      away(trial)
    end
  end

  defp answered(trial, %{"state" => "ended", "result" => %{} = result} = answer),
    do: write_down(trial, result, answer["carried"])

  defp answered(trial, %{"state" => "ended"}) do
    :ok = TrialRunner.record!(trial, TrialRun.nothing(:error), [])
    confirm(trial)
  end

  defp answered(trial, %{"state" => state}) when state in ["stopped", "taken"],
    do: TrialRunner.record!(trial, TrialRun.nothing(:ended_by_owner), [])

  # That machine lost it, so nobody can tell how it ended.
  defp answered(trial, %{"state" => "unknown"}), do: lost(trial)
  defp answered(_trial, _runs), do: {:snooze, @look_s}

  # A run takes an hour at most, so nobody answers for one this old any more.
  defp unanswered(trial) do
    if DateTime.diff(DateTime.utc_now(), trial.started_at, :hour) >= 24,
      do: TrialRunner.record!(trial, TrialRun.nothing(:network), []),
      else: {:snooze, @away_s}
  end

  defp write_down(%{experiment: experiment} = trial, result, carried) do
    tasks = Path.join(Room.experiment_dir(experiment.id), "tasks")
    {:ok, task} = TaskFile.read(Path.join(tasks, trial.task_id <> ".md"))
    checks = TrialRun.checks(task)
    digest = trial |> Room.trial_dir() |> Carried.keep!(carried)
    :ok = TrialRunner.record!(trial, read(result, digest, length(checks)), checks)
    confirm(trial)
  end

  # Nothing the other machine says is taken for more than it is.
  defp read(result, digest, checks) do
    held = for held when held in [true, false, nil] <- List.wrap(result["held"]), do: held
    reason = Ending.reason(result["reason"])
    whole? = reason != :finished or length(held) == checks

    %{
      reason: if(whole?, do: reason, else: :error),
      reset_at: time(result["reset_at"]),
      held: if(whole?, do: held, else: []),
      came_up: if(is_boolean(result["came_up"]), do: result["came_up"]),
      digest: digest,
      leaked?: false,
      ran: %{
        program_version: word(result["program_version"]),
        reported_model: word(result["reported_model"]),
        input_tokens: number(result["input_tokens"]),
        output_tokens: number(result["output_tokens"]),
        duration_ms: number(result["duration_ms"])
      }
    }
  end

  defp word(word), do: if(is_binary(word), do: word)
  defp number(number), do: if(is_integer(number) and number >= 0, do: number)

  defp time(text) do
    with true <- is_binary(text), {:ok, at, _offset} <- DateTime.from_iso8601(text) do
      at
    else
      _none -> nil
    end
  end

  defp confirm(trial) do
    path = "/evals/runs/#{trial.id}/taken"

    case each_domain(trial.machine, &post(&1, &2, path, %{}, trial.id)) do
      {:ok, _answer} -> :ok
      :unlinked -> :ok
      _no_answer -> {:snooze, @away_s}
    end
  end

  ## Stop

  @doc """
  Sends a stop for each trial of `experiment` that may run on its machine. It belongs into the
  transaction that ends the experiment.
  """
  @spec stop!(Experiment.t()) :: :ok
  def stop!(%Experiment{} = experiment) do
    asked =
      from t in Trial,
        where: t.experiment_id == ^experiment.id and t.machine == ^(experiment.machine || ""),
        where: t.status in [:waiting, :running],
        select: t.id

    with true <- runs?(experiment), [_ | _] = ids <- Repo.all(asked) do
      args = %{"machine" => experiment.machine, "experiment_id" => experiment.id, "ids" => ids}
      Oban.insert!(EvalStop.new(args))
    end

    :ok
  end

  @doc "Hands a stop to `machine`, or puts it off until that one can be reached."
  @spec stop(String.t(), String.t(), [String.t()]) :: :ok | {:snooze, pos_integer()}
  def stop(machine, experiment_id, ids) do
    body = %{experiment_id: experiment_id, ids: ids}

    case each_domain(machine, &post(&1, &2, "/evals/stop", body, experiment_id)) do
      {:ok, _answer} -> :ok
      :unlinked -> :ok
      _no_answer -> {:snooze, @away_s}
    end
  end

  # The agent can have moved to the other domain since the trial went out. An id tells nothing,
  # so each domain of the link is asked until one knows it.
  defp each_domain(machine, request) do
    case AgentRpc.peer(machine) do
      {:ok, peer} ->
        answers = Enum.map(peer.allowed_domains, &request.(peer, &1))

        Enum.find(answers, &known?/1) || Enum.find(answers, &(not match?({:ok, _}, &1))) ||
          List.first(answers) || :unlinked

      {:error, _why} ->
        if linked?(machine), do: :off, else: :unlinked
    end
  end

  defp known?({:ok, %{"state" => "unknown"}}), do: false
  defp known?(answer), do: match?({:ok, _}, answer)

  defp linked?(machine) do
    case Instances.read_peers() do
      {:ok, %{peers: peers}} -> Enum.any?(peers, &(&1.name == machine))
      {:error, _why} -> true
    end
  end

  defp get(peer, domain, path, id), do: AgentRpc.ask(peer, domain, :get, path, %{}, from(id))

  defp post(peer, domain, path, body, id),
    do: AgentRpc.ask(peer, domain, :post, path, body, from(id))

  defp from(id), do: %{agent: "evals", session_id: id}
end
