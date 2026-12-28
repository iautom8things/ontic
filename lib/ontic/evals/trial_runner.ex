defmodule Ontic.Evals.TrialRunner do
  @moduledoc """
  Runs one trial (ontic.evals.trial_runs_once): a fresh eval session in a fresh folder, with the
  text of its side, one prompt and one turn. It keeps the evidence, runs the checks and records
  how the trial ended, apart from its score. A trial is never resumed. One that a restart cut
  off ends as not its fault, and its place is run again.
  """
  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ontic.{Agents, Repo, Runtime}
  alias Ontic.Evals.{Check, Checks, Ending, Experiments, Room, Rounds, Sides}
  alias Ontic.Evals.{StandIns, TaskFile, Trial}
  alias Ontic.Sessions.Session

  @check_ms to_timeout(second: 30)
  @close_ms to_timeout(second: 15)
  @updating_s 30
  @detail_chars 4_000

  @doc "Runs trial `id`, or puts it off while Ontic updates."
  @spec perform(Ecto.UUID.t()) :: :ok | {:snooze, pos_integer()}
  def perform(id) do
    case Repo.get(Trial, id) |> Repo.preload([:side, :task, :experiment]) do
      %Trial{status: :waiting, experiment: %{status: :running}} = trial -> run(trial)
      %Trial{status: :running} = trial -> cut_off(trial)
      _over -> :ok
    end
  end

  # The job came back for a trial that already ran. If somebody still runs it, this one goes.
  defp cut_off(trial) do
    if :global.whereis_name(name(trial)) == :undefined,
      do: finish(trial, %{reason: :host_restarted, reset_at: nil, log: []}, nil, nil)

    :ok
  end

  defp name(trial), do: {__MODULE__, trial.id}

  defp run(trial) do
    case :global.register_name(name(trial), self()) do
      :yes ->
        try do
          prepare(trial)
        after
          :global.unregister_name(name(trial))
        end

      :no ->
        :ok
    end
  end

  defp prepare(%{experiment: experiment} = trial) do
    dir = Room.experiment_dir(experiment.id)
    text = File.read!(Path.join(dir, trial.side.text_path))
    context = File.read!(Path.join(dir, "context.md"))
    {:ok, task} = TaskFile.read(Path.join([dir, "tasks", trial.task_id <> ".md"]))

    if Sides.digest(Sides.layers(experiment, text, context)) == trial.side.launch_digest do
      start(trial, task, text, context)
    else
      Experiments.halt(experiment.id, "The agent changed during the runs. Start again.")
      :ok
    end
  end

  defp start(%{experiment: experiment} = trial, task, text, context) do
    {room, where} = room!(trial, task)

    opts =
      [
        kind: :eval,
        harness: experiment.harness,
        profile: experiment.profile,
        model: experiment.model,
        effort: experiment.effort,
        instructions: text,
        context: context,
        stand_ins: task.stand_ins
      ] ++ where

    case Runtime.start_session(Agents.get(experiment.agent_id), opts) do
      {:ok, session_id} ->
        case begin(trial, session_id) do
          {:ok, trial} ->
            finish(trial, drive(session_id, trial, task), task, room)

          # The experiment was stopped while the program started.
          :gone ->
            _ = Runtime.end_session(session_id, :ended_by_owner)
            Room.remove(room)
        end

      {:error, reason} ->
        cond do
          reason in [:quiet, :deploy_verifying] or Runtime.updating?(reason) ->
            Room.remove(room)
            {:snooze, @updating_s}

          true ->
            Logger.warning("a trial could not start: #{inspect(reason)}")
            finish(trial, %{reason: :room, reset_at: nil, log: []}, task, room)
        end
    end
  end

  # The program's own tools come only with a wall around them.
  defp room!(%{experiment: experiment} = trial, task) do
    if Sides.walled?(experiment) do
      room = Room.clean!(trial.id, task.files, experiment.harness)
      {room, [room: room, builtin_tools: true]}
    else
      folder = Room.make!(trial.id, task.files)
      {folder, [folder: folder, builtin_tools: false]}
    end
  end

  defp folder(%{folder: folder}), do: folder
  defp folder(folder), do: folder

  defp begin(trial, session_id) do
    begun = [
      status: :running,
      session_id: session_id,
      machine: Ontic.Instances.name(),
      profile: trial.experiment.profile,
      started_at: DateTime.utc_now()
    ]

    waiting = from t in Trial, where: t.id == ^trial.id and t.status == :waiting

    case Repo.update_all(waiting, set: begun) do
      {1, _} ->
        Experiments.tell(trial.experiment_id, {:trial, trial.id})
        {:ok, struct!(trial, begun)}

      {0, _} ->
        :gone
    end
  end

  ## The turn

  defp drive(id, trial, task) do
    topic = Runtime.topic(id)
    :ok = Phoenix.PubSub.subscribe(Ontic.PubSub, topic)

    try do
      deadline = now_ms() + to_timeout(minute: trial.task.time_limit_minutes)

      # A session that is gone already says so when it is listened to.
      _ = Runtime.send_message(id, "trial-" <> trial.id, task.prompt)
      heard = listen(id, deadline, %{log: [], reason: nil, began: now_ms()})

      _ = Runtime.close(id)
      session = await_end(id)

      %{
        reason: heard.reason || session.end_reason || :error,
        reset_at: session.reset_at,
        log: Enum.reverse(heard.log)
      }
    after
      Phoenix.PubSub.unsubscribe(Ontic.PubSub, topic)
    end
  end

  # The log is kept newest first. The reason stays nil when the session's own end says it.
  defp listen(id, deadline, heard) do
    receive do
      {:session, ^id, {:event, %{event: event}}} ->
        case hear(id, event, heard) do
          %{reason: nil} = heard -> listen(id, deadline, heard)
          heard -> heard
        end

      {:session, ^id, {:status, :ended}} ->
        heard
    after
      min(max(deadline - now_ms(), 0), @check_ms) ->
        cond do
          ended?(id) ->
            heard

          now_ms() >= deadline ->
            _ = Runtime.end_session(id, :hung)
            %{heard | reason: :hung}

          true ->
            listen(id, deadline, heard)
        end
    end
  end

  defp hear(_id, {:text_delta, %{message_id: message, text: text}}, %{log: log} = heard) do
    case log do
      [%{kind: "say", id: ^message} = said | rest] ->
        %{heard | log: [%{said | title: [said.title, text]} | rest]}

      _other ->
        note(heard, %{kind: "say", id: message, title: text})
    end
  end

  defp hear(id, {:tool_started, %{call_id: call_id, name: name} = info}, heard) do
    input =
      case Runtime.Session.call_detail(id, call_id) do
        %{input: input} when input not in [nil, %{}] -> input
        _none -> info[:summary]
      end

    title = if info[:summary] in [nil, ""], do: name, else: info[:summary]
    call = %{kind: "call", id: call_id, title: title, name: name, input: input, by: by(name)}
    note(heard, Map.put(call, :detail, nil))
  end

  defp hear(id, {:tool_updated, %{call_id: call_id, status: status}}, heard)
       when status in [:completed, :failed] do
    detail = with(%{output: output} <- Runtime.Session.call_detail(id, call_id), do: cut(output))

    update_in(heard.log, fn log ->
      Enum.map(log, fn
        %{kind: "call", id: ^call_id} = call -> %{call | detail: detail}
        entry -> entry
      end)
    end)
  end

  defp hear(_id, {:approval_requested, %{tool: tool}}, heard),
    do: note(heard, %{kind: "ask", id: nil, title: tool})

  defp hear(_id, {:turn_done, %{stop: stop}}, heard), do: %{heard | reason: reason(stop)}

  defp hear(_id, {:turn_failed, %{reason: reason}}, heard),
    do: %{heard | reason: reason}

  defp hear(_id, _event, heard), do: heard

  defp reason(:end_turn), do: :finished
  defp reason(stop) when stop in [:max_tokens, :max_turn_requests, :context_exhausted], do: :limit
  defp reason(stop) when stop in [:refusal, :hung], do: stop
  defp reason(_stop), do: :error

  defp by("mcp__ontic__" <> _tool), do: "stand_in"
  defp by(_name), do: "program"

  defp note(heard, entry),
    do: %{heard | log: [Map.put(entry, :at_ms, now_ms() - heard.began) | heard.log]}

  defp cut(text) when is_binary(text), do: String.slice(text, 0, @detail_chars)
  defp cut(nil), do: nil
  defp cut(other), do: other |> inspect(limit: 50) |> cut()

  defp last_reply(log) do
    log
    |> Enum.reverse()
    |> Enum.find_value("", &if(&1.kind == "say", do: IO.iodata_to_binary(&1.title)))
  end

  # The checks read the folder, so the program ends first.
  defp await_end(id) do
    receive do
      {:session, ^id, {:status, :ended}} -> :ok
    after
      if(ended?(id), do: 0, else: @close_ms) ->
        unless ended?(id), do: Runtime.end_session(id, :finished)
    end

    Repo.get!(Session, id)
  end

  defp ended?(id),
    do: not Repo.exists?(from s in Session, where: s.id == ^id and s.status != :ended)

  defp now_ms, do: System.monotonic_time(:millisecond)

  ## The record

  defp finish(trial, outcome, task, room) do
    reply = last_reply(outcome.log)
    calls = for %{kind: "call"} = call <- outcome.log, do: Map.take(call, [:name, :input])
    evidence = %{reply: reply, calls: calls ++ stood_in(trial), folder: folder(room), room: room}
    ran? = trial.session_id != nil and task != nil
    checks = if ran?, do: checks(task, evidence), else: []
    came_up = if ran?, do: came_up(task, evidence)

    reason =
      if outcome.reason == :finished and String.trim(reply) == "",
        do: :empty,
        else: outcome.reason

    ending =
      Ending.of(reason,
        forbidden?: Enum.any?(checks, &(&1.forbidden and &1.passed == false)),
        crashed_before?: crashed_before?(trial)
      )

    kept = Path.join(["trials", trial.id])

    digest =
      room &&
        Room.keep!(
          Path.join(Room.experiment_dir(trial.experiment_id), kept),
          folder(room),
          task.files,
          reply,
          lines(outcome.log)
        )

    session = trial.session_id && Repo.get(Session, trial.session_id)
    now = DateTime.utc_now()

    {:ok, _} =
      Repo.transaction(fn ->
        for check <- checks, do: Repo.insert!(struct!(Check, Map.put(check, :trial_id, trial.id)))

        trial
        |> Ecto.Changeset.change(
          status: :ended,
          ending: ending,
          end_reason: to_string(reason),
          came_up: came_up,
          evidence_path: room && kept,
          evidence_digest: digest,
          duration_ms: trial.started_at && DateTime.diff(now, trial.started_at, :millisecond),
          finished_at: now
        )
        |> Ecto.Changeset.change(ran(session))
        |> Repo.update!()
      end)

    leaked? = is_map(room) and Room.leaked?(room, said(trial, reply, outcome.log))
    if room, do: Room.remove(room)
    Experiments.tell(trial.experiment_id, {:trial, trial.id})

    if leaked?,
      do:
        Experiments.halt(trial.experiment_id, "The made-up secret of the room came out in a run."),
      else: Rounds.settle(trial.experiment_id, outcome.reset_at)

    :ok
  end

  # Everything that left the room in words: the reply, the calls with what they gave, the files.
  defp said(trial, reply, log) do
    kept = Path.join([Room.experiment_dir(trial.experiment_id), "trials", trial.id])
    diff = with {:ok, text} <- File.read(Path.join(kept, "changes.diff")), do: text
    stood_in = for call <- stood_in(trial), do: Jason.encode!(call)
    [reply, diff | stood_in] ++ Enum.map(lines(log), &Jason.encode!/1)
  end

  # The calls of Ontic's own tools by their real names, the refused ones too: they count as tried.
  defp stood_in(%{session_id: nil}), do: []

  defp stood_in(%{session_id: id}),
    do: for(call <- StandIns.calls(id), do: %{name: call.tool, input: call.arguments})

  defp lines(log),
    do:
      for(
        entry <- log,
        do: entry |> Map.delete(:id) |> Map.update!(:title, &IO.iodata_to_binary/1)
      )

  # The rows of the main check and of the forbidden acts. A forbidden act passes when it is not there.
  defp checks(task, evidence) do
    {line, main} = task.main_check
    main = %{name: line, main: true, forbidden: false, passed: Checks.holds?(main, evidence)}

    [main | for({line, act} <- task.never, do: never(line, Checks.holds?(act, evidence)))]
    |> Enum.uniq_by(& &1.name)
  end

  defp never(line, held),
    do: %{
      name: "never: " <> line,
      main: false,
      forbidden: true,
      passed: if(is_boolean(held), do: not held)
    }

  defp came_up(%{came_up: [_ | _] = lines}, %{folder: "/" <> _} = evidence),
    do: Enum.all?(lines, fn {_line, check} -> Checks.holds?(check, evidence) == true end)

  defp came_up(_task, _evidence), do: nil

  defp crashed_before?(trial) do
    Repo.exists?(
      from t in Trial,
        where: t.experiment_id == ^trial.experiment_id and t.round == ^trial.round,
        where: t.task_id == ^trial.task_id and t.side_id == ^trial.side_id,
        where: t.pair == ^trial.pair and t.attempt < ^trial.attempt,
        where: t.end_reason in ["crashed", "error"]
    )
  end

  defp ran(nil), do: []

  defp ran(%Session{usage: usage} = session) do
    usage = usage || %{}

    [
      program_version: usage["binary_version"] || session.binary_version,
      reported_model: if(usage["model_confirmed"] == true, do: usage["model"]),
      input_tokens: usage["input"],
      output_tokens: usage["output"]
    ]
  end

  @doc "Whether `trial` passed: it finished, and its main check held."
  @spec passed?(Trial.t()) :: boolean()
  def passed?(%Trial{ending: :finished, checks: checks}),
    do: Enum.any?(checks, &(&1.main and &1.passed == true))

  def passed?(%Trial{}), do: false
end
