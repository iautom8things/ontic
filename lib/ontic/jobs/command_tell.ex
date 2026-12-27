defmodule Ontic.Jobs.CommandTell do
  @moduledoc """
  Sends an agent what a run has to say (ontic.command_routines.req.saved_first).
  The result is saved before this job exists, so a delivery that fails never runs
  the command again and never changes how it ended.

  An agent that started the run hears of it in the chat it started it from, which
  wakes or resumes (`Ontic.Watches.Deliver.to_session/4`). Any other run goes to the
  routine's own thread or its agent's main chat (`Ontic.Schedules.Target`).

  A refusal while Ontic drains for an update waits. Any other failure is tried again
  for about 4 hours, unless it is final. Then `tell` reads failed with the reason, and
  the result waits on Home.
  """
  use Oban.Worker,
    queue: :delivery,
    max_attempts: 20,
    unique: [
      period: :infinity,
      keys: [:run_id],
      states: [:available, :scheduled, :executing, :retryable]
    ]

  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ontic.{Agents, Attention, CommandRoutines, Repo, Secrets, Watches}
  alias Ontic.CommandRoutines.{Limits, Log, Routine, Run, Tell}
  alias Ontic.Ops.Quiet
  alias Ontic.Runtime.Inbox
  alias Ontic.Schedules.Target
  alias Ontic.Sessions.Session
  alias Ontic.Threads.Onward
  alias Ontic.Watches.Deliver

  @via "command.routine"
  @first_wait_seconds 30
  @longest_wait_seconds 15 * 60
  @drain_seconds 30

  @doc "The job that sends run `run_id` under `message_id`, which a retry keeps."
  @spec job(String.t(), String.t()) :: Oban.Job.changeset()
  def job(run_id, message_id), do: new(%{"run_id" => run_id, "message_id" => message_id})

  @impl Oban.Worker
  def backoff(%Oban.Job{attempt: attempt}),
    do: min(@first_wait_seconds * Integer.pow(2, attempt - 1), @longest_wait_seconds)

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"run_id" => run_id, "message_id" => message_id}} = job) do
    if Watches.ready?() do
      case pending(run_id) do
        {routine, run} -> tell(routine, run, message_id, job)
        nil -> :ok
      end
    else
      {:snooze, 5}
    end
  end

  defp pending(run_id) do
    Repo.one(
      from r in Run,
        join: o in Routine,
        on: o.id == r.routine_id,
        where: r.id == ^run_id and r.tell == "pending",
        select: {o, r}
    )
  end

  # The owner took the agent away after the run ended.
  defp tell(%Routine{agent_id: nil}, %Run{trigger: trigger} = run, _message_id, _job)
       when trigger != "agent",
       do: settle(run, tell: if(run.result, do: "home"))

  defp tell(routine, run, message_id, job) do
    case send_once(routine, run, message_id) do
      {:ok, thread_id} ->
        settle(run,
          tell: "sent",
          told_at: DateTime.utc_now(),
          tell_thread_id: thread_id,
          tell_error: nil
        )

      {:error, reason} ->
        cond do
          Quiet.draining?() -> {:snooze, @drain_seconds}
          final?(reason) or job.attempt >= job.max_attempts -> give_up(run, reason)
          true -> {:error, reason}
        end
    end
  end

  defp final?(reason) when reason in [:gone, :archived, :not_resumable], do: true
  defp final?({:refused, _text}), do: true
  defp final?(_reason), do: false

  defp give_up(run, reason) do
    Logger.warning("command run #{run.id} not told: #{inspect(reason)}")
    settle(run, tell: "failed", tell_error: Tell.why(reason))
  end

  # The inbox can skip the message before this line, and has then settled the run.
  defp settle(%Run{id: id, routine_id: routine_id}, changes) do
    {settled, _} =
      Repo.update_all(from(r in Run, where: r.id == ^id and r.tell == "pending"),
        set: [{:updated_at, DateTime.utc_now()} | changes]
      )

    if settled == 1 do
      CommandRoutines.broadcast(routine_id, id)
      Attention.broadcast()
    end

    :ok
  end

  ## Send

  # Sent means that a session has the message. The try before this one can have died
  # right after the inbox took it, and the database drops a personal message whose
  # reader turned to work a moment ago.
  defp send_once(routine, run, message_id) do
    with nil <- taken(message_id),
         :ok <- deliver(routine, run, message_id),
         do: taken(message_id) || {:error, :not_taken}
  end

  # The thread of the session that has the message or read it. A session that ended
  # before it read the message does not count.
  defp taken(message_id) do
    query =
      from m in Inbox.Row,
        join: s in Session,
        on: s.id == m.session_id,
        where: m.message_id == ^message_id and m.via == @via,
        where: is_nil(m.attachments["skipped"]),
        where: not is_nil(m.delivered_at) or s.status != :ended,
        select: s.thread_id,
        limit: 1

    case Repo.all(query) do
      [thread_id] -> {:ok, thread_id}
      # Its thread runs on another machine, and the message went on there.
      [] -> if Onward.sent?(message_id), do: {:ok, nil}
    end
  end

  defp deliver(routine, %Run{trigger: "agent"} = run, message_id) do
    with :ok <- reachable(run.asked_by_agent_id) do
      Deliver.to_session(
        run.asked_by_session_id,
        text(routine, run),
        from_routine(routine, run),
        message_id
      )
    end
  end

  defp deliver(routine, run, message_id) do
    with :ok <- reachable(routine.agent_id),
         {:ok, target} <- Target.fetch(routine),
         do: Deliver.to_target(target, text(routine, run), from_routine(routine, run), message_id)
  end

  # Nothing else stops a message to an archived agent. It would start a new session.
  defp reachable(agent_id) do
    case Agents.get(agent_id) do
      nil -> {:error, :gone}
      %{archived_at: nil} -> :ok
      _archived -> {:error, :archived}
    end
  end

  # The domain keeps a personal result from an agent on a work profile.
  defp from_routine(routine, run), do: %{via: @via, name: run.name, watch_domain: routine.domain}

  ## The end of the log

  defp text(routine, run),
    do: Tell.text(routine, run, if(Tell.log?(run), do: [tail: tail(run)], else: []))

  # The log is a detail, so a fault here costs the log and never the message.
  defp tail(run) do
    text = run |> Log.tail(Limits.tail_lines()) |> Map.fetch!(:text) |> Tell.last_lines()

    case Secrets.screen(text) do
      :clean -> text
      {:found, findings} -> Secrets.redact(text, findings)
      {:error, _no_verdict} -> :unchecked
    end
  rescue
    error ->
      Logger.warning("command run #{run.id}: its log is left out, #{inspect(error.__struct__)}")
      :unchecked
  end
end
