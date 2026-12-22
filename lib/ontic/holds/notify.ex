defmodule Ontic.Holds.Notify do
  @moduledoc """
  Durable system-message delivery for hold and draft decisions.

  Immediate delivery tries the original live session, then any live session on
  its logical target, then wakes a dormant session or starts/resumes the target
  (using a thread's current agent if pilots switched). Transient launch/delivery
  errors enqueue a retryable Oban job instead of burying the notice in an ended
  session's inbox where no process will ever read it.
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
  alias Ontic.Runtime.Inbox
  alias Ontic.Sessions.Session
  alias Ontic.Threads.Thread
  alias Ontic.Watches.{Deliver, Watch}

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
      {:retry, reason} -> {:error, reason}
    end
  end

  @doc false
  def attempt(session_id, text, via, message_id) do
    case Runtime.send_system(session_id, text, via, message_id) do
      :ok ->
        :ok

      {:error, :not_live} ->
        case Repo.get(Session, session_id) do
          nil -> :permanent
          session -> deliver_not_live(session, text, via, message_id)
        end

      {:error, reason} ->
        if permanent_error?(reason), do: :permanent, else: {:retry, reason}
    end
  end

  defp deliver_not_live(%Session{kind: kind, status: status} = session, text, via, message_id)
       when kind in [:chat, :worker] and status != :ended do
    case live_target_id(session) do
      id when is_binary(id) ->
        send_or_retry(id, text, via, message_id)

      nil ->
        case Runtime.wake_for_message(session) do
          {:ok, woken_id} ->
            send_or_retry(woken_id, text, via, message_id)

          :unchanged ->
            if Runtime.whereis(session.id) != nil do
              send_or_retry(session.id, text, via, message_id)
            else
              {:retry, :not_live}
            end

          {:error, :not_live} ->
            case Repo.get(Session, session.id) do
              %Session{status: :ended} = ended ->
                relaunch_ended(ended, text, via, message_id)

              nil ->
                :permanent

              _still_open ->
                {:retry, :not_live}
            end

          {:error, reason} ->
            if permanent_error?(reason), do: :permanent, else: {:retry, reason}
        end
    end
  end

  defp deliver_not_live(%Session{kind: kind, status: :ended} = session, text, via, message_id)
       when kind in [:chat, :worker] do
    case live_target_id(session) do
      id when is_binary(id) ->
        send_or_retry(id, text, via, message_id)

      nil ->
        relaunch_ended(session, text, via, message_id)
    end
  end

  defp deliver_not_live(%Session{status: status} = session, text, via, _message_id)
       when status != :ended do
    {:ok, _row} = Inbox.system(session.id, text, via)
    :ok
  end

  defp deliver_not_live(_ended_other, _text, _via, _message_id), do: :permanent

  defp live_target_id(session) do
    case Watches.target(session) do
      {:ok, target} -> Deliver.live(target)
      {:error, _} -> nil
    end
  end

  defp relaunch_ended(%Session{kind: :chat, thread_id: thread_id}, text, via, message_id)
       when is_binary(thread_id) do
    case Threads.get(thread_id) do
      %Thread{archived_at: nil, agent_id: agent_id} when is_binary(agent_id) ->
        start_and_send(agent_id, [kind: :chat, thread_id: thread_id], text, via, message_id)

      _missing_or_archived ->
        :permanent
    end
  end

  defp relaunch_ended(%Session{kind: :chat} = session, text, via, message_id) do
    start_and_send(session.agent_id, [kind: :chat, thread_id: nil], text, via, message_id)
  end

  defp relaunch_ended(%Session{kind: :worker, ticket_ref: ref} = session, text, via, message_id) do
    if Watches.gone(%Watch{target_type: :worker, target_id: ref}) != nil do
      :permanent
    else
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

      start_and_send(session.agent_id, opts, text, via, message_id)
    end
  end

  defp start_and_send(agent_id, opts, text, via, message_id) do
    case Runtime.start_session(agent_id, opts) do
      {:ok, id} ->
        send_or_retry(id, text, via, message_id)

      {:error, reason} ->
        if permanent_error?(reason), do: :permanent, else: {:retry, reason}
    end
  end

  defp send_or_retry(id, text, via, message_id) do
    case Runtime.send_system(id, text, via, message_id) do
      :ok -> :ok
      {:error, reason} -> if permanent_error?(reason), do: :permanent, else: {:retry, reason}
    end
  end

  defp permanent_error?(reason)
       when reason in [:gone, :no_thread, :archived, :domain_revoked, :not_found],
       do: true

  defp permanent_error?(_reason), do: false
end
