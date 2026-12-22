defmodule Ontic.Watches.Deliver do
  @moduledoc """
  Hands a watch's run, or a worker's completion notice, to the newest
  session of its target (ontic.runtime.session.req.watch_wake) through
  `Ontic.Runtime.send_peer/4` with a stable message id, so a retried
  delivery starts at most one turn.

  The target's live session takes it. A session Recovery left idle wakes
  (`Ontic.Runtime.wake_for_message/1`), an ended one resumes by its
  harness id (`Ontic.Runtime.resume_for_message/1`), and a chat or thread
  that cannot resume starts a fresh session, as a message from another
  agent would (`Ontic.Messages`). A worker that cannot resume answers an
  error. The owner's routines reach a chat or thread the same way
  (`to_target/4`). Nothing here runs bw or any other command, and the session holds
  no harness schedule while it waits. A delivery into a settled thread
  brings it back into the lists (`Ontic.Threads.message_in/1`).
  """
  import Ecto.Query, only: [from: 2]

  import Ontic.Runtime.Inbox.Row, only: [scheduled_wake?: 1]

  require Logger

  alias Ontic.{Agents, Domains, Repo, Runtime, Watches}
  alias Ontic.Ontology.Impact
  alias Ontic.Sessions.Session
  alias Ontic.Threads.Thread
  alias Ontic.Watches.Watch

  # Matches Ontic.Runtime's @resume_after: ended sessions we may resume when
  # the target's harness, profile and agent have not changed.
  @resume_after ~w(idle crashed hung host_restarted quota login_expired harness_switched)a
  @worker_resume_after [:finished | @resume_after]

  @doc "Delivers `text` for `watch` under `message_id`."
  @spec watch(Watch.t(), String.t(), String.t()) :: :ok | {:error, term()}
  def watch(%Watch{} = watch, text, message_id, before_dispatch \\ nil) do
    from = %{
      session_id: watch.created_by_session_id,
      via: "watches",
      watch_domain: watch.domain,
      watch_kind: watch.kind,
      watch_label: watch.label
    }

    to_target({watch.target_type, watch.target_id}, text, from, message_id, before_dispatch)
  end

  @doc """
  Delivers `text` to session `session_id`'s target, waking or resuming it,
  from `from` (`session_id` and `via`). A helper's session takes it only
  while it is live.
  """
  @spec to_session(String.t(), String.t(), map(), String.t()) :: :ok | {:error, term()}
  def to_session(session_id, text, from, message_id) do
    case Repo.get(Session, session_id) do
      nil ->
        {:error, :gone}

      row ->
        case Watches.target(row) do
          {:ok, target} -> to_target(target, text, from, message_id)
          {:error, _task_session} -> send_live(row.id, text, from, message_id)
        end
    end
  end

  @doc "The id of `target`'s live session, or nil."
  @spec live(Watches.target()) :: String.t() | nil
  def live(target), do: Runtime.lookup(key(target))

  @doc "Sends `text` only when `target` has a live session; a no-op otherwise."
  @spec if_live(Watches.target(), String.t(), map(), String.t()) :: :ok | {:error, term()}
  def if_live(target, text, from, message_id) do
    case live(target) do
      nil -> :ok
      id -> send_live(id, text, from, message_id)
    end
  end

  @doc """
  Delivers `text` to `target`'s newest session, waking, resuming or
  starting one, from `from` (`via`, and `session_id` for an agent's
  message). A wake into a settled thread brings it back into the lists.
  `Ontic.Jobs.ScheduleTick` sends the owner's routines through it.
  """
  @spec to_target(Watches.target(), String.t(), map(), String.t()) :: :ok | {:error, term()}
  def to_target(target, text, from, message_id, before_dispatch \\ nil) do
    with {:ok, id} <- session(target, from),
         :ok <- send_live(id, text, from, message_id, before_dispatch) do
      restore(target)
    end
  end

  @doc false
  def restore({:thread, id}), do: Ontic.Threads.message_in(id)
  def restore(_target), do: :ok

  defp send_live(id, text, from, message_id, before_dispatch \\ nil) do
    from =
      if from[:via] == "pr.watch" and is_nil(from[:session_id]) do
        Map.put(from, :session_id, id)
      else
        from
      end

    # A wake or resume can select a different session. Check the actual
    # recipient immediately before enqueueing, even when it is already live.
    with :ok <- authorize(id, from),
         :ok <- managed_delivery(id, from) do
      case Runtime.send_peer(id, text, from,
             message_id: message_id,
             report_delivery: true,
             before_dispatch: before_dispatch
           ) do
        {:ok, _started_or_queued} -> :ok
        {:error, {:timeout, pid}} -> {:error, {:timeout, {id, pid}}}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp managed_delivery(id, %{via: via}) when scheduled_wake?(via) do
    Impact.session(id)
  end

  defp managed_delivery(_, _), do: :ok

  defp authorize(id, from) when is_binary(id) do
    if from[:watch_domain] == :personal or from[:watch_kind] == :interval,
      do: authorize(Repo.get(Session, id), from),
      else: :ok
  end

  defp authorize(nil, _from), do: {:error, :gone}

  defp authorize(%Session{} = row, from) do
    with :ok <- check_domain(row, from) do
      if from[:watch_kind] == :interval do
        case Ontic.Usage.constrained_window(row.harness, row.profile) do
          nil ->
            :ok

          window ->
            Logger.warning(
              "Watch delivery held for exhausted quota: session=#{row.id} " <>
                "harness=#{row.harness} profile=#{row.profile} " <>
                "window=#{window[:window]} used=#{window[:used]}% state=#{window[:state]}"
            )

            {:error, :quota_hold}
        end
      else
        :ok
      end
    end
  end

  defp check_domain(row, from) do
    if from[:watch_domain] == :personal and
         not Domains.allowed?(:personal, {row.harness, row.profile}),
       do: {:error, :domain_revoked},
       else: :ok
  end

  defp open_allowed(nil, target, from), do: open_fresh(target, from)

  defp open_allowed(%Session{status: :ended} = row, {:worker, _} = target, from) do
    # Workers cannot start a fresh replacement; keep the domain check on the worker's profile.
    with :ok <- check_domain(row, from), do: open(row, target, from)
  end

  defp open_allowed(%Session{status: :ended} = row, target, from) do
    # Only resume an ended chat/thread session when its harness, profile and agent
    # still match the target's current effective picks, its domain is still allowed,
    # and its end_reason is resumable. Otherwise open fresh on the current picks
    # so watches never get trapped on a switched, revoked, or exhausted old profile.
    if resumable_target?(row, target, from) do
      open(row, target, from)
    else
      open_fresh(target, from)
    end
  end

  defp open_allowed(row, target, from) do
    with :ok <- authorize(row, from), do: open(row, target, from)
  end

  defp key({:agent, id}), do: {:chat, id}
  defp key({:thread, id}), do: {:thread, id}
  defp key({:worker, ref}), do: {:worker, ref}

  # The live session, else the newest row woken, resumed or replaced.
  defp session(target, from) do
    case live(target) do
      nil -> open_allowed(newest(target), target, from)
      id -> {:ok, id}
    end
  end

  @doc false
  def newest(target),
    do:
      Repo.one(
        from s in rows(target), order_by: [desc: s.inserted_at, desc: s.updated_at], limit: 1
      )

  defp rows({:agent, id}),
    do: from(s in Session, where: s.kind == :chat and s.agent_id == ^id and is_nil(s.thread_id))

  defp rows({:thread, id}), do: from(s in Session, where: s.thread_id == ^id)

  defp rows({:worker, ref}),
    do: from(s in Session, where: s.kind == :worker and s.ticket_ref == ^ref)

  defp open(%Session{status: status} = row, target, from) when status in [:idle, :starting] do
    case Runtime.wake_for_message(row) do
      :unchanged -> verify_live_or_held(row, target, from)
      {:ok, id} -> {:ok, id}
      {:error, reason} -> {:error, reason}
    end
  end

  # A running or waiting row with no process is only queueable while Recovery
  # is still running or ShipReceipt holds the launch key. After Recovery, a
  # process-less non-ended row must never be silently queued into a dead inbox.
  defp open(%Session{status: status} = row, target, from) when status != :ended do
    verify_live_or_held(row, target, from)
  end

  defp open(%Session{} = row, {:worker, _} = target, from) do
    if row.end_reason in @worker_resume_after do
      resume_ended(row, target, from)
    else
      {:error, :not_resumable}
    end
  end

  defp open(%Session{} = row, target, from), do: resume_ended(row, target, from)

  defp resume_ended(%Session{} = row, target, from) do
    case Runtime.resume_for_message(row, check_quota: from[:watch_kind] == :interval) do
      {:error, :quota_hold} = hold ->
        hold

      {:ok, id} ->
        {:ok, id}

      {:error, :live} ->
        case live(target) do
          nil -> {:error, :not_live}
          id -> {:ok, id}
        end

      {:error, reason} ->
        if match?({:worker, _}, target), do: {:error, reason}, else: open_fresh(target, from)
    end
  end

  defp verify_live_or_held(row, target, from) do
    cond do
      id = live(target) ->
        {:ok, id}

      Runtime.whereis(row.id) != nil ->
        {:ok, row.id}

      true ->
        case Repo.get(Session, row.id) do
          %Session{status: :ended} = ended ->
            open_allowed(ended, target, from)

          _still_non_ended ->
            if not recovery_ready?() or Ontic.Ops.ShipReceipt.held?(key(target)) do
              {:ok, row.id}
            else
              Logger.warning(
                "Watches.Deliver refused process-less #{row.status} session #{row.id} " <>
                  "for #{inspect(target)} after Recovery"
              )

              {:error, :not_live}
            end
        end
    end
  end

  defp recovery_ready? do
    case Keyword.fetch(Ontic.Env.get(Watches, []), :recovery_ready) do
      {:ok, ready} -> ready
      :error -> Ontic.Runtime.Recovery.ready?()
    end
  end

  defp resumable_target?(%Session{} = row, target, from) do
    row.end_reason in @resume_after and check_domain(row, from) == :ok and
      same_picks?(row, target)
  end

  defp same_picks?(row, target) do
    case current_picks(target) do
      {:ok, picks} ->
        row.agent_id == picks.agent_id and row.harness == picks.harness and
          row.profile == picks.profile

      {:error, _} ->
        false
    end
  end

  defp current_picks({:thread, id}) do
    with %Thread{agent_id: agent_id} = thread when is_binary(agent_id) <- Repo.get(Thread, id),
         agent when not is_nil(agent) <- Agents.get(agent_id),
         version when not is_nil(version) <- Agents.current_version(agent) do
      {:ok,
       %{
         agent_id: agent_id,
         harness: thread.harness || version.harness,
         profile: thread.profile || version.profile
       }}
    else
      _ -> {:error, :gone}
    end
  end

  defp current_picks({:agent, id}) do
    with agent when not is_nil(agent) <- Agents.get(id),
         version when not is_nil(version) <- Agents.current_version(agent) do
      {:ok, %{agent_id: agent.id, harness: version.harness, profile: version.profile}}
    else
      _ -> {:error, :gone}
    end
  end

  defp current_picks({:worker, _ref}), do: {:error, :not_applicable}

  defp open_fresh(target, from) do
    with :ok <- check_target_domain(target, from) do
      fresh(target, from)
    end
  end

  defp check_target_domain(target, %{watch_domain: :personal}) do
    case current_picks(target) do
      {:ok, %{harness: harness, profile: profile}} ->
        if Domains.allowed?(:personal, {harness, profile}),
          do: :ok,
          else: {:error, :domain_revoked}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp check_target_domain(_target, _from), do: :ok

  defp fresh({:agent, id}, from),
    do: Runtime.start_session(id, kind: :chat, check_quota: from[:watch_kind] == :interval)

  defp fresh({:thread, id}, from) do
    case Repo.get(Thread, id) do
      %Thread{agent_id: agent_id} ->
        Runtime.start_session(agent_id,
          kind: :chat,
          thread_id: id,
          check_quota: from[:watch_kind] == :interval
        )

      nil ->
        {:error, :gone}
    end
  end

  defp fresh({:worker, _ref}, _from), do: {:error, :not_live}
end
