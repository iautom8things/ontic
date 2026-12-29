defmodule Ontic.Holds.Notify do
  @moduledoc """
  Durable system-message delivery for hold and draft decisions.

  Immediate delivery tries the original live session, then any live session on
  its logical target, then wakes a dormant session or starts/resumes the target
  (using a thread's current agent if pilots switched). Transient launch/delivery
  errors enqueue a retryable Oban job instead of burying the notice in an ended
  session's inbox where no process will ever read it. While Recovery works at a boot
  nothing is delivered (`Ontic.Runtime.Recovery.running?/0`), and the job waits for it.
  """
  use Oban.Worker,
    queue: :watches,
    max_attempts: 5,
    unique: [
      period: :infinity,
      keys: [:message_id],
      states: [:available, :scheduled, :executing, :retryable]
    ]

  require Logger

  alias Ontic.{Repo, Runtime, Threads, Watches}
  alias Ontic.Agents.Rest
  alias Ontic.Runtime.Inbox
  alias Ontic.Sessions.Session
  alias Ontic.Threads.{Onward, Thread}
  alias Ontic.Watches.{Deliver, Watch}

  @rest_seconds 600

  @doc """
  Delivers a system decision notice to `session_id` (or its logical target if
  replaced), enqueuing a durable Oban retry on transient errors.
  """
  @spec deliver_or_enqueue(String.t(), String.t(), String.t(), String.t()) :: :ok
  def deliver_or_enqueue(session_id, text, via, message_id) do
    case attempt(session_id, text, via, message_id) do
      :ok ->
        :ok

      :permanent ->
        :ok

      {:retry, reason} ->
        Logger.warning(
          "Hold/draft decision notice #{message_id} for session #{session_id} failed transiently " <>
            "(#{inspect(reason)}); enqueuing durable retry"
        )

        _ =
          Oban.insert(
            new(%{
              "session_id" => session_id,
              "text" => text,
              "via" => via,
              "message_id" => message_id
            })
          )

        :ok
    end
  end

  @impl Oban.Worker
  def perform(%Oban.Job{
        args: %{
          "session_id" => session_id,
          "text" => text,
          "via" => via,
          "message_id" => message_id
        }
      }) do
    case attempt(session_id, text, via, message_id) do
      :ok -> :ok
      :permanent -> :ok
      {:retry, :recovering} -> {:snooze, 5}
      # Its thread is on the way to another machine.
      {:retry, :moving} -> {:snooze, 60}
      # Its chief of staff rests, and reads the answer when it is back.
      {:retry, :resting} -> {:snooze, @rest_seconds}
      {:retry, reason} -> {:error, reason}
    end
  end

  @doc false
  def attempt(session_id, text, via, message_id) do
    if Runtime.Recovery.running?(),
      do: {:retry, :recovering},
      else: attempt_now(session_id, text, via, message_id)
  end

  defp attempt_now(session_id, text, via, message_id) do
    case Runtime.send_system(session_id, text, via, message_id) do
      :ok ->
        :ok

      {:error, :not_live} ->
        case Repo.get(Session, session_id) do
          nil -> :permanent
          session -> deliver_not_live(session, text, via, message_id)
        end

      {:error, reason} ->
        failed(reason)
    end
  end

  defp deliver_not_live(%Session{kind: kind} = session, text, via, message_id)
       when kind in [:chat, :worker] do
    case Watches.target(session) do
      {:ok, target} -> to_target(target, session, text, via, message_id)
      {:error, _none} -> :permanent
    end
  end

  defp deliver_not_live(%Session{status: status} = session, text, via, _message_id)
       when status != :ended do
    {:ok, _row} = Inbox.system(session.id, text, via)
    :ok
  end

  defp deliver_not_live(_ended_other, _text, _via, _message_id), do: :permanent

  # The notice goes where any wake for its target goes, and wakes nothing that is over.
  defp to_target(target, session, text, via, message_id) do
    case Onward.where(target) do
      nil ->
        if match?(%Session{status: :ended}, Deliver.newest(target)) and over?(target) do
          :permanent
        else
          case if(Rest.resting?(target), do: {:error, :resting}, else: open(target)) do
            {:ok, id} -> send_or_retry(id, text, via, message_id)
            {:error, :not_resumable} -> start_over(target, text, via, message_id)
            {:error, reason} -> failed(reason)
          end
        end

      place ->
        case Onward.pass_on(place, target, text, %{via: via, session_id: session.id}, message_id) do
          :ok -> :ok
          {:error, reason} -> failed(reason)
        end
    end
  end

  # A session that lost its process is ended first, so the next one can start.
  defp open(target) do
    with {:error, :not_live} <- Deliver.open(target),
         %Session{status: status} = dead when status != :ended <- Deliver.newest(target),
         {:error, :not_live} <- Runtime.wake_for_message(dead) do
      Deliver.open(target)
    else
      {:ok, id} -> {:ok, id}
      {:error, reason} -> {:error, reason}
      _unchanged -> {:error, :not_live}
    end
  end

  # A worker whose conversation is lost still hears a decision, with the handoff.
  defp start_over({:worker, ref} = target, text, via, message_id) do
    session = Deliver.newest(target)

    opts = [
      kind: :worker,
      resume: session,
      ticket_ref: ref,
      worktree: session.worktree,
      harness: session.harness,
      profile: session.profile,
      model: session.model,
      effort: session.effort,
      domain: session.domain
    ]

    case Runtime.start_session(session.agent_id, opts) do
      {:ok, id} -> send_or_retry(id, text, via, message_id)
      {:error, reason} -> failed(reason)
    end
  end

  defp start_over(_target, _text, _via, _message_id), do: :permanent

  defp over?({:thread, id}), do: not match?(%Thread{archived_at: nil}, Threads.get(id))

  defp over?({:worker, ref}),
    do: Watches.gone(%Watch{target_type: :worker, target_id: ref}) != nil

  defp over?(_chat), do: false

  defp send_or_retry(id, text, via, message_id) do
    case Runtime.send_system(id, text, via, message_id) do
      :ok -> :ok
      {:error, reason} -> failed(reason)
    end
  end

  defp failed(reason), do: if(permanent_error?(reason), do: :permanent, else: {:retry, reason})

  defp permanent_error?(reason)
       when reason in [:gone, :no_thread, :archived, :not_found],
       do: true

  defp permanent_error?(_reason), do: false
end
