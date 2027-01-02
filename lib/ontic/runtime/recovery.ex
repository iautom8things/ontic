defmodule Ontic.Runtime.Recovery do
  @moduledoc """
  What happens to sessions that were live when the app stopped
  (ontic.runtime.session.req.recovery). `Ontic.Application` runs it once
  at boot over live sessions and ended council seats awaiting delivery.

  `run/2` takes those rows and a launcher. First, for every row, before
  any relaunch:

    * it settles the row's open asks with a receipt, so none of the held
      calls runs;
    * it revokes the old bearer, deletes the Claude MCP config file the row
      left in its cwd, and runs `Ontic.Runtime.Reaper`, so nothing the dead
      BEAM's harness left behind survives (the harness group itself died
      with the BEAM through `:kill_group`). Every row is reaped before any
      row relaunches, so one row's reaper never kills what another row's
      relaunch just started in a shared cwd.

  Then, for each row:

    * a chat or worker session stopped mid-turn on a harness that resumes by
      id gets the continue line ("Ontic restarted during your last turn.
      Continue where you left off.") in its inbox and goes to the launcher,
      which relaunches it through `Ontic.Runtime.start_session/2`;
    * when that is refused, or its harness cannot resume, the session ends as
      host_restarted and a new one starts in the same thread or on the same
      ticket, with the handoff and the continue line. When that is refused
      too, as on a profile that is off, `Ontic.Runtime.Recovery.Report` keeps
      the reason for the thread and tells the owner;
    * every extractor, eval and `/btw` side chat session ends as
      host_restarted and is not launched: the extractor's or eval's job runs
      again, and a side chat lived only while its drawer was open;
    * a helper settled after the boot snapshot stays ended. A helper
      that had answered recovers as a chat session does.
      A completed single helper with no pending prompt reports its stored
      outcome without relaunching. A completed council turn settles before
      any active follow-up resumes
      without a council watcher;
      one that still needs to run for an answer (`Ontic.Helpers.owed?/1`)
      relaunches when its harness resumes by id, with the continue line
      when it stopped mid-turn, and its watcher and its caller's work item
      come back first (`Ontic.Helpers.watch/1`), so the watcher hears the
      resumed turn from its first word;
      one that cannot resume ends as host_restarted and its caller reads
      "<label> ended without an answer: Ontic restarted."
      (`Ontic.Helpers.restarted/1`);
    * a session that was idle stays live in the record and launches
      nothing, unless its idle minutes ran out, and then it ends as idle.

  Last, `boot/1` hands the backfill jobs the stopped node left executing
  to `Ontic.Backfill.Reconcile.boot/1`, which makes them available again
  at once with their attempt given back, after the extractor sessions
  they drove have ended, and fails any open chunk left with no job
  (ontic.backfill.interrupted_chunk_runs_once,
  ontic.backfill.chunk_without_job_fails). Then
  `Ontic.Watches.Reconcile.boot/1` expires overdue watches, requeues the
  watch ticks the stopped node left executing, gives every active watch a
  job and lets ticks run (ontic.runtime.session.req.watch_wake), and
  `Ontic.Schedules.Reconcile.boot/1` puts each of the owner's routines back
  on its tick, running a slot missed by two hours or less once
  (ontic.schedules.req.boot). After it `Ontic.CommandRoutines.Reconcile.boot/1`
  follows the commands that ran on without Ontic
  (ontic.command_routines.req.boot).
  """
  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ontic.{Context, Domains, Harness, Helpers, Repo, Runtime}
  alias Ontic.Mcpd.Poller
  alias Ontic.Ops.{Health, ShipReceipt}
  alias Ontic.Projects.Project
  alias Ontic.Runtime.{Asks, Inbox, Launch, Reaper, Records}
  alias Ontic.Runtime.Recovery.{Background, Report}
  alias Ontic.Runtime.Session.Core
  alias Ontic.Sessions.Session
  alias Ontic.Tools.Tokens

  @continue "Ontic restarted during your last turn. Continue where you left off."
  @boot_retries 5
  @boot_backoff_ms 200
  # No start waits longer than this for the facts, but for the one read that is under way.
  @facts_ms 10_000
  # A cleanup that hangs must not keep every agent asleep.
  @cleanup_ms 60_000

  @doc false
  def child_spec(_arg) do
    %{id: __MODULE__, start: {Task, :start_link, [&recover_boot/0]}, restart: :transient}
  end

  defp recover_boot(attempt \\ 1) do
    :persistent_term.erase({__MODULE__, :cleaned})
    :persistent_term.put({__MODULE__, :at_work}, self())
    boot()
    :persistent_term.put({__MODULE__, :ready}, Ontic.Application.boot_id())
  rescue
    error ->
      if attempt < @boot_retries do
        delay = @boot_backoff_ms * Bitwise.bsl(1, attempt - 1)

        Logger.error(
          "Recovery boot attempt #{attempt}/#{@boot_retries} failed (#{Exception.message(error)}); retrying in #{delay}ms"
        )

        receive do
        after
          delay -> recover_boot(attempt + 1)
        end
      else
        reraise error, __STACKTRACE__
      end
  catch
    kind, reason ->
      if attempt < @boot_retries do
        delay = @boot_backoff_ms * Bitwise.bsl(1, attempt - 1)

        Logger.error(
          "Recovery boot attempt #{attempt}/#{@boot_retries} caught #{kind}: #{inspect(reason)}; retrying in #{delay}ms"
        )

        receive do
        after
          delay -> recover_boot(attempt + 1)
        end
      else
        :erlang.raise(kind, reason, __STACKTRACE__)
      end
  end

  @doc "Whether Recovery finished successfully for this application boot."
  def ready? do
    case Ontic.Env.get(__MODULE__, [])[:ready] do
      val when is_boolean(val) -> val
      _ -> :persistent_term.get({__MODULE__, :ready}, nil) == Ontic.Application.boot_id()
    end
  end

  @doc """
  Whether Recovery still works, or is about to, in a process other than this one. Who can
  send its news again later waits for the end of it. It is over as soon as Recovery exits,
  also when it failed. Starts themselves wait for less (`await_cleanup/0`).
  """
  @spec running?() :: boolean()
  def running? do
    case Ontic.Env.get(__MODULE__, [])[:running] do
      val when is_boolean(val) -> val
      _ -> at_work?(:persistent_term.get({__MODULE__, :at_work}, nil))
    end
  end

  defp at_work?(pid) when is_pid(pid), do: pid != self() and Process.alive?(pid)
  defp at_work?(coming), do: coming == :coming

  @doc """
  Waits while Recovery of this boot has yet to end what the stopped app left. A session that
  starts before that is taken for a leftover and is ended with the message that woke it. So
  `Ontic.Runtime` calls this before each start and each launch lock. Recovery and the tasks it
  starts never wait. The wait ends with the cleanup, when Recovery exits, or after a minute.
  """
  @spec await_cleanup() :: :ok
  def await_cleanup do
    if cleaning?() do
      Logger.info("A start waits for the cleanup after the restart. Asked by #{asked_by()}")
      await_cleanup(System.monotonic_time(:millisecond) + @cleanup_ms)
    else
      :ok
    end
  end

  defp await_cleanup(until) do
    cond do
      not cleaning?() ->
        :ok

      System.monotonic_time(:millisecond) >= until ->
        Logger.warning("The cleanup after the restart takes too long. A start goes on without it")

      true ->
        Process.sleep(50)
        await_cleanup(until)
    end
  end

  defp cleaning? do
    pid = :persistent_term.get({__MODULE__, :at_work}, nil)

    at_work?(pid) and :persistent_term.get({__MODULE__, :cleaned}, nil) != pid and
      pid not in Process.get(:"$callers", [])
  end

  # The functions of Ontic that led here, for the log: they name what woke a session.
  defp asked_by do
    {:current_stacktrace, stack} = Process.info(self(), :current_stacktrace)

    for {module, fun, arity, _where} <- stack,
        module not in [__MODULE__, Runtime],
        String.starts_with?(inspect(module), "Ontic"),
        uniq: true do
      Exception.format_mfa(module, fun, arity)
    end
    |> Enum.join(", ")
  end

  defp cleaned do
    if :persistent_term.get({__MODULE__, :at_work}, nil) == self(),
      do: :persistent_term.put({__MODULE__, :cleaned}, self())
  end

  @doc "`Ontic.Application` says so before it starts what can bring news."
  @spec coming() :: :ok
  def coming, do: :persistent_term.put({__MODULE__, :at_work}, :coming)

  @doc "The continue line a resumed session gets in its inbox."
  @spec continue_line() :: String.t()
  def continue_line, do: @continue

  @doc "`text`, then how often Ontic restarted in the last hour, so an agent can tell a storm."
  @spec with_restarts(String.t()) :: String.t()
  def with_restarts(text) do
    text = Regex.replace(~r/ Ontic restarted (once|\d+ times) in the last hour\.\z/, text, "")

    case Health.starts_last_hour() do
      0 -> text
      1 -> text <> " Ontic restarted once in the last hour."
      n -> text <> " Ontic restarted #{n} times in the last hour."
    end
  end

  @doc """
  Recovers every session row that has not ended, relaunching through
  `start_session/2`, then requeues the backfill jobs the stopped node
  left executing (`Ontic.Backfill.Reconcile.boot/1`, which takes
  `opts`).
  """
  @spec boot(keyword()) :: [{String.t(), atom()}]
  def boot(opts \\ []) do
    {launcher, opts} = Keyword.pop(opts, :launcher, &launch/1)
    reconcile_opts = Keyword.take(opts, [:before])

    run_phase(:poller_before_recovery, fn -> Poller.before_recovery() end)
    run_phase(:withdraw_messages, fn -> Asks.withdraw_messages(:boot) end)
    run_phase(:withdraw_superseded_ship_holds, fn -> Asks.withdraw_superseded_ship_holds() end)

    rows =
      Repo.all(
        from s in Session,
          where: s.status != :ended or s.council_outcome == :running,
          order_by: [asc: s.inserted_at]
      )

    # Ended seats need delivery only. Never reap their old workdirs again.
    {ended, live} = Enum.split_with(rows, &Session.ended?/1)
    run_phase(:report, fn -> live |> Enum.filter(&worked?/1) |> Report.begin() end)
    run_phase(:read_facts, fn -> read_facts(live) end)
    recovered = run(live, launcher, isolate?: true)

    settled =
      for row <- ended,
          do:
            {row.id,
             run_phase(
               {:settle_completed, row.id},
               fn -> Helpers.settle_completed(row) end,
               :error
             )}

    answers =
      run_phase(:recover_settled_answers, fn -> Helpers.recover_settled_answers() end, [])

    run_phase(:backfill_reconcile, fn -> Ontic.Backfill.Reconcile.boot(opts) end)
    run_optional_reconcile(Ontic.Jobs.WorktreeCreate, :reconcile_boot, reconcile_opts)
    run_optional_reconcile(Ontic.Jobs.SnoozeWake, :reconcile_boot, reconcile_opts)
    run_optional_reconcile(Ontic.Jobs.DecisionAnswer, :reconcile_boot, reconcile_opts)
    run_optional_reconcile(Ontic.PrWatcher, :reconcile_boot, reconcile_opts)
    run_phase(:schedules_reconcile, fn -> Ontic.Schedules.Reconcile.boot(reconcile_opts) end)
    run_phase(:evals, &Ontic.Evals.Experiments.boot/0)
    run_phase(:command_routines, fn -> Ontic.CommandRoutines.Reconcile.boot(reconcile_opts) end)
    # Run Watches.Reconcile.boot last so Watches.ready? flips true only after
    # schedules, commands, PR watcher, snooze wakes and worktree creates have reconciled.
    run_phase(:watches_reconcile, fn -> Ontic.Watches.Reconcile.boot(reconcile_opts) end)
    run_phase(:poller_mark_dirty, fn -> Poller.mark_sessions_dirty() end)
    recovered ++ settled ++ answers
  end

  # Each agent that goes on reads the facts of its project for its first turn. After a restart
  # those pages are on the disk alone, and all agents together keep the disk busy for many
  # seconds. So Ontic reads them once before the first one starts.
  defp read_facts(rows) do
    until = System.monotonic_time(:millisecond) + @facts_ms
    now = DateTime.utc_now()

    places = for %{project_id: "" <> id} = row <- rows, uniq: true, do: {id, Domains.reads(row)}

    for {id, domain} <- places,
        System.monotonic_time(:millisecond) < until,
        project = Repo.get(Project, id),
        do: Context.claims(project, domain, now)

    :ok
  end

  defp run_phase(name, fun, default \\ :ok) do
    fun.()
  rescue
    error ->
      if error.__struct__ == :"Elixir.ExUnit.AssertionError",
        do: reraise(error, __STACKTRACE__)

      Logger.error("Recovery phase #{inspect(name)} failed: #{Exception.message(error)}")
      default
  catch
    kind, reason ->
      Logger.error("Recovery phase #{inspect(name)} caught #{kind}: #{inspect(reason)}")
      default
  end

  defp run_optional_reconcile(mod, fun, opts) do
    if Code.ensure_loaded?(mod) and function_exported?(mod, fun, 1) do
      run_phase({mod, fun}, fn -> apply(mod, fun, [opts]) end)
    end
  end

  @doc """
  Recovers `rows`. `launcher` takes a row and relaunches it, answering
  `{:ok, id}` or `{:error, reason}`. Options: `:now`, `:idle_ms`, and
  `:ship_opts` (forwarded to `Ontic.Ops.ShipReceipt`).
  Returns each row's id with what happened: `:resumed`, `:awaiting_deploy`,
  `:live`, `:ended`, `:archived`, `:finished`, `:host_restarted` or `:idle`.
  """
  @spec run([Session.t()], (Session.t() -> {:ok, String.t()} | {:error, term()}), keyword()) ::
          [{String.t(), atom()}]
  def run(rows, launcher, opts \\ []) do
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    idle_ms = Keyword.get_lazy(opts, :idle_ms, &idle_ms/0)
    ship_opts = Keyword.get(opts, :ship_opts, [])
    isolate? = Keyword.get(opts, :isolate?, false)

    try do
      # Archived chats settle asks and revoke tokens in their end transaction.
      finished =
        for %Session{kind: :chat, thread_id: id} = row <- rows,
            is_binary(id),
            result = with_recoverable_chat(row, now, fn _ -> nil end),
            into: %{},
            do: {row.id, result}

      # A session with a process here was not left behind: an earlier try of this boot, or a
      # message after that one failed, started it.
      left = Enum.filter(rows, &is_nil(Runtime.whereis(&1.id)))
      remaining = Enum.reject(left, &Map.has_key?(finished, &1.id))
      Asks.settle(Enum.map(remaining, & &1.id))
      Enum.each(remaining, &Tokens.revoke(&1.id))
      Enum.each(left, &Launch.delete_mcp_config/1)
      Reaper.reap_all(left)
      cleaned()

      for row <- rows do
        outcome =
          finished[row.id] ||
            if isolate? do
              run_phase(
                {:recover, row.id},
                fn -> recover(row, launcher, now, idle_ms, ship_opts) end,
                :error
              )
            else
              recover(row, launcher, now, idle_ms, ship_opts)
            end

        if outcome == :error, do: run_phase({:stop, row.id}, fn -> stop(row, now) end)
        {row.id, outcome}
      end
    after
      ShipReceipt.clear_unclaimed_pre_holds()
    end
  end

  defp recover(%Session{kind: kind} = row, _launcher, now, _idle_ms, _ship_opts)
       when kind in [:extractor, :eval, :side_chat],
       do: finish(row, :host_restarted, now)

  defp recover(%Session{kind: :helper} = row, launcher, now, idle_ms, _ship_opts) do
    Runtime.with_launch_lock({:session, row.id}, fn ->
      current = Repo.reload!(row)

      if Session.ended?(current),
        do: :ended,
        else: recover_helper(current, launcher, now, idle_ms)
    end)
  end

  defp recover(%Session{kind: :chat, thread_id: id} = row, launcher, now, idle_ms, ship_opts)
       when is_binary(id) do
    with_recoverable_chat(row, now, &recover_live(&1, launcher, now, idle_ms, ship_opts))
  end

  # A message can wake it since the cleanup, so look again under the lock that a wake takes.
  defp recover(row, launcher, now, idle_ms, ship_opts) do
    key = if row.kind == :worker, do: {:worker, row.ticket_ref}, else: {:chat, row.agent_id}

    Runtime.with_launch_lock(key, fn ->
      current = Repo.reload!(row)

      if Session.ended?(current),
        do: :ended,
        else: recover_live(current, launcher, now, idle_ms, ship_opts)
    end)
  end

  defp with_recoverable_chat(%Session{thread_id: id} = row, now, fun) do
    Runtime.with_launch_lock({:thread, id}, fn ->
      current = Repo.reload!(row)

      cond do
        Session.ended?(current) ->
          :ended

        match?(%{archived_at: %DateTime{}}, Ontic.Threads.get(id)) ->
          unless Runtime.whereis(current.id), do: Records.end_row!(current, :finished, now)
          :archived

        true ->
          fun.(current)
      end
    end)
  end

  defp recover_helper(row, launcher, now, idle_ms) do
    Helpers.refuse_lone_side_chats(row.id)

    cond do
      # The answer of an agent it started woke it before its own turn came.
      Runtime.whereis(row.id) != nil ->
        if Helpers.owed?(row), do: Helpers.watch(row)
        :live

      # It had not begun, so it lines up again with its brief.
      Helpers.line_up_again(row) == :ok ->
        :idle

      not Helpers.owed?(row) ->
        Ontic.Flows.watch_step(row.id)
        recover_settled(row, launcher, now, idle_ms)

      Helpers.settle_completed(row) == :settled ->
        if row.council_id,
          do: recover_settled(Repo.reload!(row), launcher, now, idle_ms),
          else: finish(row, :finished, now)

      # It waits for an agent it started. That agent's answer starts it again.
      resumable?(row) and Helpers.watch_waiting(row) == :ok ->
        :idle

      true ->
        resume_owed(row, launcher, now)
    end
  end

  # The outcome can reach storage before the idle status, even on a previous boot.
  defp recover_settled(row, launcher, now, idle_ms) do
    cond do
      Records.open_turn(row.id) ->
        recover_live(row, launcher, now, idle_ms, [])

      Inbox.waiting(row.id) != [] and resumable?(row) ->
        relaunch(row, launcher, now)

      Session.ended?(row) ->
        :finished

      is_nil(row.council_id) and row.status == :idle ->
        recover_live(row, launcher, now, idle_ms, [])

      true ->
        finish(row, :finished, now)
    end
  end

  defp resume_owed(row, launcher, now) do
    open = Records.open_turn(row.id)

    with true <- resumable?(row),
         true <- not is_nil(open) or Inbox.waiting(row.id) != [],
         {:ok, _line} <- if(open, do: continue_turn(row, now), else: {:ok, nil}),
         :ok <- Helpers.watch(row),
         {:ok, _id} <- launcher.(row) do
      :resumed
    else
      _cannot ->
        reason = finish(row, :host_restarted, now)
        :ok = Helpers.restarted(row)
        reason
    end
  end

  defp recover_live(row, launcher, now, idle_ms, ship_opts) do
    if Runtime.whereis(row.id) != nil do
      :live
    else
      do_recover_live(row, launcher, now, idle_ms, ship_opts)
    end
  end

  defp do_recover_live(row, launcher, now, idle_ms, ship_opts) do
    mid? = mid_turn?(row)
    deploy_candidate? = row.kind in [:chat, :worker] and (mid? or row.status == :starting)

    case if(deploy_candidate?,
           do: ShipReceipt.match_session(row, Keyword.put_new(ship_opts, :now, now)),
           else: :none
         ) do
      {:pending, attempt} ->
        :ok =
          ShipReceipt.hold_and_watch(
            row,
            attempt,
            launcher,
            Keyword.put_new(ship_opts, :now, now)
          )

        :awaiting_deploy

      {status, attempt} when status in [:terminal, :expired] ->
        ShipReceipt.resolve(row, attempt, launcher, Keyword.put_new(ship_opts, :now, now))

      :none ->
        unless mid?, do: tell_background(row)
        waiting? = Inbox.waiting(row.id) != []

        cond do
          not mid? and Ontic.Workers.Commitment.reserved?(row) ->
            relaunch(row, launcher, now)

          mid? and resumable?(row) ->
            {:ok, _} = continue_turn(row, now)
            relaunch(row, launcher, now)

          mid? and row.kind in [:chat, :worker] ->
            {:ok, _} = continue_turn(row, now)
            finish(row, :host_restarted, now)
            relaunch_replacement(row, launcher)

          mid? ->
            finish(row, :host_restarted, now)

          waiting? and resumable?(row) ->
            relaunch(row, launcher, now)

          waiting? and row.kind in [:chat, :worker] ->
            finish(row, :host_restarted, now)
            relaunch_replacement(row, launcher)

          true ->
            since = idle_since(row)

            if since && DateTime.diff(now, since, :millisecond) >= idle_ms,
              do: finish(row, :idle, now),
              else: :live
        end
    end
  end

  # A second boot must find either the open turn or its waiting continuation.
  # Reuse any undelivered recovery notice so rapid restarts never stack duplicates.
  defp continue_turn(row, now) do
    Repo.transaction(fn ->
      open = Records.open_turn(row.id)
      :ok = Records.end_open_turn!(row, "host_restarted", now)

      case existing_recovery_row(row.id) do
        %Inbox.Row{} = existing ->
          existing |> Ecto.Changeset.change(text: with_restarts(existing.text)) |> Repo.update!()

        nil ->
          extra =
            if open && is_binary(open.watch_id) && is_integer(open.watch_run) do
              %{watch_id: open.watch_id, watch_run: open.watch_run}
            else
              %{}
            end

          background = Background.cut(row.id)

          text =
            Enum.join(
              [@continue | if(background != [], do: [Background.line(background)], else: [])],
              " "
            )

          {:ok, line} = Inbox.system(row.id, with_restarts(text), "recovery", extra)
          line
      end
    end)
  end

  # Its turn had ended, so nothing else would wake the agent.
  defp tell_background(row) do
    names = Background.cut(row.id)

    if names != [] and is_nil(existing_recovery_row(row.id)) do
      text = with_restarts("Ontic restarted. " <> Background.line(names))
      {:ok, _} = Inbox.system(row.id, text, "recovery")
    end

    Background.keep(row.id, [])
  end

  defp existing_recovery_row(session_id) do
    Repo.one(
      from r in Inbox.Row,
        where:
          r.session_id == ^session_id and r.by == :system and r.via == "recovery" and
            is_nil(r.delivered_at),
        order_by: [asc: r.inserted_at],
        limit: 1
    )
  end

  # A session that cannot go on in its own row goes on in a new one, so only
  # a thread that refuses both stops, and then with the reason.
  defp relaunch(row, launcher, now) do
    case launcher.(row) do
      {:ok, _id} ->
        :resumed

      {:error, reason} ->
        Logger.warning("Session #{row.id} did not resume: #{inspect(reason)}")
        finish(row, :host_restarted, now)

        if row.kind in [:chat, :worker],
          do: relaunch_replacement(row, launcher),
          else: :host_restarted
    end
  end

  defp relaunch_replacement(row, launcher) do
    ended = Repo.reload!(row)

    result =
      if launcher == (&launch/1) do
        case ended do
          %Session{kind: :worker} ->
            Runtime.start_session(ended.agent_id,
              kind: :worker,
              resume: ended,
              ticket_ref: ended.ticket_ref,
              worktree: ended.worktree,
              harness: ended.harness,
              profile: ended.profile,
              model: ended.model,
              effort: ended.effort,
              domain: ended.domain
            )

          %Session{kind: :chat, thread_id: thread_id} when is_binary(thread_id) ->
            case Ontic.Threads.get(thread_id) do
              %{archived_at: nil, agent_id: agent_id} when is_binary(agent_id) ->
                Runtime.start_session(
                  agent_id,
                  [kind: :chat, thread_id: thread_id] ++ mode(ended)
                )

              _archived_or_missing ->
                {:error, :archived}
            end

          %Session{kind: :chat} ->
            Runtime.start_session(ended.agent_id, [kind: :chat, thread_id: nil] ++ mode(ended))
        end
      else
        launcher.(ended)
      end

    case result do
      {:ok, _id} ->
        :resumed

      {:error, reason} ->
        Logger.error("Session #{row.id} did not go on after the restart: #{inspect(reason)}")
        Report.stopped(row.id, reason)
        :host_restarted
    end
  end

  # Recovery itself failed for this row. Without an end the thread would read
  # as working with nothing behind it.
  defp stop(%Session{kind: kind} = row, now) when kind in [:chat, :worker] do
    if worked?(row) and Runtime.whereis(row.id) == nil do
      finish(row, :host_restarted, now)
      Report.stopped(row.id, {:refused, "Ontic failed while it started the agent again."})
    end
  end

  defp stop(_row, _now), do: :ok

  # The owner's switch to Ask me on the old session holds for the new one.
  defp mode(%Session{mode: :ask}), do: [permission: :ask]
  defp mode(_session), do: []

  @doc "Whether a restart cut this session's turn or background work, or a message to it still waits."
  @spec worked?(Session.t()) :: boolean()
  def worked?(row),
    do:
      row.kind in [:chat, :worker] and
        (mid_turn?(row) or Inbox.waiting(row.id) != [] or Background.cut(row.id) != [])

  defp mid_turn?(row), do: row.status in [:running, :waiting] or Records.open_turn(row.id) != nil

  # A thread moved during the turn goes on in its new place, in a new row.
  defp resumable?(%Session{kind: :chat, thread_id: id} = row) when is_binary(id),
    do: not Ontic.Threads.Place.moved?(Ontic.Threads.get(id), row) and stored?(row)

  defp resumable?(row), do: stored?(row)

  defp stored?(row) do
    row.harness_session_id != nil and Harness.module(row.harness).resumable?(row.pointer)
  end

  defp idle_since(row) do
    case Records.last_turn(row.id) do
      %{ended_at: %DateTime{} = ended_at} -> ended_at
      _ -> row.started_at || row.inserted_at
    end
  end

  defp finish(row, reason, now) do
    Records.end_row!(row, reason, now)
    reason
  end

  defp launch(row) do
    opts =
      [resume: row, thread_id: row.thread_id, ticket_ref: row.ticket_ref, worktree: row.worktree]
      |> then(fn list ->
        if row.kind in [:chat, :worker],
          do: Keyword.put(list, :require_same_row, true),
          else: list
      end)

    Runtime.start_session(row.agent_id, opts)
  end

  defp idle_ms do
    Ontic.Env.get(Ontic.Runtime.Session, [])
    |> Keyword.get(:idle_ms, Core.defaults().idle_ms)
  end
end
