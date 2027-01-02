defmodule Ontic.Runtime.Session do
  @moduledoc """
  One live session: the GenServer around `Ontic.Runtime.Session.Core`
  (ontic.decision.one_launch_path). Only `Ontic.Runtime.start_session/2`
  starts one, under `Ontic.Runtime.SessionSupervisor` with restart
  temporary, registered in `Ontic.Runtime.Registry` under its key:
  `{:chat, agent_id}`, `{:thread, thread_id}`, `{:worker, ticket_ref}` or
  `{:session, id}`.

  It runs the harness under erlexec with `:kill_group`, so the process
  group dies with the session or with the BEAM, and carries out the core's
  effects: timers, harness writes, record writes, inbox deliveries and
  broadcasts on `session:<id>`. Each status change also goes out on the
  threads topic (`Ontic.Agents.Presence.announce/1`), after the record
  holds it, so every page's thread rows move (ontic.web.shell.req.live_rail).

  erlexec hands stdout over in reads of at most 4 KiB with no line framing
  (S0e), so the session joins them and gives the harness module each line
  whole, once. A line that grows past the cap (32 MB, `:line_cap`) ends the
  session as error.

  It carries the floor's session side (ontic.runtime.floor): it opens the
  session's gate row (`Ontic.Runtime.Gate.Rows`) before the harness starts,
  and cross-checks every gated tool (an
  MCP tool that is not Ontic's) of a run-free session against the gate
  checks when the tool's result arrives. A tool that ran with no check
  logs a warning and sends telemetry, and the session goes on.
  At each turn's end it runs `Ontic.Turns.check/4`
  and broadcasts the turn's report, and it withdraws an ask whose request
  the turn left unanswered (`Ontic.Holds.withdraw_asks/2`). An ask hold's
  decision reaches the harness only while the session still waits on its
  request (`{:answer, ...}`). Native sessions keep their verified mode. On legacy hosts the owner's
  permission pick (`set_permission/2`) applies at once. When Run free takes an ask-first session gate-answered,
  `Ontic.Runtime.Asks.gate_answer/2` answers the asks still waiting.

  It publishes what the harness reports about itself
  (ontic.runtime.session.req.live_catalogs): the command catalog, built by
  `Ontic.Commands.catalog/2` with the launch's pinned skills, and the MCP
  servers' status go into `Ontic.Runtime.Gate.Rows`, the catalog also as
  the agent's last one, and out on `session:<id>` as `{:commands, catalog}`
  and `{:mcp_status, status}`. `refresh_mcp/1` asks the harness for a
  fresh report at most once in 10 seconds and marks the status timed out
  when none comes within 2 seconds. `ontic_seen/1`, which Ontic's /mcp
  casts when the session's harness opens it, turns an `ontic` server the
  harness could only list as configured (Antigravity) into connected.

  At the end, for any reason, it kills the harness group, revokes the
  bearer so /mcp answers 401, closes the gate row, settles open asks,
  deletes the MCP config file, runs `Ontic.Runtime.Reaper`, and only then
  frees its key. A shutdown of the app kills the group and leaves the record
  live for Recovery. A crash of this process ends the session as error and touches
  no other session.
  """
  use GenServer, restart: :temporary

  import Ecto.Query, only: [from: 2, recursive_ctes: 2, union: 2, with_cte: 3]
  import Ontic.Runtime.Inbox.Row, only: [scheduled_wake?: 1]
  require Logger

  alias Ontic.{Desktop, Holds, Repo, Threads, Turns}
  alias Ontic.Agents.Presence
  alias Ontic.Attention.LeftWaiting
  alias Ontic.Evals.Layers.Sent, as: SentLayers
  alias Ontic.Harness.Antigravity.Hook
  alias Ontic.Mcpd.{Client, Policy, Poller, SessionTasks}
  alias Ontic.Ontology.Impact
  alias Ontic.OwnServers
  alias Ontic.OwnServers.Allowances
  alias Ontic.Runtime.{Asks, Gate, Inbox, Launch, Notices, Places, Reaper, Records, SessionTmp}
  alias Ontic.Runtime.Gate.Rows
  alias Ontic.Runtime.Recovery.Background
  alias Ontic.Runtime.Session.Core
  alias Ontic.Sessions.McpToken
  alias Ontic.Sessions.Session, as: SessionRow
  alias Ontic.Tools.Tokens

  @registry Ontic.Runtime.Registry
  @line_cap 32 * 1024 * 1024
  @stderr_tail 4096
  @stderr_persist_bytes 2048
  @recent_calls_limit 25
  @call_arg_cap 400
  @call_output_cap 600
  @stderr_end_reasons [:crashed, :error, :hung]
  @close_timeout to_timeout(second: 2)
  @mcp_refresh_every to_timeout(second: 10)
  @mcp_refresh_wait to_timeout(second: 2)
  @hang_look_ms to_timeout(second: 3)
  @close_again [to_timeout(second: 1), to_timeout(second: 5), to_timeout(second: 30)]
  @hook_changed "Something changed or switched off the hook that makes Antigravity ask Ontic before each call."
  @setpgid_eperm "Cannot set effective group to 0: Operation not permitted"

  # The state holds the core (prompts, context, the ring), the harness state
  # (tool inputs) and the launch; a crash report that inspects it shows none
  # of them.
  @derive {Inspect, only: [:key, :os_pid, :exited?, :finished?]}
  defstruct [
    :session,
    :launch,
    :key,
    :registry_key,
    :module,
    :hstate,
    :pending_brief,
    :said,
    :truth_snapshot,
    :core,
    :exec_pid,
    :os_pid,
    :idle_check,
    :mcp_refresh_at,
    :mcp_refresh,
    :resume_timer,
    :skills_timer,
    :test_callers,
    deferred: [],
    buffer: [],
    buffer_size: 0,
    line_cap: @line_cap,
    stderr: "",
    recent_events: [],
    timers: %{},
    withdrawing: %{},
    placed?: false,
    exited?: false,
    finished?: false,
    ontic_seen?: false,
    stdout_seen?: false,
    setpgid_retried?: false,
    instructed?: false,
    pre_exec_writes: []
  ]

  @doc false
  def start_link(args) do
    reg_key = Map.get(args, :registry_key, args.key)
    name = {:via, Registry, {@registry, reg_key, registry_value(args)}}
    GenServer.start_link(__MODULE__, args, name: name)
  end

  # Workers.Server reads the session id directly from the ticket key to monitor the worker.
  defp registry_value(%{key: {:worker, _}, session: session}), do: session.id
  defp registry_value(args), do: {args.session.id, args.launch.mcpd[:jti]}

  @doc """
  The raw input and output of call `call_id` while the live session
  `session_id` holds it among its last 50 calls
  (ontic.runtime.session.req.call_cache): `%{name, input, output, status,
  started_at, ended_at, turn, truncated?}`, or nil once the call left the
  cache or the session stopped.
  """
  @spec call_detail(String.t(), String.t()) :: map() | nil
  def call_detail(session_id, call_id) do
    case Ontic.Runtime.whereis(session_id) do
      nil -> nil
      pid -> GenServer.call(pid, {:call_detail, call_id}, 5_000)
    end
  catch
    :exit, _ -> nil
  end

  @doc """
  The id of the newest call still running in a live session whose tool is
  `tool` (a registry name such as "outbox.draft", however the harness
  prefixes it) and whose input `match?` accepts, or nil. A tool handler
  reads it to tie what it opens to the call that asked.
  """
  @spec running_call(String.t(), String.t(), (map() -> boolean())) :: String.t() | nil
  def running_call(session_id, tool, match?) do
    case Ontic.Runtime.whereis(session_id) do
      nil -> nil
      pid -> GenServer.call(pid, {:running_call, tool, match?}, 5_000)
    end
  catch
    :exit, _ -> nil
  end

  @doc """
  The call that live session `session_id` has run the longest, `%{name, input}`, or nil. One
  too busy to answer within `wait` milliseconds reads as nil too.
  """
  @spec running_step(String.t(), pos_integer()) :: %{name: String.t(), input: term()} | nil
  def running_step(session_id, wait) do
    case Ontic.Runtime.whereis(session_id) do
      nil -> nil
      pid -> GenServer.call(pid, :running_step, wait)
    end
  catch
    :exit, _ -> nil
  end

  @doc """
  The owner's permission pick for live session `session_id`
  (ontic.runtime.floor.live_permission), with no restart and no turn lost:
  Ask me drops it to ask-first, and Run free takes an ask-first session to
  gate-answered, where Ontic answers each request from the gate and the
  asks still waiting are answered the same way. Answers `{:ok, mode}`, the
  session's mode after the pick, or `{:error, :not_live}`.
  """
  @spec set_permission(String.t(), :run_free | :ask) ::
          {:ok, :run_free | :ask | :gate_answered} | {:error, :not_live}
  def set_permission(session_id, permission) when permission in [:run_free, :ask] do
    case Ontic.Runtime.whereis(session_id) do
      nil -> {:error, :not_live}
      pid -> GenServer.call(pid, {:permission, permission}, 15_000)
    end
  catch
    :exit, _ -> {:error, :not_live}
  end

  @doc """
  The owner's pick of what live helper `session_id` runs on (`Ontic.Helpers.switch/2`): a
  running turn finishes first, and the next one runs on it with the conversation kept.
  """
  @spec pick_runs(String.t(), Ontic.Helpers.runs()) :: :ok | {:error, :not_live}
  def pick_runs(session_id, runs) do
    case Ontic.Runtime.whereis(session_id) do
      nil -> {:error, :not_live}
      pid -> GenServer.call(pid, {:pick_runs, runs}, 15_000)
    end
  catch
    :exit, _ -> {:error, :not_live}
  end

  @doc """
  Asks live session `session_id`'s harness for a fresh report of its MCP
  servers, at most once in 10 seconds, without waiting for it: the report
  arrives as `{:mcp_status, status}` on `session:<id>`.
  """
  @spec refresh_mcp(String.t()) :: :ok
  def refresh_mcp(session_id), do: cast(session_id, :refresh_mcp)

  @doc "Ontic's /mcp served `initialize` or `tools/list` to live session `session_id`."
  @spec ontic_seen(String.t()) :: :ok
  def ontic_seen(session_id), do: cast(session_id, :ontic_seen)

  defp cast(session_id, message) do
    case Ontic.Runtime.whereis(session_id) do
      nil -> :ok
      pid -> GenServer.cast(pid, message)
    end
  end

  @doc "The pubsub topic of a session's events, status changes and end."
  @spec topic(String.t()) :: String.t()
  def topic(session_id), do: "session:" <> session_id

  @impl GenServer
  def init(args) do
    Process.flag(:trap_exit, true)
    Ontic.Env.adopt_callers(args[:test_callers])
    Ontic.Env.register_session_callers(args.session.id, args[:test_callers])
    register_test_owner(args[:test_callers], args.session.id)
    register_mcpd_session(args)

    launch = args.launch
    module = Ontic.Harness.module(launch.harness)

    # The gate row opens before the harness starts, so its first hook call
    # finds it.
    Rows.open(
      args.session.id,
      gate_row(args.session, launch, args[:side_project], args[:test_callers])
    )

    if match?(%{on?: true}, launch.own_servers), do: Allowances.opened(args.session, launch)

    with :ok <- check_module(module),
         :ok <- write_mcp_config(launch.mcp_config),
         :ok <- Hook.write(launch.hook),
         :ok <- check_executable(launch.executable),
         :ok <- Impact.recheck(args.session),
         {:ok, exec_pid, os_pid} <- exec(launch, module) do
      {writes, hstate} = module.handshake(launch)

      state = %__MODULE__{
        session: args.session,
        launch: launch,
        key: args.key,
        registry_key: Map.get(args, :registry_key, args.key),
        module: module,
        hstate: hstate,
        test_callers: args[:test_callers],
        core:
          Core.new(
            Keyword.merge(core_opts(args.core, module),
              native?: launch.native?,
              native_mode: launch.permission
            )
          ),
        exec_pid: exec_pid,
        os_pid: os_pid,
        line_cap: Map.get(args, :line_cap) || line_cap()
      }

      # For `Ontic.Runtime.harness_processes/0`. It goes with this process.
      {:ok, _} = Registry.register(@registry, {:harness_process, args.session.id}, os_pid)

      state = Enum.reduce(writes, state, &send_stdin(&2, &1))
      state = input(state, {:started, DateTime.utc_now()})

      # Its record reads live from launch, so a session that stays starting
      # (no prompt yet, or one waiting on its harness's MCP report), which
      # broadcasts no status, still moves its thread's row now.
      if state.core.status == :starting, do: Presence.announce(state.session)
      {:ok, state}
    else
      {:error, reason} ->
        Rows.close(args.session.id)
        delete_mcp_config(launch.mcp_config)
        if launch.hook, do: Hook.delete(launch.session_id)
        {:stop, {:launch_failed, reason}}
    end
  end

  # A harness that reports its MCP servers or completes an async startup
  # handshake holds the first prompt for that report/handshake within a bound.
  defp core_opts(opts, module) do
    opts
    |> Keyword.put_new(:steers, Ontic.Harness.steers(module))
    |> maybe_put_wait(module, :mcp_wait_ms)
    |> maybe_put_wait(module, :handshake_wait_ms)
  end

  defp maybe_put_wait(opts, module, key) do
    if function_exported?(module, key, 0),
      do: Keyword.put_new(opts, key, apply(module, key, [])),
      else: opts
  end

  defp register_mcpd_session(%{key: {:worker, _}, session: session, launch: launch}) do
    {:ok, _} =
      Registry.register(@registry, {:mcpd_session, session.id}, {session.id, launch.mcpd[:jti]})
  end

  defp register_mcpd_session(_args), do: :ok

  if Mix.env() == :test do
    defp register_test_owner([_ | _] = callers, session_id) do
      for owner <- callers, is_pid(owner) do
        Registry.register(@registry, {:test_owner, owner, session_id}, session_id)
      end

      :ok
    end

    defp register_test_owner(_, _session_id), do: :ok
  else
    defp register_test_owner(_, _session_id), do: :ok
  end

  @impl GenServer
  def handle_call(:watch_barrier, _from, s), do: reply(s, :ok)

  def handle_call({:peer_message, msg}, _from, s) do
    case Ontic.PrWatcher.Poller.verify_live_delivery(msg[:from]) do
      :ok ->
        case take_message(s, msg) do
          # Its next start reads it, on what the owner picked (`Ontic.Helpers.go_on/1`).
          {:ok,
           %{finished?: true, session: %{kind: :helper}, core: %{end_reason: :harness_switched}} =
               next} ->
            reply(next, {:ok, :queued})

          {:ok, %{finished?: true, core: %{end_reason: reason}} = next}
          when reason != :restarted ->
            reply(next, {:error, :not_live})

          {:ok, next} ->
            delivery = if next.core.turn_seq > s.core.turn_seq, do: :started, else: :queued
            reply(next, {:ok, delivery})

          {:closed, closed} ->
            reply(closed, {:error, :not_live})

          :duplicate ->
            reply(s, {:ok, :queued})
        end

      {:error, reason} ->
        reply(s, {:error, reason})
    end
  end

  # Dispatch runs in this same process. Once it takes the message off the
  # queue, even a click that arrives before the harness write is too late.
  # The harness holds this one but the agent has not read it: the answer waits
  # for the harness to give it back.
  def handle_call({:cancel_queued, mid}, from, %{core: %{steering: steering}} = s)
      when is_map_key(steering, mid) do
    with {:write, data, hstate} <- s.module.command({:unsteer, mid}, s.hstate),
         :ok <- write_stdin(s, IO.iodata_to_binary(data)) do
      {:noreply, %{s | hstate: hstate, withdrawing: Map.put(s.withdrawing, mid, from)}}
    else
      _ -> reply(s, :gone)
    end
  end

  def handle_call({:cancel_queued, mid}, _from, s) do
    {result, s} = withdraw(s, mid)
    reply(s, result)
  end

  # One that the harness holds already is read with the step that runs, so it stays.
  def handle_call({:drop_peer, mid}, _from, s) do
    with {%{id: id}, core} <- Core.withdraw(s.core, mid, :peer),
         true <- Inbox.drop_peer(s.session.id, id) do
      reply(%{s | core: core}, :ok)
    else
      _ -> reply(s, :gone)
    end
  end

  def handle_call({:message, msg}, _from, s) do
    refs = Map.get(msg, :attachments, [])

    if Enum.all?(refs, &Ontic.Attachments.in_scope?(&1, Ontic.Attachments.scope(s.session))) do
      case take_message(s, msg) do
        {:ok,
         %{finished?: true, session: %{kind: :helper}, core: %{end_reason: :harness_switched}} =
             next} ->
          reply(next, :ok)

        {:ok, %{finished?: true, core: %{end_reason: reason}} = next} when reason != :restarted ->
          reply(next, {:error, :not_live})

        {:ok, next} ->
          reply(next, :ok)

        {:closed, closed} ->
          reply(closed, {:error, :not_live})

        :duplicate ->
          reply(s, :duplicate)
      end
    else
      reply(s, {:error, :attachment_thread})
    end
  end

  # The helper owns the database writes for its last turn. Keep the profile
  # lock through those writes and replay non-database effects only on commit.
  def handle_call(
        {:settle_helper, parent, actor, deadline},
        _from,
        %{session: %{kind: :helper}} = s
      ) do
    if System.monotonic_time(:millisecond) >= deadline do
      reply(s, {:error, :busy})
    else
      {core, effects} = Core.handle(s.core, {:command, :close, DateTime.utc_now()})
      {records, remaining} = Enum.split_with(effects, &match?({:record, _}, &1))

      result =
        Ontic.Helpers.commit_settlement(parent, actor, s.session.id, fn row ->
          for {:record, record} <- records, do: Records.apply!(row, record)
          if System.monotonic_time(:millisecond) >= deadline, do: Repo.rollback(:busy)
        end)

      case result do
        {:ok, _} -> reply(Enum.reduce(remaining, %{s | core: core}, &effect/2), result)
        {:error, _} -> reply(s, result)
      end
    end
  end

  def handle_call({:command, {action, _} = command}, _from, s)
      when action in [:permission, :permission_mode],
      do: dispatch_command(s, command)

  def handle_call({:command, {:approval, _, _, _} = command}, _from, s),
    do: dispatch_command(s, command)

  def handle_call({:command, command}, _from, s),
    do: s |> input({:command, command, DateTime.utc_now()}) |> reply(:ok)

  # Archive cannot withdraw an answer between dispatch and its ledger write.
  def handle_call({:answer, _, _, _, _} = answer, _from, s) do
    Ontic.Ops.Quiet.admit(
      fn -> answer_waiting(s, answer) end,
      fn ->
        if s.session.kind == :helper,
          do: answer_waiting(s, answer),
          else: reply(s, {:error, :draining})
      end,
      &Ontic.Ops.Quiet.updating?/0
    )
  end

  def handle_call({:permission, permission}, _from, s) do
    s = input(s, {:command, {:permission, permission}, DateTime.utc_now()})
    if s.finished?, do: reply(s, {:error, :not_live}), else: reply(s, {:ok, s.core.mode})
  end

  # `s.session` is the row this program was started on.
  def handle_call({:pick_runs, runs}, _from, %{session: %{kind: :helper} = started} = s) do
    same? = Map.take(started, Map.keys(runs)) == runs
    s |> input({:command, {:runs, runs, same?}, DateTime.utc_now()}) |> reply(:ok)
  end

  def handle_call({:call_detail, call_id}, _from, s),
    do: reply(s, Core.call_detail(s.core, call_id))

  def handle_call({:job_output, job_id}, _from, s),
    do: reply(s, Core.job_output(s.core, job_id))

  def handle_call({:compactions_read, rows}, _from, s),
    do: reply(s, Records.apply!(s.session, {:compactions_read, rows}))

  def handle_call({:running_call, tool, match?}, _from, s),
    do: reply(s, Core.running_call(s.core, tool, match?))

  def handle_call(:running_step, _from, s), do: reply(s, Core.running_step(s.core))

  def handle_call(:info, _from, s) do
    reply(s, %{
      id: s.session.id,
      status: s.core.status,
      mode: s.core.mode,
      seq: s.core.seq,
      turn: s.core.turn && s.core.turn.seq,
      turn_seq: s.core.turn_seq,
      idle_worker_turn: idle_worker_turn(s.core),
      current_turn: s.core.turn,
      ring: Core.ring(s.core),
      # A helper's next message starts it on the pick, so only one that a turn holds up waits.
      switching?:
        if(s.core.kind == :helper,
          do: s.core.pick != nil and s.core.end_after_turn != nil,
          else: s.core.end_after_turn == :harness_switched
        ),
      pick: s.core.pick,
      recent_events: Enum.reverse(s.recent_events),
      recent_calls: recent_calls(s.core),
      stderr: utf8_tail(s.stderr, @stderr_persist_bytes),
      work: Core.live_subagents(s.core),
      background: Background.names(s.core),
      finished_work: Core.finished_subagents(s.core),
      jobs: Core.live_jobs(s.core),
      finished_jobs: Core.finished_jobs(s.core),
      os_pid: s.os_pid
    })
  end

  defp take_message(s, msg) do
    with_open_chat(
      s,
      fn ->
        case Inbox.put(s.session.id, msg) do
          {:ok, row} ->
            {:ok, apply_input(s, {:message, Inbox.Row.message(row), DateTime.utc_now()})}

          :duplicate ->
            :duplicate
        end
      end,
      &{:closed, &1}
    )
  end

  @impl GenServer
  def handle_cast(:helper_answered, s),
    do: noreply(close_answered(s, s.core.turn_seq, @close_again))

  def handle_cast(:archive, %{session: %{kind: :chat}} = s), do: noreply(finish_archive(s))

  def handle_cast(:refresh_mcp, s) do
    now = System.monotonic_time(:millisecond)

    if s.mcp_refresh_at && now - s.mcp_refresh_at < @mcp_refresh_every do
      noreply(s)
    else
      with_open_chat(s, fn ->
        case s.module.command(:mcp_status, s.hstate) do
          {:write, data, hstate} ->
            s = send_stdin(%{s | hstate: hstate, mcp_refresh_at: now}, data)
            ref = make_ref()
            Process.send_after(self(), {:mcp_refresh_timeout, ref}, @mcp_refresh_wait)
            %{s | mcp_refresh: ref}

          {:error, _reason} ->
            s
        end
      end)
      |> noreply()
    end
  end

  # The harness may open /mcp before it reports its servers, so the flag
  # stays set and every later report gets the upgrade too.
  def handle_cast(:ontic_seen, s) do
    s = %{s | ontic_seen?: true}

    with %{servers: servers} = status <- Rows.mcp_status(s.session.id),
         true <- ontic_connected(servers) != servers do
      noreply(publish_status(s, status))
    else
      _ -> noreply(s)
    end
  end

  @impl GenServer
  def handle_info(:resume_queue, s) do
    s = %{s | resume_timer: nil}

    if Ontic.Ops.Quiet.draining?() do
      noreply(schedule_resume_queue(s))
    else
      deferred = Enum.reverse(s.deferred)
      s = %{s | deferred: [], core: %{s.core | paused?: false}}
      s = Enum.reduce(deferred, s, &input(&2, &1))
      noreply(input(s, {:resume_queue, DateTime.utc_now()}))
    end
  end

  def handle_info({:stdout, os_pid, chunk}, %{os_pid: os_pid} = s) do
    s = if s.stdout_seen?, do: s, else: %{s | stdout_seen?: true, pre_exec_writes: []}
    s |> read(chunk) |> noreply()
  end

  def handle_info({:stderr, os_pid, chunk}, %{os_pid: os_pid} = s) do
    noreply(append_stderr(s, chunk))
  end

  # run_link: the exit of the harness arrives as the EXIT of its erlexec
  # process, :normal or {:exit_status, raw}. On macOS, erlexec's child can
  # hit a pre-exec setpgid EPERM race before execve runs; retry once safely.
  def handle_info({:EXIT, exec_pid, reason}, %{exec_pid: exec_pid} = s) do
    status = exit_status(reason)

    case maybe_retry_setpgid(s, status) do
      {:handled, next} ->
        noreply(next)

      {:done, s} ->
        s = s |> drain_exit_streams(s.os_pid) |> flush_exit_buffer()
        s = %{s | exited?: true}

        if s.finished? do
          noreply(s)
        else
          failure = s.module.classify_exit(status, s.stderr, s.hstate)
          s |> input({:exit, %{status: status, reason: failure}, DateTime.utc_now()}) |> noreply()
        end
    end
  end

  def handle_info({:timer, :idle, token}, s) do
    cond do
      token != s.core.timers[:idle] or s.idle_check != nil ->
        noreply(s)

      Core.idle_hold?(s.core) or s.core.status == :starting ->
        apply_idle_check(s, token, false)

      true ->
        task =
          Task.Supervisor.async_nolink(Ontic.Ops.Health.Tasks, fn ->
            {:idle_check, token, still_busy?(s)}
          end)

        s = cancel_timer(s, :idle)
        noreply(%{s | idle_check: {token, task}})
    end
  end

  def handle_info({ref, {:idle_check, token, busy?}}, %{idle_check: {token, %{ref: ref}}} = s) do
    Process.demonitor(ref, [:flush])
    finish_idle_check(s, token, busy?)
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{idle_check: {token, %{ref: ref}}} = s) do
    finish_idle_check(s, token, true)
  end

  # A silent turn may wait for a command. The look at the processes runs beside the session,
  # and one that takes too long counts as one that failed.
  def handle_info({:timer, :hang, token}, %{core: %{turn: %{started_at: since}}} = s) do
    %{session: %{id: id, harness: harness}, os_pid: os_pid} = s
    session = self()

    Task.Supervisor.start_child(Ontic.Ops.Health.Tasks, fn ->
      send(session, {:hang_look, token, Reaper.working(id, os_pid, since, harness)})
    end)

    Process.send_after(self(), {:hang_look, token, :error}, @hang_look_ms)
    noreply(%{s | timers: Map.delete(s.timers, :hang)})
  end

  # The core drops the second of the two, and one from before an event came.
  def handle_info({:hang_look, token, found}, s),
    do: s |> input({:timer, :hang, token, DateTime.utc_now(), found}) |> noreply()

  def handle_info({:timer, name, token}, s) do
    s = %{s | timers: Map.delete(s.timers, name)}
    s |> input({:timer, name, token, DateTime.utc_now()}) |> noreply()
  end

  def handle_info({:close_answered, seq, again}, s), do: noreply(close_answered(s, seq, again))

  def handle_info({:mcp_refresh_timeout, ref}, %{mcp_refresh: ref} = s) do
    status = Rows.mcp_status(s.session.id) || %{servers: []}
    noreply(publish_status(%{s | mcp_refresh: nil}, Map.put(status, :refresh, :timed_out)))
  end

  def handle_info({:skills_timeout, ref}, %{skills_timer: {ref, _timer}} = s) do
    s = %{s | skills_timer: nil}

    if s.finished? or not function_exported?(s.module, :flush_skills_timeout, 1) do
      noreply(s)
    else
      {events, replies, hstate} = s.module.flush_skills_timeout(s.hstate)
      s = %{s | hstate: hstate}

      s =
        case replies do
          [] ->
            s

          _ ->
            with_open_chat(s, fn ->
              Enum.reduce_while(replies, s, fn data, acc ->
                case send_stdin_checked(acc, data) do
                  {:ok, next} -> {:cont, next}
                  {:error, next} -> {:halt, fail_transport(next, nil)}
                end
              end)
            end)
        end

      s =
        Enum.reduce_while(events, s, fn event, acc ->
          if acc.finished? do
            {:halt, acc}
          else
            event = store_images(event, acc)
            {:cont, acc |> cross_check(event) |> input({:event, event, DateTime.utc_now()})}
          end
        end)

      s |> sync_skills_timer() |> noreply()
    end
  end

  def handle_info({:EXIT, _pid, _reason}, s), do: noreply(s)

  def handle_info({:policy_correction, id}, s) do
    case Repo.get_by(Inbox.Row, id: id, session_id: s.session.id, via: "Project policy") do
      %{delivered_at: nil} = row ->
        noreply(input(s, {:message, Inbox.Row.message(row), DateTime.utc_now()}))

      _ ->
        noreply(s)
    end
  end

  def handle_info(:own_servers_off, s),
    do: s |> say_error(own_servers_off(@hook_changed)) |> noreply()

  # Without it, a server that asks in Run free looks like a fault
  # (ontic.runtime.own_servers.changed_notice).
  def handle_info({:own_servers_changed, names}, s) do
    text =
      "Calls to #{Enum.join(names, ", ")} ask you again, also on Run free: the settings changed " <>
        "since this session started, or Ontic cannot read them. That ends when they are as " <>
        "they were, or with a new session."

    s |> say(text, :info) |> noreply()
  end

  def handle_info(_message, s), do: noreply(s)

  defp finish_idle_check(s, token, busy?) do
    s = %{s | idle_check: nil}

    case s.core do
      %{timers: %{idle: ^token}, status: :idle, turn: nil, queue: []} ->
        apply_idle_check(s, token, busy?)

      %{turn: nil, status: status} when status != :ended ->
        if not s.finished? and not Map.has_key?(s.timers, :idle),
          do: s |> input({:command, :ensure_idle, DateTime.utc_now()}) |> noreply(),
          else: noreply(s)

      _ ->
        noreply(s)
    end
  end

  defp apply_idle_check(s, token, busy?) do
    s
    |> cancel_timer(:idle)
    |> input({:timer, :idle, token, DateTime.utc_now(), busy?})
    |> noreply()
  end

  defp cancel_idle_check(%{idle_check: nil} = s), do: s

  defp cancel_idle_check(%{idle_check: {_token, task}} = s) do
    Task.shutdown(task, :brutal_kill)
    %{s | idle_check: nil}
  end

  # Delivery can race a follow-up, so this looks for a new turn inside the session. An agent
  # that a helper asked hands over its answer before it ends itself, and a quick helper answers
  # in between. So one that still has work looks again, and then leaves it to the idle wait.
  defp close_answered(
         %{core: %{kind: :helper, status: :idle, turn: nil, queue: [], turn_seq: seq}} = s,
         seq,
         again
       ) do
    cond do
      not Core.idle_hold?(s.core) and not still_busy?(s) ->
        input(s, {:command, :close, DateTime.utc_now()})

      again == [] ->
        s

      true ->
        [ms | again] = again
        Process.send_after(self(), {:close_answered, seq, again}, ms)
        s
    end
  end

  defp close_answered(s, _seq, _again), do: s

  @doc "Whether this session still has live children or leftover processes."
  def still_busy?(%__MODULE__{} = s) do
    live_children?(resumed_ids(s.session, [])) or
      (s.session.kind == :helper and Ontic.Helpers.Open.recorded(s.session.id) != []) or
      Reaper.leftovers(s.session.id, s.launch.cwd, s.os_pid, s.session.harness) != []
  end

  defp live_children?(ids) do
    live =
      from row in SessionRow,
        where: row.kind in [:helper, :worker] and row.status != :ended,
        where: not is_nil(row.parent_session_id) and row.id not in ^ids,
        select: %{
          parent_id: row.parent_session_id,
          agent_id: row.agent_id,
          kind: row.kind,
          ticket_ref: row.ticket_ref
        }

    # Follow resume links to find the row that actually started the child.
    up =
      from child in "child_parents",
        join: parent in SessionRow,
        on: parent.id == child.parent_id,
        where:
          child.kind != "helper" and parent.agent_id == child.agent_id and
            parent.kind == child.kind and
            fragment("? IS NOT DISTINCT FROM ?", parent.ticket_ref, child.ticket_ref),
        where: not is_nil(parent.parent_session_id),
        select: %{
          parent_id: parent.parent_session_id,
          agent_id: child.agent_id,
          kind: child.kind,
          ticket_ref: child.ticket_ref
        }

    from(child in "child_parents",
      join: parent in SessionRow,
      on: parent.id == child.parent_id,
      where: parent.id in ^ids,
      where:
        child.kind == "helper" or
          not (parent.agent_id == child.agent_id and parent.kind == child.kind and
                 fragment("? IS NOT DISTINCT FROM ?", parent.ticket_ref, child.ticket_ref))
    )
    |> recursive_ctes(true)
    |> with_cte("child_parents", as: ^union(live, ^up))
    |> Repo.exists?()
  end

  defp resumed_ids(row, ids) do
    ids = [row.id | ids]

    with id when not is_nil(id) <- row.parent_session_id,
         false <- id in ids,
         %SessionRow{} = parent <- Repo.get(SessionRow, id),
         true <- SessionRow.resumed?(parent, row) do
      resumed_ids(parent, ids)
    else
      _ -> ids
    end
  end

  @impl GenServer
  # Run asynchronously outside terminate/2 so launching the replacement never
  # deadlocks with with_launch_lock waiting on this terminating session.
  def terminate(:normal, %{
        finished?: true,
        session: %{kind: :chat} = session,
        core: %{end_reason: reason, end_after_turn: reason, queue: [_ | _]},
        test_callers: callers
      }) do
    Task.Supervisor.start_child(Ontic.Ops.Health.Tasks, fn ->
      Ontic.Env.adopt_callers(callers)
      # A move can hand the thread to another project's lead.
      thread = session.thread_id && Ontic.Threads.get(session.thread_id)

      Ontic.Runtime.start_session((thread && thread.agent_id) || session.agent_id,
        thread_id: session.thread_id
      )
    end)

    :ok
  end

  def terminate(:normal, %{
        finished?: true,
        session: %{kind: :helper, id: id},
        core: %{end_reason: :harness_switched, queue: [_ | _]},
        test_callers: callers
      }) do
    Task.Supervisor.start_child(Ontic.Ops.Health.Tasks, fn ->
      Ontic.Env.adopt_callers(callers)
      Ontic.Helpers.go_on(id)
    end)

    :ok
  end

  def terminate(_reason, %{finished?: true}), do: :ok

  # The app is stopping: the group goes, and the record stays live so
  # Recovery resumes it or ends it with the handoff on the next boot.
  def terminate(:shutdown, s), do: shut_down(s)
  def terminate({:shutdown, _}, s), do: shut_down(s)

  def terminate(_crash, s) do
    # Cleanup can fail after the end record commits. The callback still
    # receives the state from before the command in that case.
    if SessionRow.ended?(Repo.reload!(s.session)) do
      shut(s)
      Asks.withdraw_messages(s.session.id)
      broadcast(s, {:status, :ended})
    else
      input(s, {:command, {:end, :error}, DateTime.utc_now()})
    end

    :ok
  end

  # Crash reports leave out the state and the last message, which can hold
  # a prompt or a launch's env.
  @impl GenServer
  def format_status(status) do
    status
    |> Map.replace_lazy(:state, fn s -> %{session_id: s.session.id, status: s.core.status} end)
    # It also keeps the arguments out of the stack trace (Ontic.Terminals.CrashReport).
    |> Map.replace(:message, :left_out)
  end

  ## Output

  defp read(s, chunk) do
    case :binary.split(chunk, "\n", [:global]) do
      [partial] ->
        size = s.buffer_size + byte_size(partial)
        s = %{s | buffer: [s.buffer | partial], buffer_size: size}
        if size > s.line_cap, do: over_cap(s), else: s

      [first | rest] ->
        {lines, [partial]} = Enum.split(rest, -1)
        line = IO.iodata_to_binary([s.buffer | first])
        s = %{s | buffer: partial, buffer_size: byte_size(partial)}

        [line | lines]
        |> Enum.reduce_while(s, fn line, s ->
          cond do
            s.finished? -> {:halt, s}
            byte_size(line) > s.line_cap -> {:halt, over_cap(s)}
            true -> {:cont, line(s, line)}
          end
        end)
        |> then(fn s ->
          if s.buffer_size > s.line_cap and not s.finished?, do: over_cap(s), else: s
        end)
    end
  end

  defp steer_result(s, mid, accepted) when is_map_key(s.core.steering, mid) do
    {from, withdrawing} = Map.pop(s.withdrawing, mid)
    s = %{s | withdrawing: withdrawing}

    cond do
      accepted ->
        row = Inbox.take_sent!(Map.fetch!(s.core.steering, mid))
        Inbox.broadcast_delivery(row)
        if from, do: GenServer.reply(from, :gone)
        input(s, {:steer_result, mid, true, DateTime.utc_now()})

      from ->
        {result, s} = withdraw(%{s | core: Core.unsteer(s.core, mid)}, mid)
        GenServer.reply(from, result)
        s

      true ->
        input(s, {:steer_result, mid, false, DateTime.utc_now()})
    end
  end

  defp steer_result(s, _, _), do: s

  defp withdraw(s, mid) do
    with {%{id: id} = message, core} <- Core.withdraw(s.core, mid),
         true <- Inbox.cancel_owner(s.session.id, id) do
      next = %{s | core: core}

      next =
        if core.turn == nil and core.queue == [] and not Map.has_key?(core.timers, :idle),
          do: input(next, {:command, :ensure_idle, DateTime.utc_now()}),
          else: next

      {{:ok, Inbox.Row.owner_text(message)}, next}
    else
      _ -> {:gone, s}
    end
  end

  defp line(s, line) do
    {events, replies, hstate} = s.module.handle_line(line, s.hstate)
    s = %{s | hstate: hstate}
    # Readiness replies can include a prompt buffered during the handshake.
    s =
      case replies do
        [] -> s
        _ -> with_open_chat(s, fn -> Enum.reduce(replies, s, &send_stdin(&2, &1)) end)
      end

    s =
      Enum.reduce_while(events, s, fn
        {:steer_result, %{message_id: mid, accepted: accepted}}, s ->
          {:cont, steer_result(s, mid, accepted)}

        {:unasked_call, %{name: name}}, s ->
          {:cont, if(s.finished?, do: s, else: unasked_call(s, name))}

        {:next_step, %{open: open?}}, s ->
          {:cont, input(s, {:next_step, open?, DateTime.utc_now()})}

        event, s ->
          if s.finished? do
            {:halt, s}
          else
            event = store_images(event, s)

            s =
              s
              |> cross_check(event)
              |> keep_refusal(event)
              |> input({:event, event, DateTime.utc_now()})

            opened(s, event)
            {:cont, woken(s, event)}
          end
      end)

    sync_skills_timer(s)
  end

  # A call's image blocks land in the thread's attachments, except
  # thread.show_part's drafts, which never show (`Ontic.Attachments.inline_images?/1`).
  defp store_images({:tool_updated, %{image_sources: [_ | _] = sources} = info}, s) do
    name = get_in(s.core.calls, [info.call_id, :name])

    refs =
      if Ontic.Attachments.inline_images?(name),
        do: Ontic.Attachments.store_sources(s.session, sources, "Image from agent"),
        else: []

    {:tool_updated, info |> Map.delete(:image_sources) |> Map.put(:images, refs)}
  end

  defp store_images(event, _s), do: event

  defp opened(s, {:tool_updated, %{call_id: id, status: :completed}}) do
    Ontic.Bw.Opened.note(s.session, s.core.calls[id])
    Ontic.PrWatcher.Opened.note(s.session, s.core.calls[id])
    Ontic.Usage.WorkLinks.note(s.session, s.core.calls[id])
  end

  defp opened(_s, _event), do: :ok

  # The cross-check (ontic.runtime.floor.unguarded_ends_session): in a
  # run-free session every gated tool (an MCP tool that is not Ontic's)
  # should have met the gate, so a harness that stops asking shows in the log.
  # Claude streams a tool's start before its hooks run, so the check waits
  # for the tool's result.
  defp cross_check(%{core: %{mode: :run_free, turn: %{tools: tools}}} = s, event) do
    with {:tool_updated, %{call_id: id, status: status}} when status in [:completed, :failed] <-
           event,
         name when is_binary(name) <- Map.get(tools, id),
         true <- Gate.gated?(name),
         false <- Rows.checked?(s.session.id, id) do
      unguarded(s, name)
    else
      _ -> s
    end
  end

  defp cross_check(s, _event), do: s

  # Archive clears the checks even if a result is still in the mailbox.
  defp unguarded(%{session: %{kind: :chat, thread_id: id}} = s, tool) when is_binary(id) do
    with_open_chat(s, fn ->
      if Rows.get(s.session.id), do: report_unguarded(s, tool), else: s
    end)
  end

  defp unguarded(s, tool), do: report_unguarded(s, tool)

  defp report_unguarded(s, tool) do
    session = s.session

    :telemetry.execute(
      [:ontic, :runtime, :session, :unguarded_tool],
      %{count: 1},
      %{
        session_id: session.id,
        agent_id: session.agent_id,
        project_id: session.project_id,
        tool: tool,
        native?: s.launch.native?,
        mode: s.core.mode
      }
    )

    Logger.warning(
      "Ontic.Runtime.Session: #{tool} ran without a gate check in session #{session.id} " <>
        "(native?=#{s.launch.native?}, mode=#{s.core.mode})"
    )

    s
  end

  defp over_cap(s) do
    Logger.warning(
      "Ontic.Runtime.Session: harness line exceeded #{s.line_cap} byte cap in session #{s.session.id}"
    )

    input(%{s | buffer: [], buffer_size: 0}, {:line_over_cap, s.line_cap, DateTime.utc_now()})
  end

  ## Effects

  defp answer_waiting(s, {:answer, request_id, decision, note, persist}) do
    with_open_chat(
      s,
      fn ->
        with true <- Map.has_key?(s.core.approvals, request_id),
             :ok <- if(decision == :deny, do: :ok, else: Impact.recheck(s.session)) do
          command = {:approval, request_id, decision, note}
          {core, effects} = Core.handle(s.core, {:command, command, DateTime.utc_now()})
          next = apply_effects(s, core, effects)
          if next.finished?, do: reply(next, {:error, :not_live}), else: reply(next, persist.())
        else
          false -> reply(s, {:error, :not_pending})
          {:error, _} = error -> reply(s, error)
        end
      end,
      &reply(&1, {:error, :not_live})
    )
  end

  defp dispatch_command(s, command) do
    s = input(s, {:command, command, DateTime.utc_now()})
    if s.finished?, do: reply(s, {:error, :not_live}), else: reply(s, :ok)
  end

  defp input(%{finished?: true} = s, _input), do: s

  # Keep the gate decision and its harness answer on the same side of archive.
  defp input(s, {:command, {action, _}, _} = command)
       when action in [:permission, :permission_mode] do
    with_open_chat(s, fn -> apply_input(s, command) end)
  end

  defp input(s, input) do
    {core, effects} = Core.handle(s.core, input)

    # A work approval can keep both turns waiting. Check the whole batch
    # before its first prompt, even when Core emits no status change.
    run = fn -> admit_effects(s, input, core, effects) end
    if Enum.any?(effects, &turn_effect?/1), do: with_open_chat(s, run), else: run.()
  end

  defp apply_input(s, input) do
    {core, effects} = Core.handle(s.core, input)
    admit_effects(s, input, core, effects)
  end

  # Quiet already counts an admitted helper until it answers. Holding its
  # first prompt, or the answer of an agent it started, would leave the
  # controller waiting for itself.
  @replies ["helpers.answer", "helpers.council", "helpers.open", "flows", "workers.notify"]

  defp admit_effects(
         %{session: %{kind: :helper, parent_session_id: parent}, core: %{turn_seq: seq}} = s,
         input,
         core,
         effects
       ) do
    owed? =
      Enum.any?(effects, fn
        {:authorize_inbox, %{by: :peer, sender_session_id: ^parent, via: via}, _} when seq == 0 ->
          via in ["helpers.ask", "helpers.council"]

        {:authorize_inbox, %{by: :peer, via: via}, _} ->
          via in @replies

        {:authorize_notices, msgs, _} ->
          Notices.lead(msgs).via in @replies

        _ ->
          false
      end)

    if owed?,
      do: in_turn(s, input, core, effects),
      else: admit_turn(s, input, core, effects)
  end

  defp admit_effects(s, input, core, effects), do: admit_turn(s, input, core, effects)

  # The harness has already started work. Keep it visible to the quiet check.
  defp admit_turn(s, {:event, {:turn_started, _}, _}, core, effects) do
    record = fn -> apply_effects(s, core, effects) end
    Ontic.Ops.Quiet.admit(record, record)
  end

  defp admit_turn(s, input, core, effects) do
    if Enum.any?(effects, &dispatch?/1) do
      Ontic.Ops.Quiet.admit(
        fn -> in_turn(s, input, core, effects) end,
        fn -> hold_back(s, input) end
      )
    else
      apply_effects(s, core, effects)
    end
  end

  defp hold_back(s, input) do
    # Pausing prevents inbox dispatch but still lets a running turn finish.
    {paused, effects} = Core.handle(%{s.core | paused?: true}, input)

    if Enum.any?(effects, &dispatch?/1) do
      defer(s, input)
    else
      s = schedule_resume_queue(s)
      apply_effects(s, paused, effects)
    end
  end

  # A started agent's next turn needs one of the machine's places
  # (`Ontic.Runtime.Places`). Without one the message waits, and it asks again.
  defp in_turn(s, input, core, effects) do
    next = Enum.find_value(effects, &next_message/1)

    if next == nil or s.placed? or not counted?(s, next) or owner_waits?(s, core, next) or
         Places.ask(s.session.id, if(s.core.turn_seq == 0, do: :new, else: :woken)) == :go,
       do: apply_effects(s, core, effects),
       else: hold_back(s, input)
  end

  defp next_message({:authorize_inbox, msg, _now}), do: msg
  defp next_message({:authorize_notices, msgs, _now}), do: Notices.lead(msgs)
  defp next_message({:record, {:turn_started, turn}}), do: turn
  defp next_message(_effect), do: nil

  # Every turn of a helper or a worker, and a chat's when an agent's message began it.
  defp counted?(%{session: %{kind: kind}}, _turn) when kind in [:helper, :worker], do: true

  defp counted?(%{session: %{kind: :chat}}, %{by: :peer} = turn),
    do: not scheduled_wake?(Map.get(turn, :via))

  defp counted?(_s, _turn), do: false

  defp owner_waits?(s, core, next),
    do: next.by == :owner or Enum.any?(s.core.queue ++ core.queue, &(&1.by == :owner))

  defp placed(%{placed?: was} = s) do
    turn = s.core.turn
    now = turn != nil and s.core.status != :waiting and counted?(s, turn)

    cond do
      now and not was -> Places.take(s.session.id)
      was and not now -> Places.give(s.session.id)
      true -> :ok
    end

    %{s | placed?: now}
  end

  defp defer(s, item) do
    %{schedule_resume_queue(s) | deferred: [item | s.deferred]}
  end

  defp schedule_resume_queue(%{resume_timer: ref} = s) when is_reference(ref), do: s

  defp schedule_resume_queue(s) do
    ref = Process.send_after(self(), :resume_queue, to_timeout(second: 1))
    %{s | resume_timer: ref}
  end

  defp cancel_resume_timer(%{resume_timer: ref} = s) when is_reference(ref) do
    Process.cancel_timer(ref)
    %{s | resume_timer: nil}
  end

  defp cancel_resume_timer(s), do: s

  defp dispatch?({:record, {:turn_started, _}}), do: true
  defp dispatch?({:record, {:status, :running, _}}), do: true
  defp dispatch?({:harness, {:approval, _, _, _}}), do: true
  defp dispatch?({:harness, {:prompt, _}}), do: true
  defp dispatch?({:authorize_patch, _, _, _}), do: true
  defp dispatch?({:authorize_inbox, _, _}), do: true
  defp dispatch?({:authorize_notices, _, _}), do: true
  defp dispatch?(_), do: false

  # A single input can finish a turn and start the next queued one. Only
  # announce the final state, including when the last hold clears later.
  defp apply_effects(s, core, effects) do
    next = placed(run_effects(effects, %{s | core: core}))
    seq = idle_worker_turn(next.core)
    if seq && seq != idle_worker_turn(s.core), do: broadcast(next, {:worker_idle, seq})
    keep_background(s, next)
    show_own_work(next, own_work(s.core), own_work(next.core))

    if next.core.status == :idle and s.core.status != :idle and
         s.session.kind in [:chat, :worker] and is_nil(s.session.thread_id) do
      Ontic.Workers.Server.reconcile(s.session.project_id)
    end

    if next.core.status == :idle and s.core.status != :idle and s.session.kind == :worker and
         Ontic.Workers.pending_starts_hint?() do
      Ontic.Workers.promote_async()
    end

    next
  end

  # An ended session has nothing left (`Records.end_row!/3` forgets it).
  defp keep_background(%{session: %{kind: kind, id: id}, core: old}, %{core: core})
       when kind in [:chat, :worker, :helper] do
    names = Background.names(core)
    if core.status != :ended and names != Background.names(old), do: Background.keep(id, names)
  end

  defp keep_background(_old, _next), do: :ok

  defp own_work(core), do: {Core.own_work?(core), Core.subagent_since(core)}

  # What the program goes on with after its turn, for `Presence.of/2`, with the
  # start of its newest subagent for `Ontic.Ops.Quiet`. The entry leaves with
  # this process.
  defp show_own_work(_s, same, same), do: :ok

  defp show_own_work(s, {true, _was}, {true, since}) do
    Registry.update_value(@registry, Presence.own_work_key(s.session.id), fn _was -> since end)
    :ok
  end

  defp show_own_work(s, _was, {works?, since}) do
    key = Presence.own_work_key(s.session.id)

    if works?,
      do: {:ok, _} = Registry.register(@registry, key, since),
      else: Registry.unregister(@registry, key)

    if s.core.status == :idle, do: Presence.announce(s.session)
  end

  defp idle_worker_turn(
         %{kind: :worker, status: :idle, turn: nil, queue: [], turn_seq: seq} = core
       )
       when seq > 0 do
    unless Core.idle_hold?(core), do: seq
  end

  defp idle_worker_turn(_core), do: nil

  defp with_open_chat(s, run, closed \\ &Function.identity/1)

  defp with_open_chat(%{session: %{kind: :chat, thread_id: id}} = s, run, closed)
       when is_binary(id) do
    Threads.with_turn_lock(id, fn ->
      if open_chat?(s.session), do: run.(), else: closed.(finish_archive(s))
    end)
  end

  defp with_open_chat(_s, run, _closed), do: run.()

  # Resolving one of several approvals leaves the status at :waiting.
  defp turn_effect?({:harness, _}), do: true
  defp turn_effect?({:record, {:status, _, _}}), do: true

  defp turn_effect?({:record, {kind, _}}) when kind in [:turn_started, :turn_ended, :mode],
    do: true

  defp turn_effect?({:authorize_patch, _, _, _}), do: true
  defp turn_effect?({:authorize_inbox, _, _}), do: true
  defp turn_effect?({:authorize_notices, _, _}), do: true
  defp turn_effect?(_), do: false

  defp open_chat?(session) do
    Repo.exists?(
      from s in SessionRow,
        join: t in Threads.Thread,
        on: t.id == s.thread_id,
        where: s.id == ^session.id and s.status != :ended and is_nil(t.archived_at)
    )
  end

  # The archiver owns presence. Close the original turn, not the queued one
  # Core would have dispatched, unless the timeout fallback already did so.
  defp finish_archive(s) do
    next =
      if SessionRow.ended?(Repo.reload!(s.session)) do
        finish(s)
      else
        {core, effects} = Core.handle(s.core, {:command, :close, DateTime.utc_now()})

        Enum.reduce(effects, %{s | core: core}, fn
          {:broadcast, {:status, :ended}}, state -> state
          other, state -> effect(other, state)
        end)
      end

    broadcast(next, {:status, :ended})
    next
  end

  # A restart must find either the waiting prompt or its open turn. Validate
  # command encoding inside the transaction BEFORE Inbox.take_sent! wipes text
  # so a harness rejection never deletes the queued prompt or wedges :running.
  defp run_effects([{:harness, {:prompt, original}}, {:deliver, id} | rest], s) do
    case Repo.transaction(fn ->
           with {:ok, after_commit} <- record_start!(s.session, rest),
                {:ok, encoded} <- encode_prompt(s, original) do
             {after_commit, encoded, Inbox.take_sent!(id)}
           else
             :already_ended -> Repo.rollback(:already_ended)
             {:error, reason} -> Repo.rollback({:command_error, reason})
           end
         end) do
      {:ok, {after_commit, encoded, row}} ->
        Inbox.broadcast_delivery(row)
        send_encoded_prompt(s, encoded, row, after_commit)

      {:error, :already_ended} ->
        stop_already_ended(s)

      {:error, {:command_error, reason}} ->
        Logger.error(
          "Harness #{s.session.harness} refused prompt for session #{s.session.id}: #{inspect(reason)}"
        )

        fail_transport(s, nil)
    end
  end

  defp run_effects([{:encoded_prompt, encoded, row} | rest], s) do
    send_encoded_prompt(s, encoded, row, rest)
  end

  defp run_effects([{:record, {:status, _, _} = status} | rest], s) do
    case Records.apply!(s.session, status) do
      :ok ->
        maybe_persist_stderr(s, status)
        run_effects(rest, s)

      :already_ended ->
        stop_already_ended(s)
    end
  end

  defp run_effects([next | rest], s), do: run_effects(rest, effect(next, s))

  defp run_effects([], s), do: s

  defp stop_already_ended(s) do
    stopped = finish(s)
    broadcast(stopped, {:status, :ended})
    stopped
  end

  defp record_start!(session, [
         {:record, {:status, _, _} = status},
         {:broadcast, {:status, _}} = notice | rest
       ]) do
    case Records.apply!(session, status) do
      :ok ->
        case record_start!(session, rest) do
          {:ok, after_commit} -> {:ok, [notice | after_commit]}
          :already_ended -> :already_ended
        end

      :already_ended ->
        :already_ended
    end
  end

  defp record_start!(session, [{:record, {:turn_started, _} = turn} | rest]) do
    Records.apply!(session, turn)
    {:ok, rest}
  end

  # `row` holds the text to put back when the program does not take the prompt:
  # one row, or the rows of notices that go together.
  defp prepare_claim(s, access, row) do
    {core, effects} = Core.handle(s.core, access)

    case Enum.split_while(effects, &match?({:disarm, _}, &1)) do
      {before, [{:harness, {:prompt, original}} | rest]} ->
        with {:ok, after_commit} <- record_start!(s.session, rest),
             {:ok, encoded} <- encode_prompt(%{s | core: core}, original) do
          {core, before ++ [{:encoded_prompt, encoded, row} | after_commit]}
        else
          :already_ended -> {:rollback, :already_ended}
          {:error, reason} -> {:rollback, {:command_error, reason}}
        end

      {_, [{:refuse_side_chat, _} | _]} ->
        {core, effects}
    end
  end

  defp encode_prompt(s, original) do
    skills =
      case s.hstate do
        %{skills: skills} when is_list(skills) -> skills
        _ -> []
      end

    {prompt, delivery} =
      Ontic.Context.TruthSet.prompt(s.session, original, s.truth_snapshot, skills)

    prompt = Ontic.Context.SiblingThreads.add(prompt, s.session, skills)
    prompt = Ontic.Context.ChildThreads.add(prompt, s.session, s.core.turn_seq, skills)
    prompt = Ontic.Context.LeadElsewhere.add(prompt, s.session, s.core.turn_seq, skills)
    prompt = Ontic.Family.tell(prompt, s.session, s.core.turn_seq, skills)

    prompt = Map.put(prompt, :turn_seq, s.core.turn_seq)

    case s.module.command({:prompt, prompt}, s.hstate) do
      {:write, data, hstate} ->
        pending =
          if delivery do
            queued? = IO.iodata_length(data) == 0
            {s.core.turn_seq, queued?, delivery}
          end

        snapshot = if delivery, do: s.truth_snapshot, else: nil
        {:ok, {data, hstate, pending, snapshot, {prompt.turn_seq, prompt.context}}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp send_encoded_prompt(s, {data, hstate, pending, snapshot, sent}, row, after_commit) do
    s = %{s | hstate: hstate, pending_brief: pending, truth_snapshot: snapshot}

    with {:ok, s} <- guard(s),
         {:ok, next} <- send_stdin_checked(s, data) do
      next = next |> sync_skills_timer() |> save_layers(sent)
      run_effects(after_commit, next)
    else
      {:halt, why} ->
        halt_turn(s, why, row)

      {:error, next} ->
        Logger.error(
          "Harness stdin write failed on prompt for session #{s.session.id}; ending session to recover"
        )

        fail_transport(next, row)
    end
  end

  # agy runs a call when its hook is gone, and reads its hooks once for each turn. So before a
  # turn of a session with its own servers, Ontic looks whether the hook still stands. If not,
  # they are off from this turn on and the hook is back under a new name
  # (ontic.runtime.own_servers.antigravity_hook). With no hook, or with a server in the place
  # of Ontic's, the turn does not start. `woken/2` looks where agy reads its hooks again.
  defp guard(%{launch: %{harness: :antigravity, own_servers: own} = launch} = s) do
    case OwnServers.Antigravity.taken(launch) do
      [] -> if match?(%{on?: true}, own), do: guard_hook(s), else: {:ok, s}
      taken -> {:halt, OwnServers.Antigravity.taken_text(taken)}
    end
  end

  defp guard(s) do
    look_again(s)
    {:ok, s}
  end

  defp guard_hook(%{launch: launch} = s) do
    hook = Hook.renew(launch.hook)

    cond do
      OwnServers.Antigravity.guarded?(launch) ->
        look_again(s)
        {:ok, s}

      Hook.write(hook) == :ok ->
        send(self(), :own_servers_off)
        {:ok, drop_own_servers(%{s | launch: %{launch | hook: hook}})}

      true ->
        {:halt, @hook_changed <> " Ontic could not put the hook back."}
    end
  end

  # No program says that the settings of its servers changed. So Ontic looks at them before each
  # turn, when something wakes agy within one, and before Run free lets what waits run. With the
  # switch off it reads nothing.
  defp look_again(s, reported \\ %{})

  defp look_again(%{launch: %{own_servers: %{on?: true}} = launch} = s, reported) do
    changed = Allowances.checked(s.session.id, launch, reported)
    if changed != [], do: send(self(), {:own_servers_changed, changed})
    :ok
  end

  defp look_again(_s, _reported), do: :ok

  # A timer or a background command that ended wakes agy within its prompt, and then it reads
  # its hooks again. It says so just before. For a loop it says nothing, so there only
  # `unasked_call/2` finds a call.
  defp woken(%{launch: %{harness: :antigravity, own_servers: %{on?: true}}} = s, {:job_done, job})
       when not is_map_key(job, :status) or job.status in [:completed, :failed] do
    cond do
      s.finished? ->
        s

      OwnServers.Antigravity.guarded?(s.launch) ->
        look_again(s)
        s

      true ->
        stop_own_servers(s, @hook_changed)
    end
  end

  defp woken(s, _event), do: s

  # A call to one of the program's own servers ran and nobody asked the gate
  # (ontic.runtime.own_servers.unasked). One that was under way when Ontic stopped the turn
  # only shows. One that comes after that means the program cannot be held, so it ends.
  defp unasked_call(s, name) do
    ran = "#{name} ran without asking Ontic."

    cond do
      match?(%{on?: true}, s.launch.own_servers) -> stop_own_servers(s, ran)
      s.core.turn != nil and s.core.turn.cancel != nil -> say_error(s, ran)
      true -> end_unheld(s, ran <> " It is not the first time in this session.")
    end
  end

  defp stop_own_servers(s, why) do
    hook = Hook.renew(s.launch.hook)

    if Hook.write(hook) == :ok do
      %{s | launch: %{s.launch | hook: hook}}
      |> drop_own_servers()
      |> say_error(own_servers_off(why) <> " Ontic stopped this turn.")
      |> input({:command, {:stop, :turn_error}, DateTime.utc_now()})
    else
      end_unheld(s, why <> " Ontic could not put the hook back that makes Antigravity ask.")
    end
  end

  defp end_unheld(s, why) do
    s
    |> say_error(why <> " So the session ends. The next message starts it again.")
    |> input({:exit, %{status: nil, reason: :error}, DateTime.utc_now()})
  end

  defp own_servers_off(why) do
    why <>
      " Your MCP servers are off for the rest of this session, and Ontic wrote its hook " <>
      "again. A new session has your servers again."
  end

  defp say_error(s, text), do: say(s, text, :error)

  defp say(s, text, severity),
    do: input(s, {:event, {:notice, %{text: text, severity: severity}}, DateTime.utc_now()})

  defp drop_own_servers(%{launch: launch} = s) do
    {:write, [], hstate} = s.module.command(:drop_own_servers, s.hstate)
    off = %{own_servers?: false, own_reads: %{}, own_sources: %{}}
    Rows.update(s.session.id, &Map.merge(&1, off))
    s = %{s | hstate: hstate, launch: put_in(launch.own_servers.on?, false)}
    status = Rows.mcp_status(s.session.id) || %{servers: []}
    publish_status(s, Map.update!(status, :servers, &Enum.reject(&1, fn one -> one[:own?] end)))
  end

  # The message waits for the next start, which makes the hook anew or says why it cannot.
  defp halt_turn(s, why, row) do
    if row, do: restore_inbox_row(row)

    s
    |> say_error(why <> " So this turn did not start, and the session ends.")
    |> input({:exit, %{status: nil, reason: :error}, DateTime.utc_now()})
  end

  # What the program was sent goes on record once it has it (ontic.evals.layers_saved).
  defp save_layers(s, {turn, context}) do
    instructions = if s.instructed?, do: [], else: SentLayers.instructions(s.launch)
    SentLayers.save(s.session.id, turn, instructions ++ SentLayers.context(context))
    %{s | instructed?: true}
  end

  defp restore_inbox_row(rows) when is_list(rows), do: Enum.each(rows, &restore_inbox_row/1)

  defp restore_inbox_row(%Inbox.Row{id: id, text: text}) when is_binary(text) do
    Repo.update_all(
      from(r in Inbox.Row, where: r.id == ^id),
      set: [delivered_at: nil, text: text, updated_at: DateTime.utc_now()]
    )

    :ok
  rescue
    _ -> :ok
  end

  defp restore_inbox_row(_row), do: :ok

  defp fail_transport(s, row) do
    if row, do: restore_inbox_row(row)
    input(s, {:exit, %{status: -1, reason: :crashed}, DateTime.utc_now()})
  end

  defp effect({:arm, :idle, ms, token}, s), do: arm_timer(cancel_idle_check(s), :idle, ms, token)
  defp effect({:arm, name, ms, token}, s), do: arm_timer(s, name, ms, token)

  defp effect({:disarm, :idle}, s), do: s |> cancel_idle_check() |> cancel_timer(:idle)
  defp effect({:disarm, name}, s), do: cancel_timer(s, name)

  defp effect({:harness, {:prompt, original}}, s) do
    case encode_prompt(s, original) do
      {:ok, {data, hstate, pending, snapshot, sent}} ->
        s = %{s | hstate: hstate, pending_brief: pending, truth_snapshot: snapshot}

        with {:ok, s} <- guard(s),
             {:ok, next} <- send_stdin_checked(s, data) do
          next |> sync_skills_timer() |> save_layers(sent)
        else
          {:halt, why} ->
            halt_turn(s, why, nil)

          {:error, next} ->
            Logger.error("Harness stdin write failed on prompt for session #{s.session.id}")
            fail_transport(next, nil)
        end

      {:error, reason} ->
        Logger.error(
          "Harness #{s.session.harness} refused prompt for session #{s.session.id}: #{inspect(reason)}"
        )

        fail_transport(s, nil)
    end
  end

  defp effect({:harness, {:approval, _, _, _} = command}, s) do
    case s.module.command(command, s.hstate) do
      {:write, data, hstate} ->
        case send_stdin_checked(%{s | hstate: hstate}, data) do
          {:ok, next} ->
            next

          {:error, next} ->
            Logger.error("Harness stdin write failed on approval for session #{s.session.id}")
            fail_transport(next, nil)
        end

      {:error, reason} ->
        Logger.error(
          "Harness #{s.session.harness} refused approval for session #{s.session.id}: #{inspect(reason)}"
        )

        fail_transport(s, nil)
    end
  end

  defp effect({:harness, command}, s) do
    case s.module.command(command, s.hstate) do
      {:write, data, hstate} ->
        send_stdin(%{s | hstate: hstate}, data)

      {:error, _reason} ->
        s
    end
  end

  # Both the live queue and restart replay drain here, before Core builds a prompt.
  defp effect({:authorize_patch, msg, hold_id, now}, s) do
    case Inbox.claim_patch!(s.session, msg.id, hold_id, fn ->
           row = Repo.get(Inbox.Row, msg.id)
           prepare_claim(s, {:patch_access, msg, true, now}, row)
         end) do
      false ->
        input(s, {:patch_access, msg, false, now})

      :already_ended ->
        stop_already_ended(s)

      {:error, :already_ended} ->
        stop_already_ended(s)

      {:error, {:command_error, reason}} ->
        Logger.error(
          "Harness #{s.session.harness} refused patch prompt for session #{s.session.id}: #{inspect(reason)}"
        )

        fail_transport(s, nil)

      {core, effects} ->
        run_effects(effects, %{s | core: core})
    end
  end

  defp effect({:authorize_inbox, msg, now}, s) do
    case Inbox.claim_for_turn!(s.session, msg, fn current ->
           row = %Inbox.Row{id: msg.id, text: current.text}
           prepare_claim(s, {:inbox_access, current, true, now}, row)
         end) do
      false ->
        input(s, {:inbox_access, msg, false, now})

      :already_ended ->
        stop_already_ended(s)

      {:error, :already_ended} ->
        stop_already_ended(s)

      {:error, {:command_error, reason}} ->
        Logger.error(
          "Harness #{s.session.harness} refused inbox prompt for session #{s.session.id}: #{inspect(reason)}"
        )

        fail_transport(s, nil)

      {core, effects} ->
        run_effects(effects, %{s | core: core})
    end
  end

  defp effect({:authorize_notices, msgs, now}, s) do
    case Inbox.claim_notices!(s.session, msgs, fn read ->
           rows = for msg <- read, do: %Inbox.Row{id: msg.id, text: msg.text}
           ids = Enum.map(read, & &1.id)
           refused = Enum.reject(msgs, &(&1.id in ids))
           prepare_claim(s, {:notices_access, read, refused, now}, rows)
         end) do
      false ->
        input(s, {:notices_access, [], msgs, now})

      :already_ended ->
        stop_already_ended(s)

      {:error, :already_ended} ->
        stop_already_ended(s)

      {:error, {:command_error, reason}} ->
        Logger.error(
          "Harness #{s.session.harness} refused notices for session #{s.session.id}: #{inspect(reason)}"
        )

        fail_transport(s, nil)

      {core, effects} ->
        run_effects(effects, %{s | core: core})
    end
  end

  # Delivered only once the harness says the agent read it (`steer_result/3`).
  defp effect({:steer, msg, seq}, s) do
    prompt =
      s.session
      |> Inbox.addressed(msg)
      |> Map.take([:message_id, :text, :attachments])
      |> Map.merge(%{context: nil, turn_seq: seq})

    with {:write, data, hstate} <- s.module.command({:steer, prompt}, s.hstate),
         :ok <- write_stdin(s, IO.iodata_to_binary(data)) do
      %{s | hstate: hstate}
    else
      _ -> %{s | core: Core.unsteer(s.core, msg.message_id)}
    end
  end

  defp effect({:refuse_side_chat, inbox_id}, s) do
    Inbox.refuse_side_chat!(inbox_id)
    s
  end

  # Core records a status before it broadcasts it, so a page that reads the
  # thread rows on the announcement finds the new status.
  defp effect({:broadcast, {:status, _status} = payload}, s) do
    Phoenix.PubSub.broadcast(Ontic.PubSub, topic(s.session.id), {:session, s.session.id, payload})
    Presence.announce(s.session)
    s
  end

  defp effect({:broadcast, {:event, stamped} = payload}, s) do
    Phoenix.PubSub.broadcast(Ontic.PubSub, topic(s.session.id), {:session, s.session.id, payload})
    %{s | recent_events: record_recent_event(s.recent_events, stamped)}
  end

  defp effect({:broadcast, payload}, s) do
    Phoenix.PubSub.broadcast(Ontic.PubSub, topic(s.session.id), {:session, s.session.id, payload})
    s
  end

  defp effect({:record, {:pointer, %{} = info}}, s) do
    Records.apply!(s.session, {:pointer, Map.put_new(info, :home, s.launch.profile_home)})

    case info do
      %{mcp: %{foreign: foreign}} when is_list(foreign) -> put_foreign(s, foreign)
      _ -> s
    end
  end

  # The gate reads the mode from the row, so a live pick or a drop changes
  # its answers from the next call (ontic.runtime.floor.run_free_no_floor).
  # On Ask me no Allow once from before counts for a local own server, and on Run free no
  # hold of one is left to wait (ontic.runtime.own_servers.run_free).
  defp effect({:record, {:mode, mode}} = record, s) do
    free? = Gate.run_free?(%{mode: mode})
    if free?, do: look_again(s), else: Ontic.Holds.end_allowances(s.session.id)
    Rows.update(s.session.id, &Map.put(&1, :mode, mode))
    Records.apply!(s.session, elem(record, 1))
    if free?, do: Asks.run_free(s.session.id)
    s
  end

  defp effect({:record, {:runs, _runs} = record}, s) do
    Records.apply!(s.session, record)
    broadcast(s, :switched)
    s
  end

  defp effect({:record, {:foreign_servers, foreign}} = record, s) do
    Records.apply!(s.session, elem(record, 1))
    put_foreign(s, foreign)
  end

  defp effect({:turn_checks, %{seq: seq, events: events, calls: calls}}, s) do
    report = Turns.check(s.session, seq, events, calls)

    Phoenix.PubSub.broadcast(
      Ontic.PubSub,
      topic(s.session.id),
      {:session, s.session.id, {:turn_report, report}}
    )

    %{s | pending_brief: nil, said: LeftWaiting.said(s.session, events)}
  rescue
    error ->
      Logger.error("turn checks failed for session #{s.session.id}: #{Exception.message(error)}")
      %{s | pending_brief: nil, said: nil}
  end

  # A turn that was stopped or broke says nothing to the owner.
  defp effect({:record, {:turn_ended, %{stop_reason: "end_turn", seq: seq}} = record}, s) do
    Records.apply!(s.session, record)
    LeftWaiting.turn_ended(s.session, seq, s.said)
    %{s | said: nil}
  end

  defp effect({:record, {:turn_ended, %{stop_reason: stop} = turn} = record}, s)
       when stop in ["turn_error", "context_exhausted", "hung", "max_turn_requests", "no_text"] do
    Logger.warning(
      "Session #{s.session.id} (#{s.session.kind}) turn #{turn.seq} ended with stop_reason=#{stop}"
    )

    Records.apply!(s.session, record)
    s
  end

  defp effect({:record, record}, s) do
    Records.apply!(s.session, record)
    maybe_persist_stderr(s, record)
    s
  end

  defp effect({:withdraw_asks, request_ids}, s) do
    Holds.withdraw_asks(s.session.id, request_ids)
    s
  end

  defp effect({:answer_asks, request_ids}, s) do
    case Asks.gate_answer(s.session.id, request_ids) do
      [] -> s
      answers -> input(s, {:command, {:gate_answers, answers}, DateTime.utc_now()})
    end
  end

  defp effect({:publish, {:commands, %{entries: entries}}}, s) do
    catalog = Ontic.Commands.catalog(entries, pins: s.launch.skills || [])
    Rows.put_commands(s.session.id, s.session.agent_id, catalog)
    broadcast(s, {:commands, catalog})
    s
  end

  # What the harness reported it offers goes to the models catalog under
  # the session's harness and profile (ontic.helpers.models_catalog).
  defp effect({:publish, {:models, %{entries: entries} = models}}, s) do
    Ontic.Harness.Models.Catalog.put(s.session.harness, s.session.profile, entries,
      keep_defaults: Map.get(models, :keep_defaults, false)
    )

    s
  end

  defp effect({:publish, {:command, command}}, s) do
    Rows.put_turn_command(s.session.id, command)
    broadcast(s, {:command, command})
    s
  end

  defp effect({:publish, {:mcp_status, status}}, s),
    do: publish_status(%{s | mcp_refresh: nil}, Map.delete(status, :refresh))

  defp effect({:rotate, reason}, s) do
    if not s.finished? do
      session_id = s.session.id
      callers = s.test_callers

      Task.Supervisor.start_child(Ontic.Ops.Health.Tasks, fn ->
        Ontic.Env.adopt_callers(callers)

        case Ontic.Runtime.rotate_session(session_id, trigger: reason, prewarm: true) do
          {:ok, %{next_session_id: next_id}} ->
            Logger.info(
              "Ontic.Runtime.Session: auto-rotated session #{session_id} (#{reason}) -> #{inspect(next_id)}"
            )

          {:error, err} ->
            Logger.warning(
              "Ontic.Runtime.Session: auto-rotate failed for session #{session_id} (#{reason}): #{inspect(err)}"
            )
        end
      end)
    end

    s
  end

  defp effect(:stop, s), do: finish(s)

  defp publish_status(s, status) do
    status = if s.ontic_seen?, do: Map.update!(status, :servers, &ontic_connected/1), else: status

    status =
      if Desktop.by_command?(status.servers), do: Map.put(status, :desktop?, true), else: status

    Rows.put_mcp_status(s.session.id, status)
    put_own_servers(s, status)
    broadcast(s, {:mcp_status, Rows.mcp_status(s.session.id) || status})
    s
  end

  defp ontic_connected(servers) do
    Enum.map(servers, fn
      %{name: "ontic", status: :configured} = server -> %{server | status: :connected}
      server -> server
    end)
  end

  defp broadcast(s, payload),
    do:
      Phoenix.PubSub.broadcast(
        Ontic.PubSub,
        topic(s.session.id),
        {:session, s.session.id, payload}
      )

  # Which tools of the program's own servers only read, and where each server comes
  # from, for the gate (ontic.runtime.own_servers.asks, .local).
  defp put_own_servers(%{launch: %{own_servers: %{on?: true}}} = s, status) do
    own = for %{own?: true} = server <- status.servers, do: server
    reads = Map.new(own, &{&1.name, &1.reads})
    sources = Map.new(own, &{&1.name, &1[:source]})
    look_again(s, %{own_reads: reads, own_sources: sources})
  end

  defp put_own_servers(_s, _status), do: :ok

  defp put_foreign(s, foreign) do
    Rows.update(s.session.id, &Map.put(&1, :foreign, foreign))
    s
  end

  # The session's gate context (Ontic.Runtime.Gate.context/1) with its mode,
  # its ids, its pid and the hash of its bearer.
  defp gate_row(session, launch, side_project, test_callers) do
    env = for {k, v} <- launch.env, is_binary(v), into: %{}, do: {k, v}

    [
      cwd: launch.cwd,
      worktree: session.worktree,
      workdir: launch.cwd,
      tmpdir: env["TMPDIR"] || System.get_env("TMPDIR") || System.tmp_dir!(),
      home: env["HOME"] || Ontic.Paths.home(),
      ticket: session.ticket_ref,
      mounts: launch.mcpd_mounts || [],
      foreign: session.foreign_servers || [],
      domain: session.domain,
      mcpd_tools: Policy.snapshot(),
      autonomy: Map.get(launch, :autonomy) || Ontic.Autonomy.defaults(),
      mode: launch.permission,
      own_servers?: match?(%{on?: true}, launch.own_servers)
    ]
    |> then(fn opts ->
      project = side_project || gate_project(session.project_id)

      if project,
        do: [{:shared, Ontic.Paths.shared_dir(Ontic.Projects.Project.folder(project))} | opts],
        else: opts
    end)
    |> Gate.context()
    |> Map.merge(%{
      session_id: session.id,
      agent_id: session.agent_id,
      project_id: session.project_id,
      thread_id: session.thread_id,
      kind: session.kind,
      harness: session.harness,
      pid: self(),
      test_callers: test_callers,
      native?: launch.native?,
      native_mode: launch.permission,
      token_hash: McpToken.hash(env["ONTIC_MCP_TOKEN"] || "")
    })
  end

  defp gate_project(nil), do: nil
  defp gate_project(id), do: Ontic.Projects.get(id, as: :owner)

  defp arm_timer(s, name, ms, token) do
    s = cancel_timer(s, name)
    ref = Process.send_after(self(), {:timer, name, token}, ms)
    %{s | timers: Map.put(s.timers, name, ref)}
  end

  defp cancel_timer(s, name) do
    case Map.pop(s.timers, name) do
      {nil, _} ->
        s

      {ref, timers} ->
        Process.cancel_timer(ref)
        %{s | timers: timers}
    end
  end

  ## The end

  # The key is freed last, so no new session under it starts while this
  # one's harness, bearer or escaped children are still live.
  defp finish(s) do
    s = s |> cancel_idle_check() |> cancel_resume_timer() |> cancel_skills_timer()
    below = below(s)
    stop_process(s)
    kill_group(s)
    Tokens.revoke(s.session.id)
    Rows.close(s.session.id)
    Asks.settle([s.session.id])
    Asks.withdraw_messages(s.session.id)
    delete_mcp_config(s.launch.mcp_config)
    if s.launch.hook, do: Hook.delete(s.session.id)
    Reaper.reap(s.session.id, s.launch.cwd, below)
    SessionTmp.delete(s.session.id)
    Enum.each(Map.values(s.timers), &Process.cancel_timer/1)

    if match?({:worker, _}, s.key),
      do: Registry.unregister(@registry, {:mcpd_session, s.session.id})

    Registry.unregister(@registry, s.registry_key || s.key)
    Ontic.Env.unregister_session_callers(s.session.id)
    close_mcpd(s.session.id, s.launch.mcpd[:jti])
    %{s | finished?: true, timers: %{}}
  end

  defp close_mcpd(_sid, nil), do: :ok

  defp close_mcpd(sid, jti) do
    body = %{"boot_id" => Ontic.Application.boot_id(), "jti" => jti}

    case Task.Supervisor.start_child(SessionTasks, fn -> close_mcpd_with_deadline(sid, body) end) do
      {:ok, _pid} -> :ok
      {:error, _reason} -> Poller.mark_sessions_dirty()
    end
  end

  defp close_mcpd_with_deadline(sid, body) do
    task =
      Task.Supervisor.async_nolink(SessionTasks, fn ->
        Client.close_session(sid, body, Poller.client())
      end)

    case Task.yield(task, @close_timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, {:ok, %{"ok" => true}}} -> :ok
      _failure -> Poller.mark_sessions_dirty()
    end
  end

  # Read while the harness lives: its children lose their parent with it.
  defp below(%{exited?: false, os_pid: os_pid} = s) when is_integer(os_pid),
    do: Reaper.below(s.session.id, os_pid)

  defp below(_s), do: %{}

  # erlexec sends the group SIGTERM, then SIGKILL after three seconds, so a
  # harness can save its conversation.
  defp stop_process(%{exited?: true}), do: :ok

  defp stop_process(%{os_pid: os_pid, exec_pid: exec_pid}) do
    Ontic.Ops.Cmd.stop(os_pid)

    receive do
      {:EXIT, ^exec_pid, _reason} -> :ok
    after
      4_000 -> :ok
    end
  end

  # Recovery goes on with the turn on what the owner picked while it ran.
  defp shut_down(s) do
    stopped = shut(s)
    if runs = s.core.pick, do: Records.apply!(s.session, {:runs, runs})
    stopped
  end

  defp shut(s) do
    s = s |> cancel_idle_check() |> cancel_resume_timer() |> cancel_skills_timer()
    Rows.close(s.session.id)
    Ontic.Env.unregister_session_callers(s.session.id)
    stop_group(s)
  end

  defp stop_group(%{exited?: true}), do: :ok

  defp stop_group(%{os_pid: os_pid}), do: Ontic.Ops.Cmd.stop(os_pid)

  # SIGKILL to whatever is left in the harness's process group.
  defp kill_group(%{os_pid: os_pid}) when is_integer(os_pid) do
    Ontic.Ops.Cmd.kill_group(os_pid)
    :ok
  end

  defp kill_group(_s), do: :ok

  defp reply(%{finished?: true} = s, value), do: {:stop, :normal, value, s}
  defp reply(%{core: %{status: :idle}} = s, value), do: {:reply, value, s, :hibernate}
  defp reply(s, value), do: {:reply, value, s}

  defp noreply(%{finished?: true} = s), do: {:stop, :normal, s}
  defp noreply(%{core: %{status: :idle}} = s), do: {:noreply, s, :hibernate}
  defp noreply(s), do: {:noreply, s}

  ## The process

  defp exec(launch, module) do
    argv = Launch.command(launch, module.argv(launch))

    opts = [
      :stdin,
      {:stdout, self()},
      {:stderr, self()},
      :kill_group,
      {:group, 0},
      {:kill_timeout, 3},
      {:cd, launch.cwd},
      {:env, Ontic.Runtime.ChildEnv.scrub_exec_env(launch.env)}
    ]

    case :exec.run_link(argv, opts) do
      {:ok, exec_pid, os_pid} -> {:ok, exec_pid, os_pid}
      {:error, reason} -> {:error, {:exec, reason}}
    end
  end

  # Until a harness's stage lands its module, its sessions fail to start
  # with a reason rather than a crash.
  defp check_module(module) do
    if Code.ensure_loaded?(module) and function_exported?(module, :handle_line, 2),
      do: :ok,
      else: {:error, {:no_harness_module, module}}
  end

  defp check_executable(path) do
    case File.stat(path) do
      {:ok, %File.Stat{type: :regular, mode: mode}} when Bitwise.band(mode, 0o111) != 0 -> :ok
      {:ok, _stat} -> {:error, {:not_executable, path}}
      {:error, reason} -> {:error, {reason, path}}
    end
  end

  defp append_stderr(s, chunk) do
    tail = s.stderr <> chunk
    skip = max(byte_size(tail) - @stderr_tail, 0)
    %{s | stderr: binary_part(tail, skip, byte_size(tail) - skip)}
  end

  # A harness that refuses a session outside a turn writes nothing to stderr, so its
  # reason is kept there, and the log and workers.read show why the session ended.
  defp keep_refusal(%{core: %{turn: nil}} = s, {:turn_failed, %{detail: "" <> detail}}),
    do: append_stderr(s, "\n" <> detail)

  defp keep_refusal(s, _event), do: s

  defp maybe_persist_stderr(s, {:status, :ended, %{end_reason: reason}})
       when reason in @stderr_end_reasons do
    raw = s.stderr |> utf8_tail(@stderr_persist_bytes) |> String.trim()

    if raw != "" do
      case screen_stderr(raw) do
        {:ok, screened} when screened != "" ->
          Logger.warning(
            "Session #{s.session.id} (#{s.session.kind}, #{s.session.harness}) ended with #{reason}; stderr tail:\n#{screened}"
          )

          Repo.update_all(
            from(row in SessionRow, where: row.id == ^s.session.id),
            set: [stderr_tail: screened, updated_at: DateTime.utc_now()]
          )

        _ ->
          Logger.warning(
            "Session #{s.session.id} (#{s.session.kind}, #{s.session.harness}) ended with #{reason} (stderr omitted because secret screening failed)"
          )
      end
    end

    :ok
  end

  defp maybe_persist_stderr(_s, _record), do: :ok

  defp screen_stderr(text) do
    case Ontic.Secrets.screen(text) do
      :clean -> {:ok, text}
      {:found, findings} -> {:ok, Ontic.Secrets.redact(text, findings)}
      {:error, _} -> :error
    end
  end

  defp sync_skills_timer(%{finished?: true} = s), do: cancel_skills_timer(s)

  defp sync_skills_timer(s) do
    if function_exported?(s.module, :skills_timeout_ms, 1) do
      case s.module.skills_timeout_ms(s.hstate) do
        ms when is_integer(ms) ->
          case s.skills_timer do
            {_ref, _timer} ->
              s

            nil ->
              ref = make_ref()
              timer = Process.send_after(self(), {:skills_timeout, ref}, max(ms, 0))
              %{s | skills_timer: {ref, timer}}
          end

        nil ->
          cancel_skills_timer(s)
      end
    else
      s
    end
  end

  defp cancel_skills_timer(%{skills_timer: {_ref, timer}} = s) do
    Process.cancel_timer(timer)
    %{s | skills_timer: nil}
  end

  defp cancel_skills_timer(s), do: s

  defp recent_calls(core) do
    core.call_order
    |> Enum.take(@recent_calls_limit)
    |> Enum.reverse()
    |> Enum.flat_map(fn id ->
      case Map.get(core.calls, id) do
        nil ->
          []

        call ->
          [
            %{
              call_id: id,
              name: call[:name],
              status: call[:status],
              turn: call[:turn],
              started_at: call[:started_at],
              ended_at: call[:ended_at],
              args: summarize_call_input(call[:input]),
              output: summarize_call_output(call[:output]),
              truncated?: call[:truncated?] == true
            }
          ]
      end
    end)
  end

  defp summarize_call_input(nil), do: nil

  defp summarize_call_input(%{} = input) do
    summary =
      cond do
        is_binary(input["command"]) ->
          input["command"]

        is_binary(input["cmd"]) ->
          input["cmd"]

        is_binary(input["pattern"]) ->
          if is_binary(input["path"]),
            do: "#{input["pattern"]} in #{input["path"]}",
            else: input["pattern"]

        is_binary(input["file_path"]) ->
          input["file_path"]

        is_binary(input["path"]) ->
          input["path"]

        is_binary(input["query"]) ->
          input["query"]

        map_size(input) == 0 ->
          nil

        true ->
          case Jason.encode(input) do
            {:ok, encoded} -> encoded
            _ -> inspect(input, limit: 20, printable_limit: @call_arg_cap)
          end
      end

    clip_text(summary, @call_arg_cap)
  end

  defp summarize_call_input(other) when is_binary(other), do: clip_text(other, @call_arg_cap)
  defp summarize_call_input(_other), do: nil

  defp summarize_call_output(nil), do: nil

  defp summarize_call_output(output) when is_binary(output) do
    trimmed = output |> String.replace_invalid() |> String.trim()
    if trimmed == "", do: nil, else: utf8_tail(trimmed, @call_output_cap)
  end

  defp summarize_call_output(_other), do: nil

  defp clip_text(nil, _max), do: nil

  defp clip_text(text, max) when is_binary(text) do
    trimmed = text |> String.replace_invalid() |> String.trim()

    cond do
      trimmed == "" -> nil
      String.length(trimmed) > max -> String.slice(trimmed, 0, max - 1) <> "…"
      true -> trimmed
    end
  end

  defp utf8_tail("", _max_bytes), do: ""

  defp utf8_tail(text, max_bytes) when byte_size(text) <= max_bytes do
    String.replace_invalid(text)
  end

  defp utf8_tail(text, max_bytes) do
    skip = byte_size(text) - max_bytes

    text
    |> binary_part(skip, max_bytes)
    |> drop_leading_utf8_continuations()
    |> String.replace_invalid()
  end

  defp drop_leading_utf8_continuations(<<byte, rest::binary>>) when byte >= 0x80 and byte <= 0xBF,
    do: drop_leading_utf8_continuations(rest)

  defp drop_leading_utf8_continuations(bin), do: bin

  defp maybe_retry_setpgid(%{stdout_seen?: false, setpgid_retried?: false} = s, 1) do
    s = drain_stderr(s, s.os_pid, 15)

    if String.contains?(s.stderr, @setpgid_eperm) do
      with_open_chat(
        %{s | exited?: true},
        fn ->
          case exec(s.launch, s.module) do
            {:ok, exec_pid, os_pid} ->
              writes = Enum.reverse(s.pre_exec_writes)

              Registry.update_value(@registry, {:harness_process, s.session.id}, fn _ ->
                os_pid
              end)

              retried = %{
                s
                | exec_pid: exec_pid,
                  os_pid: os_pid,
                  stderr: "",
                  setpgid_retried?: true,
                  pre_exec_writes: []
              }

              {:handled, Enum.reduce(writes, retried, &send_stdin(&2, &1))}

            {:error, _reason} ->
              {:done, %{s | setpgid_retried?: true}}
          end
        end,
        &{:handled, &1}
      )
    else
      {:done, s}
    end
  end

  defp maybe_retry_setpgid(s, _status), do: {:done, s}

  defp drain_stderr(s, os_pid, wait_ms) do
    receive do
      {:stderr, ^os_pid, chunk} -> drain_stderr(append_stderr(s, chunk), os_pid, 0)
    after
      wait_ms -> s
    end
  end

  defp drain_exit_streams(%{finished?: true} = s, _os_pid), do: s

  defp drain_exit_streams(s, os_pid) do
    receive do
      {:stdout, ^os_pid, chunk} ->
        s = if s.stdout_seen?, do: s, else: %{s | stdout_seen?: true, pre_exec_writes: []}
        s |> read(chunk) |> drain_exit_streams(os_pid)

      {:stderr, ^os_pid, chunk} ->
        s |> append_stderr(chunk) |> drain_exit_streams(os_pid)
    after
      0 -> s
    end
  end

  defp flush_exit_buffer(%{finished?: true} = s), do: s
  defp flush_exit_buffer(%{buffer_size: 0} = s), do: s

  defp flush_exit_buffer(s) do
    trailing = IO.iodata_to_binary(s.buffer)
    s = %{s | buffer: [], buffer_size: 0}
    if trailing == "", do: s, else: line(s, trailing)
  end

  # Pass exec_pid so erlexec verifies the child is still live in exec_mon
  # instead of silently returning :ok on a dead integer os_pid.
  defp write_stdin(%{exec_pid: exec_pid}, bin) when is_pid(exec_pid) do
    if Process.alive?(exec_pid) do
      case :exec.send(exec_pid, bin) do
        :ok -> :ok
        _ -> :error
      end
    else
      :error
    end
  catch
    _kind, _reason -> :error
  end

  defp write_stdin(%{os_pid: os_pid}, bin) when is_integer(os_pid) do
    if :exec.pid(os_pid) == :undefined do
      :error
    else
      case :exec.send(os_pid, bin) do
        :ok -> :ok
        _ -> :error
      end
    end
  catch
    _kind, _reason -> :error
  end

  defp write_stdin(_s, _bin), do: :error

  defp send_stdin(s, data) do
    bin = IO.iodata_to_binary(data)

    sent = write_stdin(s, bin)

    s = if sent == :ok, do: record_brief(s, bin), else: s

    if s.stdout_seen? or s.setpgid_retried?,
      do: s,
      else: %{s | pre_exec_writes: [bin | s.pre_exec_writes]}
  end

  # Like send_stdin/2, but reports :error when a prompt/approval write fails
  # outside the pre-exec macOS setpgid retry window.
  defp send_stdin_checked(s, data) do
    bin = IO.iodata_to_binary(data)

    if bin == "" do
      {:ok, s}
    else
      case write_stdin(s, bin) do
        :ok ->
          s = record_brief(s, bin)

          next =
            if s.stdout_seen? or s.setpgid_retried?,
              do: s,
              else: %{s | pre_exec_writes: [bin | s.pre_exec_writes]}

          {:ok, next}

        _error ->
          if not s.stdout_seen? and not s.setpgid_retried? and is_pid(s.exec_pid) and
               Process.alive?(s.exec_pid) do
            {:ok, %{s | pre_exec_writes: [bin | s.pre_exec_writes]}}
          else
            {:error, s}
          end
      end
    end
  end

  # Codex and ACP can queue a prompt until their handshake completes.
  # A nonempty prompt write is already the harness's rendered command.
  # For queued prompts, ignore intervening handshake and control writes.
  defp record_brief(%{pending_brief: nil} = s, _bin), do: s

  defp record_brief(%{pending_brief: {seq, queued?, delivery}} = s, bin) do
    if not queued? or prompt_write?(bin) do
      Turns.Evidence.record(s.session.id, seq, :brief, delivery.sent)
      Turns.Evidence.record(s.session.id, seq, :retained, delivery.retained)
      %{s | pending_brief: nil, truth_snapshot: delivery.snapshot}
    else
      s
    end
  end

  defp prompt_write?(bin) do
    bin
    |> String.split("\n", trim: true)
    |> Enum.any?(fn line ->
      case Jason.decode(line) do
        {:ok, %{"method" => method}} when method in ["turn/start", "session/prompt"] -> true
        {:ok, %{"type" => "prompt"}} -> true
        _ -> false
      end
    end)
  end

  defp exit_status(:normal), do: 0

  # The low seven bits of the wait status hold the signal number.
  defp exit_status({:exit_status, raw}) do
    case :exec.status(raw) do
      {:status, status} -> status
      {:signal, _signal, _core} -> 128 + Bitwise.band(raw, 0x7F)
    end
  end

  defp exit_status(_reason), do: -1

  # The file goes in mode 0600 before it holds anything, so the bearer is
  # never readable by another user, even for an instant.
  defp write_mcp_config(nil), do: :ok

  defp write_mcp_config(%{path: path, contents: contents}) do
    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(path, ""),
         :ok <- File.chmod(path, 0o600) do
      File.write(path, contents)
    end
  end

  defp delete_mcp_config(nil), do: :ok
  defp delete_mcp_config(%{path: path}), do: File.rm(path) |> then(fn _ -> :ok end)

  defp line_cap do
    Ontic.Env.get(__MODULE__, []) |> Keyword.get(:line_cap, @line_cap)
  end

  @recent_events_cap 120
  @recent_text_cap 2_000

  defp record_recent_event(
         [%{event: {:text_delta, %{text: prev} = pmeta}} = head | rest],
         %{seq: seq, at: at, event: {:text_delta, %{text: chunk}}}
       )
       when is_binary(prev) and is_binary(chunk) do
    combined = prev <> chunk

    clipped =
      if byte_size(combined) > @recent_text_cap,
        do: utf8_tail(combined, @recent_text_cap),
        else: combined

    [%{head | seq: seq, at: at, event: {:text_delta, %{pmeta | text: clipped}}} | rest]
  end

  defp record_recent_event(events, stamped) do
    [stamped | events] |> Enum.take(@recent_events_cap)
  end
end
