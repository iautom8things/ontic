defmodule Ontic.Workers.Server do
  @moduledoc """
  The Workers process: it follows each live worker session's own events
  (ontic.workers.track_from_own_events) and frees slots for the queue
  (ontic.workers.cap_queues_extra).

    * It subscribes to the topic of every live worker session, at start and
      whenever `watch/2` names a new one, and only those sessions' events
      reach a worker's track, so another session's events never move it.
      `Ontic.Runtime` calls `watch/2` for each worker session it starts,
      whoever asks: `Ontic.Workers`, a hold's relaunch or Recovery.
    * Each event goes through `Ontic.Workers.Track`, and the moves are
      written by `Ontic.Workers.apply_moves/3`. So does the session's
      status turning running, which the session broadcasts at every turn's
      start whatever the harness (Claude and ACP emit no `turn_started`).
      Tool starts also give the worker's Last action, kept here in memory
      and never in a record.
    * When a turn leaves it idle or its session ends, a worker started with `notify: true`
      tells its starter in a task (`Ontic.Workers.notify_starter/2`,
      ontic.workers.notify_starter).
    * When a worker session ends, for any reason, it starts the oldest
      queued workers that fit under the cap (`Ontic.Workers.promote/0`) in
      a task under `Ontic.Workers.Tasks`, so a slow worktree never holds up
      the events.
    * It broadcasts `{:workers, :activity, ticket_ref}` on `"workers:live"`
      when a worker's Last action or session status changes, so /workers
      redraws without polling.

  PM handoff reconciliation runs through Oban (`Ontic.Jobs.PmHandoffSweep`),
  triggered by `reconcile/1`, boot, and `Ontic.Jobs.ReliabilitySweep`.
  This process asks GitHub nothing (ontic.workers.no_github_poller);
  the PR watcher does that, and at boot this process puts each account's
  PR poll back on the queue (`Ontic.PrWatcher.resume/1`).
  A queued worker is a row, so a restart of this process keeps the queue.
  At start it links reserved sessions and returns unreserved starts to the queue
  and promotes. With `after: {supervisor, child_id}` (Recovery, from
  `Ontic.Application`) it does so only once that child has exited, so the
  rows Recovery ends count as free slots.
  """
  use GenServer

  import Ecto.Query, only: [from: 2]

  alias Ontic.{Repo, Runtime, Workers}
  alias Ontic.Agents.Presence
  alias Ontic.Runtime.{Asks, Inbox, Launch, Reaper, Records}
  alias Ontic.Sessions.{Session, Turn}
  alias Ontic.Tools.Tokens
  alias Ontic.Workers.{Mail, Track, Worker}

  @topic "workers:live"
  @reconcile_ended_window_seconds 24 * 3600

  @doc false
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "The topic /workers subscribes to for Last action and session status changes."
  @spec topic() :: String.t()
  def topic, do: @topic

  @spec reconcile(String.t() | nil) :: :ok
  def reconcile(project_id) when is_binary(project_id) do
    if Ontic.Threads.PMPilot.enabled?(project_id) do
      _ = Ontic.Jobs.PmHandoffSweep.enqueue(project_id: project_id)
    end

    :ok
  end

  def reconcile(_), do: :ok

  @doc "Follows worker session `session_id` on `ticket_ref`. A no-op when the process is down."
  @spec watch(String.t(), String.t()) :: :ok
  def watch(session_id, ticket_ref) do
    if Process.whereis(__MODULE__),
      do: GenServer.call(__MODULE__, {:watch, session_id, ticket_ref}),
      else: :ok
  catch
    :exit, _ -> :ok
  end

  @doc "Each live worker's Last action as `{verb, object}`, by ticket; empty when the process is down."
  @spec last_actions() :: %{String.t() => {String.t(), String.t()}}
  def last_actions(refs \\ :all) do
    if Process.whereis(__MODULE__),
      do: GenServer.call(__MODULE__, {:last_actions, refs}),
      else: %{}
  catch
    :exit, _ -> %{}
  end

  @doc "Monitors an in-flight `:starting` launcher task so abnormal exit reclaims its slot."
  @spec track_start(String.t(), pid()) :: :ok
  def track_start(ticket_ref, pid) when is_binary(ticket_ref) and is_pid(pid) do
    if Process.whereis(__MODULE__),
      do: GenServer.cast(__MODULE__, {:track_start, ticket_ref, pid}),
      else: :ok
  end

  @doc "Stops monitoring a `:starting` launcher task once it settles."
  @spec untrack_start(String.t(), pid()) :: :ok
  def untrack_start(ticket_ref, pid) when is_binary(ticket_ref) and is_pid(pid) do
    if Process.whereis(__MODULE__),
      do: GenServer.cast(__MODULE__, {:untrack_start, ticket_ref, pid}),
      else: :ok
  end

  @impl GenServer
  def init(opts) do
    Ontic.Settings.Resolve.subscribe()
    state = %{watched: %{}, calls: %{}, last: %{}, starters: %{}, recovery: nil}
    {:ok, state, {:continue, {:load, opts[:after]}}}
  end

  @impl GenServer
  def handle_continue({:load, after_child}, state) do
    state = rescan(state)

    case running_child(after_child) do
      nil -> {:noreply, boot(state)}
      pid -> {:noreply, %{state | recovery: Process.monitor(pid)}}
    end
  end

  @impl GenServer
  def handle_call({:watch, id, ref}, _from, state), do: {:reply, :ok, follow(state, id, ref)}

  def handle_call({:last_actions, refs}, _from, state) do
    actions = if refs == :all, do: state.last, else: Map.take(state.last, refs)
    {:reply, Map.new(actions, fn {k, {v, o, _}} -> {k, {v, o}} end), state}
  end

  @impl GenServer
  def handle_cast({:track_start, ref, pid}, state) do
    case Map.get(state.starters, ref) do
      {^pid, _mon} ->
        {:noreply, state}

      old ->
        demonitor(old)
        {:noreply, %{state | starters: Map.put(state.starters, ref, {pid, Process.monitor(pid)})}}
    end
  end

  def handle_cast({:untrack_start, ref, pid}, state) do
    case Map.get(state.starters, ref) do
      {^pid, mon} ->
        demonitor({pid, mon})
        {:noreply, %{state | starters: Map.delete(state.starters, ref)}}

      _other ->
        {:noreply, state}
    end
  end

  @impl GenServer
  def handle_info({:workspace_limits, %{"worker_cap" => change}}, state) do
    if is_nil(state.recovery) and change.after.value > change.before.value, do: promote()
    {:noreply, state}
  end

  def handle_info({:session, id, {:event, %{event: {tag, _} = event, at: at}}}, state)
      when tag in [:turn_started, :tool_started, :tool_updated] do
    case state.watched do
      %{^id => worker} -> {:noreply, event(state, id, worker, event, at)}
      _ -> {:noreply, state}
    end
  end

  def handle_info({:session, id, {:worker_idle, seq}}, state) do
    with %{^id => %{ticket_ref: ref}} <- state.watched,
         do: Workers.notify_async(ref, {:idle, id, seq})

    {:noreply, state}
  end

  def handle_info({:session, id, {:status, :ended}}, state) do
    with %{^id => %{ticket_ref: ref}} <- state.watched, do: notify_end(ref, id)
    {:noreply, state |> unfollow(id) |> rescan()}
  end

  def handle_info({:session, id, {:status, status}}, state) do
    case state.watched do
      %{^id => worker} ->
        broadcast(worker.ticket_ref)

        if status == :running,
          do: {:noreply, event(state, id, worker, {:status, :running}, DateTime.utc_now())},
          else: {:noreply, state}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{recovery: ref} = state),
    do: {:noreply, boot(%{state | recovery: nil})}

  def handle_info({:DOWN, monitor, :process, pid, reason}, state) do
    cond do
      match =
          Enum.find(state.watched, fn {_id, worker} -> worker.monitor == {pid, monitor} end) ->
        {id, %{ticket_ref: ref}} = match

        case worker_pid(ref, id) do
          replacement when is_pid(replacement) and replacement != pid ->
            {:noreply, follow(state, id, ref)}

          _gone ->
            handle_watched_down(id, ref, reason)
            {:noreply, unfollow(state, id)}
        end

      starter =
          Enum.find(state.starters, fn {_ref, entry} -> entry == {pid, monitor} end) ->
        {ref, _entry} = starter
        state = %{state | starters: Map.delete(state.starters, ref)}
        Workers.reclaim_stranded_start(ref, reason)
        broadcast(ref)
        promote()
        {:noreply, state}

      true ->
        {:noreply, state}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp handle_watched_down(id, ref, reason) do
    cond do
      shutdown_exit?(reason) ->
        :ok

      reason == :normal ->
        case Repo.get(Session, id) do
          %Session{status: :ended} -> notify_end(ref, id)
          %Session{} -> end_crashed(id, ref)
          nil -> :ok
        end

      true ->
        end_crashed(id, ref)
    end
  end

  defp shutdown_exit?(:shutdown), do: true
  defp shutdown_exit?({:shutdown, _}), do: true
  defp shutdown_exit?(_reason), do: false

  # Workers left starting wait again, every live worker session is
  # followed, missed Recovery end notices are reconciled, and the queue fills
  # the free slots.
  defp boot(state) do
    state = requeue_unbriefed(state)
    requeue_stranded(state)
    state = prune_ended_watched(state)
    state = rescan(state)
    reconcile_ended_notices()
    promote()
    _ = Ontic.PrWatcher.resume()
    if Ontic.Threads.PMPilot.any_enabled?(), do: _ = Ontic.Jobs.PmHandoffSweep.enqueue()
    state
  end

  # The child `id` of `supervisor` while it runs, else nil.
  defp running_child(nil), do: nil

  defp running_child({supervisor, id}) do
    with pid when is_pid(pid) <- GenServer.whereis(supervisor),
         {^id, child, _type, _modules} when is_pid(child) <-
           List.keyfind(Supervisor.which_children(pid), id, 0) do
      child
    else
      _ -> nil
    end
  catch
    :exit, _ -> nil
  end

  defp event(state, id, %{ticket_ref: ref} = worker, event, at) do
    session_calls = Map.get(state.calls, id, %{})
    {session_calls, event} = hydrate_tool_update(id, session_calls, event, worker)
    {calls, moves} = Track.step(session_calls, event, worker)
    Workers.apply_moves(ref, moves, at)

    state = %{state | calls: Map.put(state.calls, id, calls)}

    case Track.last_action(event) do
      nil ->
        state

      {verb, object} ->
        broadcast(ref)
        %{state | last: Map.put(state.last, ref, {verb, object, at})}
    end
  end

  defp hydrate_tool_update(
         id,
         session_calls,
         {:tool_updated, %{call_id: call_id, status: :completed} = info} = event,
         worker
       ) do
    missing? = not Map.has_key?(session_calls, call_id)
    summary = Map.get(info, :summary, "") || ""
    needs_output? = not Regex.match?(~r{https://github\.com/[\w.-]+/[\w.-]+/pull/\d+}, summary)

    # The summary a call starts with is cut, so the whole command is read here too.
    if missing? or needs_output? or Track.cut?(session_calls[call_id]) do
      case Runtime.Session.call_detail(id, call_id) do
        %{name: name} = detail ->
          cmd = extract_command(detail[:input])

          session_calls =
            if missing? and is_binary(name) do
              started = {:tool_started, %{call_id: call_id, name: name, summary: cmd}}
              {seeded, _moves} = Track.step(session_calls, started, worker)
              seeded
            else
              Track.whole(session_calls, call_id, cmd)
            end

          event =
            case detail[:output] do
              output when is_binary(output) and output != "" and needs_output? ->
                {:tool_updated, Map.put(info, :summary, output)}

              _ ->
                event
            end

          {session_calls, event}

        _ ->
          {session_calls, event}
      end
    else
      {session_calls, event}
    end
  end

  defp hydrate_tool_update(_id, session_calls, event, _worker), do: {session_calls, event}

  defp extract_command(%{"command" => cmd}) when is_binary(cmd), do: cmd
  defp extract_command(%{"cmd" => cmd}) when is_binary(cmd), do: cmd
  defp extract_command(_input), do: ""

  # What the track reads of a worker: its ticket and worktree, which hold
  # still for a session's life. A session that ended before the
  # subscription never says so on its topic, so its slot frees here.
  defp follow(state, id, ref, status \\ nil) do
    {worker, status} =
      case state.watched do
        %{^id => worker} ->
          {worker, status || session_status(id)}

        _ ->
          # Subscribe before reading the row to close the rescan race.
          :ok = Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(id))
          worktree = Repo.one(from w in Worker, where: w.ticket_ref == ^ref, select: w.worktree)
          {%{ticket_ref: ref, worktree: worktree, monitor: nil}, session_status(id)}
      end

    state = watch_pid(state, id, worker)

    case status do
      :ended ->
        notify_end(ref, id)
        unfollow(state, id)

      :idle ->
        Workers.notify_async(ref, {:idle, id})
        state

      _ ->
        state
    end
  end

  defp watch_pid(state, id, worker) do
    worker =
      case {worker.monitor, worker_pid(worker.ticket_ref, id)} do
        {{pid, _monitor}, pid} ->
          worker

        {old, pid} when is_pid(pid) ->
          demonitor(old)
          %{worker | monitor: {pid, Process.monitor(pid)}}

        {_old, nil} ->
          worker
      end

    %{state | watched: Map.put(state.watched, id, worker)}
  end

  defp worker_pid(ref, id) do
    case Registry.lookup(Ontic.Runtime.Registry, {:worker, ref}) do
      [{pid, ^id}] -> pid
      _other -> nil
    end
  end

  defp unfollow(state, id) do
    case Map.pop(state.watched, id) do
      {nil, _watched} ->
        state

      {%{ticket_ref: ref, monitor: monitor}, watched} ->
        demonitor(monitor)
        Phoenix.PubSub.unsubscribe(Ontic.PubSub, Runtime.topic(id))
        broadcast(ref)
        promote()

        %{
          state
          | watched: watched,
            calls: Map.delete(state.calls, id),
            last: Map.delete(state.last, ref)
        }
    end
  end

  defp demonitor(nil), do: :ok
  defp demonitor({_pid, monitor}), do: Process.demonitor(monitor, [:flush])

  defp end_crashed(id, ref) do
    case Repo.get(Session, id) do
      %Session{status: status} = row when status != :ended ->
        reap_crashed(row)
        notify_end(ref, id)

      %Session{status: :ended} ->
        # Session may have crashed in finish/1 after committing :ended and
        # before broadcasting {:status, :ended}. notify_end is idempotent.
        notify_end(ref, id)

      nil ->
        :ok
    end
  end

  defp reap_crashed(%Session{id: id} = row) do
    if Code.ensure_loaded?(Runtime) and function_exported?(Runtime, :reap_crashed_session, 2) do
      apply(Runtime, :reap_crashed_session, [id, :crashed])
    else
      Tokens.revoke(id)
      Asks.settle([id])
      Asks.withdraw_messages(id)
      Launch.delete_mcp_config(row)
      Reaper.reap(id, row.cwd)
      Records.end_row!(row, :crashed, DateTime.utc_now())
      Presence.announce(row)

      Phoenix.PubSub.broadcast(
        Ontic.PubSub,
        Runtime.topic(id),
        {:session, id, {:status, :ended}}
      )
    end
  end

  defp session_status(id) do
    Repo.one(from s in Session, where: s.id == ^id, select: s.status)
  end

  # Remove sessions from state.watched that Recovery ended without broadcasting.
  defp prune_ended_watched(state) do
    ids = Map.keys(state.watched)

    if ids == [] do
      state
    else
      ended =
        Repo.all(
          from s in Session,
            where: s.id in ^ids and s.status == :ended,
            select: s.id
        )

      Enum.reduce(ended, state, fn id, acc ->
        case acc.watched do
          %{^id => %{ticket_ref: ref}} ->
            notify_end(ref, id)
            unfollow(acc, id)

          _ ->
            acc
        end
      end)
    end
  end

  # Reconcile notify_starter workers whose latest session ended (e.g. during
  # Recovery on boot) without ever recording a workers.notify inbox receipt.
  defp reconcile_ended_notices do
    cutoff = DateTime.add(DateTime.utc_now(), -@reconcile_ended_window_seconds, :second)

    notified =
      from r in Inbox.Row,
        where: r.sender_session_id == parent_as(:session).id and r.via == "workers.notify"

    missed =
      Repo.all(
        from w in Worker,
          join: s in Session,
          as: :session,
          on: s.id == w.session_id,
          where:
            w.notify_starter == true and not is_nil(w.started_by_session_id) and
              is_nil(w.stopped_at) and s.status == :ended and
              (is_nil(s.ended_at) or s.ended_at >= ^cutoff) and
              not exists(notified),
          select: {w.ticket_ref, s.id, s.end_reason}
      )

    Enum.each(missed, fn {ref, id, reason} ->
      Workers.notify_async(ref, {:ended, id, reason})
    end)
  end

  # Every live worker session in the record is followed, for those that
  # started while this process was down.
  defp rescan(state) do
    Repo.all(
      from s in Session,
        where: s.kind == :worker and s.status != :ended and not is_nil(s.ticket_ref),
        select: {s.id, s.ticket_ref, s.status}
    )
    |> Enum.reduce(state, fn {id, ref, status}, state -> follow(state, id, ref, status) end)
  end

  defp recovered(w) do
    row = w.pm_instruction_id && Repo.get(Workers.Commitment, w.pm_instruction_id)
    session = row && row.dispatch_session_id && Repo.get(Session, row.dispatch_session_id)

    cond do
      is_nil(session) ->
        [status: :queued, queued_at: w.updated_at]

      session.status == :ended and session.last_seq == 0 ->
        [status: :failed, error: "The reserved worker could not recover.", session_id: session.id]

      true ->
        [
          status: :started,
          session_id: session.id,
          session_ids: Enum.uniq(w.session_ids ++ [session.id]),
          started_at: row.dispatched_at,
          stage: w.stage || :started
        ]
    end
  end

  # A worker that held a slot while it started, when its launcher process went
  # down, links any reserved PM session or waits again at the front of the queue
  # under the workers advisory lock. Never touch rows whose launcher is still
  # alive in Registry or state.starters, or unreserved rows with a live session.
  defp requeue_stranded(state) do
    if Repo.exists?(from w in Worker, where: w.status == :starting) do
      _ =
        Ontic.Ledger.transact(
          {:system, :workers},
          "Workers left starting wait again",
          fn _change ->
            Repo.advisory_lock!("ontic_workers")

            updates =
              Repo.all(from w in Worker, where: w.status == :starting)
              |> Enum.reduce([], fn w, acc ->
                if starter_alive?(w.ticket_ref, state) do
                  acc
                else
                  changes = recovered(w)

                  if changes[:status] == :queued and Runtime.live?({:worker, w.ticket_ref}) do
                    acc
                  else
                    [{w, changes} | acc]
                  end
                end
              end)

            if updates == [] do
              {:error, :none}
            else
              Enum.each(updates, fn {w, changes} ->
                w
                |> Ecto.Changeset.change(changes)
                |> Repo.update!()
              end)

              {:ok, length(updates)}
            end
          end
        )
    end
  end

  # Ontic stopped after the session opened and before its first message was
  # stored. That session never worked, so it ends and the worker starts again
  # with its brief, whose file goes only once the message is stored. A session
  # that continues an earlier one had its brief there.
  defp requeue_unbriefed(state) do
    cutoff = DateTime.add(DateTime.utc_now(), -@reconcile_ended_window_seconds, :second)
    turns = from t in Turn, where: t.session_id == parent_as(:session).id
    inbox = from r in Inbox.Row, where: r.session_id == parent_as(:session).id

    from(w in Worker,
      join: s in Session,
      as: :session,
      on:
        s.kind == :worker and
          ((w.status == :started and s.id == w.session_id) or
             (w.status == :starting and s.ticket_ref == w.ticket_ref and s.status != :ended)),
      where: is_nil(w.stopped_at) and is_nil(w.pm_instruction_id),
      where:
        s.status != :ended or
          (s.end_reason == :idle and s.ended_at >= ^cutoff),
      where: not exists(turns) and not exists(inbox),
      select: {w, s}
    )
    |> Repo.all()
    |> Enum.reject(fn {w, s} ->
      s.parent_session_id in w.session_ids or starter_alive?(w.ticket_ref, state) or
        Runtime.whereis(s.id) != nil
    end)
    |> Enum.reduce(state, fn {w, s}, state ->
      {:ok, _} =
        Ontic.Ledger.transact(
          {:system, :workers},
          "#{w.ticket_ref} waits to start again with its brief",
          fn _change ->
            Repo.advisory_lock!("ontic_workers")
            if s.status != :ended, do: Records.end_row!(s, :host_restarted, DateTime.utc_now())

            {:ok,
             w
             |> Ecto.Changeset.change(status: :queued, queued_at: w.updated_at, session_id: nil)
             |> Repo.update!()}
          end
        )

      unfollow(state, s.id)
    end)
  end

  defp starter_alive?(ref, state) do
    tracked? =
      case Map.get(state.starters, ref) do
        {pid, _mon} -> Process.alive?(pid)
        nil -> false
      end

    tracked? or Workers.starter_live?(ref)
  end

  defp notify_end(ref, id) do
    session = Repo.get(Session, id)
    Workers.notify_async(ref, {:ended, id, session && session.end_reason})

    if session && Process.whereis(Ontic.Workers.Tasks),
      do: Task.Supervisor.start_child(Ontic.Workers.Tasks, fn -> Mail.ended(ref, session) end)
  end

  # Never in this process: a start calls watch/2 here.
  defp promote do
    if Process.whereis(Ontic.Workers.Tasks),
      do: Task.Supervisor.start_child(Ontic.Workers.Tasks, &Workers.promote/0),
      else: Task.start(&Workers.promote/0)
  end

  defp broadcast(ref),
    do: Phoenix.PubSub.broadcast(Ontic.PubSub, @topic, {:workers, :activity, ref})
end
