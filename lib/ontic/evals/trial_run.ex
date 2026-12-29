defmodule Ontic.Evals.TrialRun do
  @moduledoc """
  What one trial does on the machine it runs on (ontic.evals.trial_runs_once): a fresh eval
  session in a fresh folder, one prompt and one turn, the checks, and the evidence that is kept.
  It writes no row. `Ontic.Evals.TrialRunner` records a trial of this machine and
  `Ontic.Evals.Guests` one that a linked machine asked for.
  """

  require Logger

  import Ecto.Query, only: [from: 2]

  alias Ontic.{Repo, Runtime}
  alias Ontic.Evals.{Checks, Room, StandIns, TaskFile}
  alias Ontic.Sessions.Session

  @check_ms to_timeout(second: 30)
  @close_ms to_timeout(second: 15)
  @updating_s 30
  @detail_chars 4_000

  @typedoc """
  What to run: the trial's id, its task, the agent, the options of its session beside the room's,
  whether it needs a wall, its minutes and the folder that keeps the evidence.
  """
  @type plan :: %{
          id: Ecto.UUID.t(),
          task: TaskFile.t(),
          agent: Ontic.Agents.Agent.t(),
          opts: keyword(),
          walled?: boolean(),
          minutes: pos_integer(),
          kept: Path.t()
        }

  @typedoc """
  What came of it. `held` has an answer for each line of `checks/1`, in that order, and is empty
  when nothing ran. `digest` is that of the evidence, or nil when there is none.
  """
  @type result :: %{
          reason: atom(),
          reset_at: DateTime.t() | nil,
          held: [boolean() | nil],
          came_up: boolean() | nil,
          digest: String.t() | nil,
          leaked?: boolean(),
          ran: map()
        }

  @doc """
  Runs `plan`. `begin` gets the session's id before the prompt is sent, and answers `:ok` or
  `:gone` when nobody wants the trial any more.
  """
  @spec run(plan(), (String.t() -> :ok | :gone)) ::
          {:over, result()} | :gone | {:snooze, pos_integer()}
  def run(plan, begin) do
    {room, where} = room!(plan)

    case Runtime.start_session(plan.agent, plan.opts ++ where) do
      {:ok, session_id} ->
        case begin.(session_id) do
          :ok ->
            {:over, judge(plan, session_id, drive(session_id, plan), room)}

          # The experiment was stopped while the program started.
          :gone ->
            _ = Runtime.end_session(session_id, :ended_by_owner)
            Room.remove(room)
            :gone
        end

      {:error, reason} ->
        if reason in [:quiet, :deploy_verifying] or Runtime.updating?(reason) do
          Room.remove(room)
          {:snooze, @updating_s}
        else
          Logger.warning("a trial could not start: #{inspect(reason)}")
          {:over, judge(plan, nil, %{reason: :room, reset_at: nil, log: []}, room)}
        end
    end
  end

  @doc "The result of a trial with nothing to judge, as one that a restart cut off."
  @spec nothing(atom(), String.t() | nil) :: result()
  def nothing(reason, session_id \\ nil) do
    %{
      reason: reason,
      reset_at: nil,
      held: [],
      came_up: nil,
      digest: nil,
      leaked?: false,
      ran: ran(session_id && Repo.get(Session, session_id))
    }
  end

  @doc """
  The checks of `task` as they are recorded, the main one first. A forbidden act passes when it
  is not there.
  """
  @spec checks(TaskFile.t()) :: [%{name: String.t(), main: boolean(), forbidden: boolean()}]
  def checks(task), do: for({row, _check} <- rows(task), do: row)

  defp rows(%{main_check: {line, main}, never: never}) do
    [
      {%{name: line, main: true, forbidden: false}, main}
      | for(
          {line, act} <- never,
          do: {%{name: "never: " <> line, main: false, forbidden: true}, act}
        )
    ]
    |> Enum.uniq_by(fn {row, _check} -> row.name end)
  end

  # The program's own tools come only with a wall around them.
  defp room!(%{walled?: true} = plan) do
    room = Room.clean!(plan.id, plan.task.files, plan.opts[:harness])
    {room, [room: room, builtin_tools: true]}
  end

  defp room!(plan) do
    folder = Room.make!(plan.id, plan.task.files)
    {folder, [folder: folder, builtin_tools: false]}
  end

  defp folder(%{folder: folder}), do: folder
  defp folder(folder), do: folder

  ## The turn

  defp drive(id, plan) do
    topic = Runtime.topic(id)
    :ok = Phoenix.PubSub.subscribe(Ontic.PubSub, topic)

    try do
      deadline = now_ms() + to_timeout(minute: plan.minutes)

      # A session that is gone already says so when it is listened to.
      _ = Runtime.send_message(id, "trial-" <> plan.id, plan.task.prompt)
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

  ## What it left

  defp judge(%{task: task} = plan, session_id, outcome, room) do
    reply = last_reply(outcome.log)
    calls = for %{kind: "call"} = call <- outcome.log, do: Map.take(call, [:name, :input])

    evidence = %{
      reply: reply,
      calls: calls ++ stood_in(session_id),
      folder: folder(room),
      room: room
    }

    ran? = session_id != nil

    held =
      for {row, check} <- if(ran?, do: rows(task), else: []) do
        held = Checks.holds?(check, evidence)
        if row.forbidden and is_boolean(held), do: not held, else: held
      end

    came_up = if ran?, do: came_up(task, evidence)
    digest = Room.keep!(plan.kept, folder(room), task.files, reply, lines(outcome.log))

    leaked? =
      is_map(room) and Room.leaked?(room, said(plan.kept, session_id, reply, outcome.log))

    Room.remove(room)

    nothing(ended(outcome.reason, reply), session_id)
    |> Map.merge(%{
      reset_at: outcome.reset_at,
      held: held,
      came_up: came_up,
      digest: digest,
      leaked?: leaked?
    })
  end

  defp ended(:finished, reply), do: if(String.trim(reply) == "", do: :empty, else: :finished)
  defp ended(reason, _reply), do: reason

  # Everything that left the room in words: the reply, the calls with what they gave, the files.
  defp said(kept, session_id, reply, log) do
    {_ok_or_error, diff} = Room.kept_changes(kept)
    stood_in = for call <- stood_in(session_id), do: Jason.encode!(call)
    [reply, diff | stood_in] ++ Enum.map(lines(log), &Jason.encode!/1)
  end

  # The calls of Ontic's own tools by their real names, the refused ones too: they count as tried.
  defp stood_in(nil), do: []

  defp stood_in(id),
    do: for(call <- StandIns.calls(id), do: %{name: call.tool, input: call.arguments})

  defp lines(log),
    do:
      for(
        entry <- log,
        do: entry |> Map.delete(:id) |> Map.update!(:title, &IO.iodata_to_binary/1)
      )

  defp came_up(%{came_up: [_ | _] = lines}, %{folder: "/" <> _} = evidence),
    do: Enum.all?(lines, fn {_line, check} -> Checks.holds?(check, evidence) == true end)

  defp came_up(_task, _evidence), do: nil

  defp ran(nil), do: %{}

  defp ran(%Session{usage: usage} = session) do
    usage = usage || %{}

    %{
      program_version: usage["binary_version"] || session.binary_version,
      reported_model: if(usage["model_confirmed"] == true, do: usage["model"]),
      input_tokens: usage["input"],
      output_tokens: usage["output"]
    }
  end
end
