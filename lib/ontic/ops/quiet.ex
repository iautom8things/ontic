defmodule Ontic.Ops.Quiet do
  @moduledoc """
  What a restart would cut off right now (ontic.deploy.req.ship_waits_for_quiet).
  bin/ontic-ship reads it from GET /ops/quiet and waits until nothing is
  busy before it hands the restart to launchd.

  Busy means one of:

    * a chat or worker session whose process is live with a turn running,
      Working by `Ontic.Agents.Presence.by_turn/1`, a live chat still
      `:starting` (when not draining), or a live chat/worker with undelivered
      `session_inbox` rows queued for dispatch (when not draining). A session
      waiting on the owner does not count: its hold outlives the restart.
    * an idle chat, worker or helper session whose program still runs a
      subagent or a workflow, which a restart would kill. Its newest one
      counts for 30 minutes from its start, so one that never reports its end
      cannot hold an update back for good. A command, monitor, loop or
      timer it left running does not count, since a server may run for days.
    * a worker record in `status: :starting` (actively provisioning its
      worktree or launching).
    * a helper that owes its answer or is working on a follow-up. A pending
      council seat counts even after its process exits. One that only waits,
      for its place in line or for an agent it started, does not count
      (`Ontic.Helpers.only_waits?/1`). It waits again after the restart.
    * an in-flight `Ontic.Workers.Tasks` child (worker notifications or
      promotions).
    * a reply that is read for what it leaves to the owner (`Ontic.Attention.LeftWaiting`),
      for about 30 seconds at most. A restart would lose it.
    * an executing critical Oban job (`WatchTick`, `WorktreeCreate`,
      `ScheduleTick`, `PrWatchPoll`, `WorkerNotify`, `HelperDeliver`,
      `CommandTick`, `CommandTell`, `Holds.Notify`). The command of a routine
      does not count, since it runs on through a restart.
    * an acceptance run (`Ontic.Evals.running?/0`), reported on its own as
      `acceptance_running` because `bin/ontic-ship --force` ships through one.

  Extractor and eval sessions are left out: backfill picks up after a
  restart, and an acceptance run's sessions count through
  `acceptance_running`. `:except` names a session that never counts, the
  one the ship runs from, so a worker that ships never waits on its own turn.

  It only reads.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Evals, Helpers, Repo, Runtime}
  alias Ontic.Agents.Presence
  alias Ontic.Fleet.Copies.Preparing
  alias Ontic.Runtime.Inbox
  alias Ontic.Sessions.Session
  alias Ontic.Workers.Worker

  @subagent_minutes 30

  @critical_jobs [
    "Ontic.Jobs.WatchTick",
    "Ontic.Jobs.WorktreeCreate",
    "Ontic.Jobs.ScheduleTick",
    "Ontic.Jobs.PrWatchPoll",
    "Ontic.Jobs.WorkerNotify",
    "Ontic.Jobs.HelperDeliver",
    "Ontic.Jobs.GuestAnswer",
    "Ontic.Jobs.CommandTick",
    "Ontic.Jobs.CommandTell",
    "Ontic.Holds.Notify"
  ]

  # Register before inspecting the launcher’s atomic marker. Once the marker
  # exists, a quiet check sees either the admission or its committed session.
  # Before an update an answer of the owner waits too. While a machine is prepared for its end it
  # does not, since a turn that runs may need it: pass `&updating?/0` for that.
  def admit(fun, deferred, waits? \\ &draining?/0) do
    key = Ontic.Env.test_topic("turn-admission")
    ref = make_ref()
    {:ok, _} = Registry.register(__MODULE__, key, ref)

    try do
      if waits?.(), do: deferred.(), else: fun.()
    after
      Registry.unregister_match(__MODULE__, key, ref)
    end
  end

  def drain_file, do: Path.join(Ontic.Paths.state_dir(), "update-drain-#{System.pid()}")

  def deploy_drain_file(deploy_id) when is_binary(deploy_id),
    do: Path.join(Ontic.Paths.state_dir(), "update-drain-deploy-#{deploy_id}")

  @doc """
  Whether nothing new may start: Ontic waits to restart for an update, or the owner prepares
  this temporary machine for its end (`Ontic.Fleet.Copies.Preparing`).
  """
  @spec draining?() :: boolean()
  def draining?, do: updating?() or Preparing.on?()

  @doc "When what waits now goes on, for the end of a sentence."
  @spec resumes() :: String.t()
  def resumes do
    if not updating?() and Preparing.on?(),
      do: "when preparing for teardown stops",
      else: "after the update"
  end

  @doc "Whether Ontic waits to restart for an update."
  @spec updating?() :: boolean()
  def updating? do
    case File.stat(drain_file()) do
      {:ok, _} -> true
      {:error, :enoent} -> deploy_draining?()
      _ -> true
    end
  end

  defp deploy_draining? do
    case File.ls(Ontic.Paths.state_dir()) do
      {:ok, entries} ->
        Enum.any?(entries, &String.starts_with?(&1, "update-drain-deploy-"))

      _ ->
        false
    end
  end

  @type report :: %{
          quiet: boolean(),
          waiting_on: [String.t()],
          agents: non_neg_integer(),
          acceptance_running: boolean()
        }

  @doc """
  Report counts only. The ship copies these words into the caller's receipt.
  `agents` counts the sessions, helpers and starting workers among them.
  """
  @spec report(keyword()) :: report()
  def report(opts \\ []) do
    draining = draining?()
    except = Keyword.get(opts, :except)

    admitting =
      draining and Registry.lookup(__MODULE__, Ontic.Env.test_topic("turn-admission")) != []

    live = candidates(except)
    waiting_inbox = if draining, do: MapSet.new(), else: waiting_inbox_session_ids(live)

    busy_session_rows =
      Enum.filter(live, fn s ->
        s.kind in [:chat, :worker] and
          (working?(s) or
             (not draining and s.kind == :chat and s.status == :starting) or
             MapSet.member?(waiting_inbox, s.id))
      end)

    busy_sessions = length(busy_session_rows)

    busy_helpers =
      Enum.count(live, fn s ->
        s.kind == :helper and (working?(s) or Helpers.owed?(s)) and
          not Helpers.only_waits?(s)
      end)

    excluded_worker_sessions =
      busy_session_rows
      |> MapSet.new(& &1.id)
      |> then(fn set -> if except, do: MapSet.put(set, except), else: set end)

    starting_workers_count = starting_workers_count(excluded_worker_sessions)

    worker_tasks_count =
      tasks_count(Keyword.get(opts, :worker_tasks, Ontic.Workers.Tasks)) +
        tasks_count(Ontic.Env.get(:reply_tasks, Ontic.Attention.Tasks))

    executing_jobs_count = executing_critical_jobs_count()

    busy_sessions = busy_sessions + if(admitting, do: 1, else: 0)

    waiting_on =
      sessions(busy_sessions) ++
        helpers(busy_helpers) ++
        starting_workers(starting_workers_count) ++
        background_tasks(worker_tasks_count) ++
        background_jobs(executing_jobs_count)

    acceptance = Evals.running?()

    %{
      quiet: waiting_on == [] and not acceptance,
      waiting_on: waiting_on,
      agents: busy_sessions + busy_helpers + starting_workers_count,
      acceptance_running: acceptance
    }
  end

  defp working?(session),
    do: Presence.by_turn(session) == :working or subagent_runs?(session)

  # Counted as its session, in the same words: the updaters stop waiting for
  # sessions after a while, and for nothing else.
  defp subagent_runs?(%Session{status: :idle, id: id}) do
    case Presence.subagent_since(id) do
      nil -> false
      since -> DateTime.diff(DateTime.utc_now(), since, :minute) < @subagent_minutes
    end
  end

  defp subagent_runs?(_session), do: false

  defp candidates(except) do
    Repo.all(
      from s in Session,
        where:
          (s.status != :ended and s.kind in [:chat, :worker, :helper]) or
            s.council_outcome == :running
    )
    |> Enum.filter(fn s ->
      s.id != except and (s.council_outcome == :running or Runtime.whereis(s.id) != nil)
    end)
  end

  # Only live sessions registered under their logical Runtime key (real Session
  # processes) or still `:starting` count undelivered inbox rows as pending
  # dispatch; during drain, Session intentionally defers inbox dispatch until
  # after the restart.
  defp waiting_inbox_session_ids(live) do
    ids =
      live
      |> Enum.filter(fn s ->
        s.kind in [:chat, :worker] and
          s.status in [:starting, :idle] and
          (s.status == :starting or registered_logical?(s))
      end)
      |> Enum.map(& &1.id)

    if ids == [] do
      MapSet.new()
    else
      Repo.all(
        from r in Inbox.Row,
          where: r.session_id in ^ids and is_nil(r.delivered_at) and not is_nil(r.text),
          distinct: true,
          select: r.session_id
      )
      |> MapSet.new()
    end
  end

  defp registered_logical?(%Session{id: id, kind: :worker, ticket_ref: ref})
       when is_binary(ref),
       do: Runtime.lookup({:worker, ref}) == id

  defp registered_logical?(%Session{id: id, kind: :chat, thread_id: tid})
       when is_binary(tid),
       do: Runtime.lookup({:thread, tid}) == id

  defp registered_logical?(%Session{id: id, kind: :chat, agent_id: aid})
       when is_binary(aid),
       do: Runtime.lookup({:chat, aid}) == id

  defp registered_logical?(_), do: false

  defp starting_workers_count(excluded_session_ids) do
    Repo.all(from w in Worker, where: w.status == :starting, select: w.session_id)
    |> Enum.count(fn sid -> is_nil(sid) or not MapSet.member?(excluded_session_ids, sid) end)
  end

  defp tasks_count(supervisor) do
    pid =
      cond do
        is_pid(supervisor) -> if Process.alive?(supervisor), do: supervisor
        is_atom(supervisor) -> Process.whereis(supervisor)
        true -> nil
      end

    case pid do
      nil ->
        0

      sup ->
        try do
          length(Task.Supervisor.children(sup))
        catch
          :exit, _ -> 0
        end
    end
  end

  defp executing_critical_jobs_count do
    Repo.one(
      from j in Oban.Job,
        where: j.worker in ^@critical_jobs and j.state == "executing",
        select: count(j.id)
    ) || 0
  end

  defp sessions(0), do: []
  defp sessions(1), do: ["1 session still busy"]
  defp sessions(n), do: ["#{n} sessions still busy"]

  defp helpers(0), do: []
  defp helpers(1), do: ["1 helper running"]
  defp helpers(n), do: ["#{n} helpers running"]

  defp starting_workers(0), do: []
  defp starting_workers(1), do: ["1 worker starting"]
  defp starting_workers(n), do: ["#{n} workers starting"]

  defp background_tasks(0), do: []
  defp background_tasks(1), do: ["1 background task running"]
  defp background_tasks(n), do: ["#{n} background tasks running"]

  defp background_jobs(0), do: []
  defp background_jobs(1), do: ["1 background job running"]
  defp background_jobs(n), do: ["#{n} background jobs running"]
end
