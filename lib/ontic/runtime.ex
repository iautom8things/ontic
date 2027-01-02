defmodule Ontic.Runtime do
  @moduledoc """
  Starts and drives sessions. `start_session/2` is the only launch path
  (ontic.decision.one_launch_path): no other code starts a session process
  under `Ontic.Runtime.SessionSupervisor`.

  The rest of the API talks to a live session by id: `send_message/3`,
  `send_system/2`, `stop_turn/1`, `send_now/2`, `answer/4`,
  `answer_waiting/4`, `permission_mode/2`, `work/2`, `end_session/1`,
  `close/1` and `switch_harness/1`.
  """
  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ontic.{Agents, Context, Domains, Harness, Repo, Worktrees}
  alias Ontic.Agents.{Agent, Rest, Version}
  alias Ontic.Evals.StandIns
  alias Ontic.Harness.{Codex, Models}
  alias Ontic.Mcpd.Keys
  alias Ontic.Ontology.Impact
  alias Ontic.Projects.Project
  alias Ontic.Runtime.{Asks, Inbox, Launch, Reaper, Recovery, Records, SessionTmp}
  alias Ontic.Runtime.Gate.Normalize
  alias Ontic.Runtime.Gate.Rows, as: GateRows
  alias Ontic.Runtime.Session, as: SessionProcess
  alias Ontic.Sessions.{Session, Turn}
  alias Ontic.Threads.{Place, Thread}
  alias Ontic.Tools.Tokens

  @registry Ontic.Runtime.Registry
  @supervisor Ontic.Runtime.SessionSupervisor

  # The ends the next session resumes after (ontic.runtime.session.req.handoff):
  # the idle reap, the ends that leave a handoff, and a switch that kept the
  # harness and profile (a model or effort pick). After restarted, ended_by_owner,
  # finished or error the next session starts fresh; route/5 resumes after
  # harness_switched only on the same harness, profile and agent, and on Codex
  # the same tier.
  @resume_after ~w(idle crashed hung host_restarted quota login_expired harness_switched)a

  @updating "Ontic is restarting for an update. Try again shortly."
  @preparing "This machine is being prepared for teardown, so nothing new starts here."

  @doc """
  Starts a session of `agent` (a struct, id or slug), the only launch path
  (ontic.decision.one_launch_path). Callers: a chat thread on composer
  focus, on the chief's mount and on a first message (C4a, C4b), workers
  (F), helpers (`Ontic.Helpers`), evals (V), backfill extractors (E1),
  quota Retry (D2) and `Ontic.Runtime.Recovery`.

  In order, it:

    1. returns the live session's id when the key is live: `{:chat,
       agent_id}`, `{:thread, thread_id}` or `{:worker, ticket_ref}`. Two racing calls take a lock
       on the key, so one launches and the other gets its id. Resuming an
       ended row while the key has a row still live in the record answers
       `{:error, :live}` and writes nothing;
    2. on a profile the owner turned off (`Ontic.Domains.refusal/1`),
       returns `{:error, {:refused, why}}`, having written nothing. Marks
       refuse nothing here: whoever picked the login answered for it;
    3. writes the `sessions` row (or reuses the one it resumes), issues the
       MCP bearer and builds the launch (`Ontic.Runtime.Launch.build/3`);
    4. starts the session process, which starts the harness.

  A failure after the bearer is issued revokes it, ends the row as error,
  frees the key and leaves no harness process.

  A chat or worker session continues its previous one where it can: a row
  that is still live in the record (an idle session Recovery left) resumes
  in place when the harness module's `resumable?/1` says it can, and
  otherwise ends as idle so a fresh session starts; after an idle end, a crash, hang, restart, quota or expired
  login the new row resumes the old harness session by id when the harness
  module's `resumable?/1` says it can. A conversation that began before its agent
  was renamed never resumes (`Ontic.Operator.before_rename?/1`). After End session, a close, a
  harness switch or an error, and when the harness cannot resume, the
  session starts fresh, and its first prompt carries the context block,
  with the handoff after a crash, hang, restart, quota or expired login.

  A helper asked for starts fresh with the context block, like an
  extractor or an eval, and never continues another helper's session. Its
  own session continues in its own row: Recovery's relaunch reopens it in
  place as any row still live in the record, and the reader's Resume
  reopens an ended one in place too, on the version, model and permission
  it ran, so the helper keeps one id and its thread at /chat/<id> keeps its
  link. Its key is `{:session, id}`, locked like a chat's on a resume. An Antigravity
  chat or helper in an Ontic workdir gets its hidden skills merged into
  `.agents/skills.json` before it starts.

  A `/btw` side chat (`:side_chat`, `Ontic.Runtime.SideChat`) takes the
  conversation it sits beside as `:side_of`: a project or standalone
  thread, or a chat agent's canonical chat (the agent itself). It starts
  fresh for that thread's project or the agent's own (none for the chief of
  staff), on the thread's or the agent's current profile when it runs on
  Claude, else on a Claude profile installed here in its domain, else on
  the thread's or the agent's own harness. On Claude it runs with no
  harness tools, elsewhere in Ask, and always with the reads that write
  nothing. Its row carries neither `thread_id` nor
  `parent_session_id`. Every lookup of a canonical chat's sessions reads
  `kind: :chat` only, so a side chat beside it is never taken for it.

  Options: `:kind` (`:chat`, `:worker`, `:helper`, `:extractor`, `:eval`
  or `:side_chat`), `:effort` (the effort level to run at, stored on the row;
  without it a project thread runs its own pick and any other session its
  version's, and a level the harness does not take runs at its default),
  `:ticket_ref`, `:worktree` and `:project` (the project whose board holds
  the ticket, in place of the template's none) for a worker, and `:domain`
  for a worker whose repo no project owns: the rule reads it where there is
  no project, and a resume reads it from the worker's row,
  `:parent_session_id` (the session that started it, for a session that
  does not resume another by id), `:profile` and `:harness`
  to run on another profile (quota Retry), `:model` for the model to run
  there when the harness differs from the definition's, `:resume` (a
  session row: one still live in the record resumes in place on the
  version it ran, from Recovery; an ended one starts a new row on the
  agent's current version that resumes its harness session by id whatever
  its end reason, from the session reader's Resume; a helper's row reopens
  in place either way, and one its harness can no longer resume starts
  nothing and answers `{:error, :not_resumable}`), `:permission` (`:run_free` or `:ask`, in place
  of the definition's, as a helper takes its parent's; the row keeps it as
  its mode, and a helper resumed runs in the mode its row holds), `:limits` (per-session timer limits in ms) and
  `:line_cap` (bytes), and `:thread_id` for a chat in one of its project's
  threads (`Ontic.Threads`): it runs under `{:thread, thread_id}` in the
  thread's own workdir, each pick resolving resume, then these options,
  then the thread, then the definition, and its row keeps the mode it runs
  in, and `:council` (`%{id:, topic:, role:, position:}`) for a helper that
  sits on a council (`Ontic.Helpers.council/2`): its row records the seat
  with outcome running, and `:in_line` for a helper that waits for a place
  (`Ontic.Runtime.Places`): its row is written and no program starts. An eval takes `:instructions`,
  `:builtin_tools`, `:context` and `:folder` in place of the version's, the block and its own
  folder, `:room` for a clean room behind a wall (`Ontic.Evals.Room.clean!/3`), which no other
  kind takes, and `:stand_ins` for a trial of `Ontic.Evals`: a list of answers, empty for none.
  `:tools` and `:autonomy` take the place of the version's in a trial for a linked machine.
  Every call of one of Ontic's tools then goes to a stand-in (`Ontic.Evals.StandIns`), and the
  session gets the lines and the tools of a chat. An archived thread answers `{:error, :archived}`
  and one that is not the agent's `{:error, :no_thread}`, having written
  nothing.
  """
  @spec start_session(Agent.t() | String.t(), keyword()) ::
          {:ok, String.t()} | {:error, {:refused, String.t()} | term()}
  def start_session(agent, opts \\ []) do
    if Ontic.Application.quiet?(),
      do: {:error, :quiet},
      else: start_admitted(agent, opts)
  end

  defp start_admitted(agent, opts) do
    :ok = Recovery.await_cleanup()
    agent = if is_struct(agent, Agent), do: agent, else: Agents.get(agent)
    kind = (opts[:resume] && opts[:resume].kind) || Keyword.get(opts, :kind, :chat)

    with :ok <- at_work(agent, kind) do
      case key(kind, agent, opts) do
        nil ->
          launch(agent, kind, opts)

        key ->
          with_launch_lock(key, fn -> start_locked(agent, kind, key, opts) end)
      end
    end
  end

  # No chat of a chief of staff starts while it rests (ontic.agents.chief_rest). The caller's
  # copy of it can be older than the owner's tap.
  defp at_work(agent, kind) when kind in [:chat, :side_chat] do
    now = if Rest.chief?(agent), do: Agents.get(agent.id)
    if Rest.machine(now), do: {:error, {:refused, Rest.refusal(now)}}, else: :ok
  end

  defp at_work(_agent, _kind), do: :ok

  defp start_locked(agent, kind, key, opts) do
    with {:ok, opts} <- refresh_resume(opts) do
      cond do
        id = lookup(key) ->
          if ended?(opts[:resume]) and opts[:resume].id != id,
            do: {:error, :live},
            else: {:ok, id}

        Ontic.Ops.ShipReceipt.held?(key) ->
          {:error, :deploy_verifying}

        ended?(opts[:resume]) and Repo.exists?(live_rows(key)) ->
          {:error, :live}

        true ->
          launch(agent, kind, agent |> leave_renamed(opts) |> Keyword.put(:key, key))
      end
    end
  end

  # An idle row starts again on the version it ran, and that one holds the earlier name. So
  # its session ends here and the new one runs the agent's current version.
  defp leave_renamed(agent, opts) do
    row = opts[:resume]

    if opts[:require_same_row] != true and match?(%Session{kind: :chat, status: :idle}, row) and
         renamed?(agent, row) do
      Records.end_row!(row, :idle, DateTime.utc_now())
      opts |> Keyword.delete(:resume) |> Keyword.put(:thread_id, row.thread_id)
    else
      opts
    end
  end

  # A restart can end the caller's snapshot while it waits for the launch lock.
  defp refresh_resume(opts) do
    if opts[:require_same_row] && opts[:resume] do
      case Repo.get(Session, opts[:resume].id) do
        %Session{status: status} = row when status != :ended ->
          {:ok, Keyword.put(opts, :resume, row)}

        _ ->
          {:error, :not_live}
      end
    else
      {:ok, opts}
    end
  end

  @doc """
  Whether a start failed only because Ontic is updating, so it works after the restart, or
  because this machine is prepared for its end, so it works when the owner stops that.
  """
  @spec updating?(term()) :: boolean()
  def updating?(reason),
    do: reason in [{:refused, @updating}, {:refused, @preparing}, :deploy_verifying]

  @doc """
  Runs `fun` under the logical-key launch lock shared with `start_session/2`. At a boot it first
  waits for Recovery's cleanup. Recovery takes these locks before it, so nobody waits holding one.
  """
  @spec with_launch_lock(term(), (-> result)) :: result when result: var
  def with_launch_lock(key, fun) when is_function(fun, 0) do
    reg_key = registry_key(key)
    depth_key = {__MODULE__, :launch_lock_depth, reg_key}
    depth = Process.get(depth_key, 0)

    if depth > 0 do
      Process.put(depth_key, depth + 1)

      try do
        fun.()
      after
        Process.put(depth_key, depth)
      end
    else
      :ok = Recovery.await_cleanup()

      :global.trans(
        {{__MODULE__, reg_key}, self()},
        fn ->
          Process.put(depth_key, 1)

          try do
            fun.()
          after
            Process.delete(depth_key)
          end
        end,
        [node()],
        :infinity
      )
    end
  end

  @doc """
  Starts a `/btw` side chat process (`Ontic.Runtime.SideChat`) under the
  sessions' supervisor, so a shutdown reaches it as it reaches its session.
  It is no session: its session starts through `start_session/2`.
  """
  @spec supervise_side_chat(Supervisor.child_spec() | {module(), term()}) ::
          DynamicSupervisor.on_start_child()
  def supervise_side_chat(spec), do: DynamicSupervisor.start_child(@supervisor, spec)

  @doc "The domain a message will reach on resume or recovery, or nil if resume is refused."
  def message_resume_domain(%Session{kind: kind} = row, agent, thread)
      when kind in [:chat, :worker] do
    if kind != :chat or check_chat_thread(row.agent_id, row.thread_id, thread) == :ok do
      resume_domain(row, agent, thread)
    end
  end

  defp resume_domain(%Session{kind: kind} = row, agent, thread) do
    profile = {row.harness, row.profile}

    if row.status != :ended and (whereis(row.id) != nil or Records.open_turn(row.id) != nil) do
      row.domain || Domains.reads(row)
    else
      opts = [
        resume: row,
        require_resume: true,
        # Previewing recovery must never end an idle row.
        require_same_row: row.status != :ended,
        thread_id: row.thread_id,
        ticket_ref: row.ticket_ref,
        service_tier: launch_tier(row.harness, thread),
        access_program: access_program(row.harness, thread)
      ]

      project = project(agent, kind, thread, opts)

      if Domains.enabled?(profile) do
        case route(agent, kind, row, DateTime.utc_now(), Keyword.put(opts, :project, project)) do
          %{row: nil, domain: domain} -> domain
          %{row: %Session{}} -> row.domain || Domains.reads(row)
          # Wake replaces a lost idle conversation using its saved profile.
          {:error, :not_resumable} when row.status != :ended -> Domains.reads(row)
          {:error, :not_resumable} -> nil
        end
      end
    end
  end

  @doc "Resumes an ended chat or worker for a message, reporting an existing session separately."
  def resume_for_message(%Session{} = row) do
    agent = Agents.get(row.agent_id)
    key = key(row.kind, agent, resume: row)

    opts = [
      resume: row,
      require_resume: true,
      ticket_ref: row.ticket_ref,
      worktree: row.worktree,
      thread_id: row.thread_id
    ]

    with_launch_lock(key, fn ->
      if lookup(key),
        do: {:error, :live},
        else: start_session(agent, opts)
    end)
  end

  @doc "Wakes only the original session and queues the notice before another wake can read its inbox."
  def wake_for_system(%Session{kind: kind, id: id} = row, text, via)
      when kind in [:chat, :worker, :helper] do
    agent = Agents.get(row.agent_id)

    opts = [
      resume: row,
      require_same_row: true,
      thread_id: row.thread_id,
      ticket_ref: row.ticket_ref,
      worktree: row.worktree
    ]

    key = key(kind, agent, opts)

    with_launch_lock(key, fn ->
      with {:ok, ^id} <- start_session(agent, opts),
           :ok <- send_system(id, text, via) do
        :ok
      else
        _ -> queue_if_live(id, text, via)
      end
    end)
  end

  defp queue_if_live(id, text, via) do
    case Repo.get(Session, id) do
      %Session{status: status} when status != :ended ->
        {:ok, _} = Inbox.system(id, text, via)
        :ok

      _ ->
        :ok
    end
  end

  @doc "Wakes a session that Recovery left idle or waiting for its first turn."
  def wake_for_message(%Session{id: id} = row) do
    agent = Agents.get(row.agent_id)
    key = key(row.kind, agent, resume: row) || {:session, id}

    with_launch_lock(key, fn ->
      cond do
        whereis(id) != nil ->
          :unchanged

        true ->
          case Repo.get(Session, id) do
            %Session{status: status} = current when status in [:idle, :starting] ->
              if Records.open_turn(id) == nil do
                start_session(agent,
                  resume: current,
                  ticket_ref: current.ticket_ref,
                  worktree: current.worktree,
                  thread_id: current.thread_id
                )
              else
                reap_if_zombie(id, key)
              end

            %Session{status: :ended} ->
              {:error, :not_live}

            %Session{} ->
              reap_if_zombie(id, key)

            nil ->
              {:error, :not_live}
          end
      end
    end)
  end

  defp reap_if_zombie(id, key) do
    if Recovery.ready?() and not Ontic.Ops.ShipReceipt.held?(key) do
      reap_crashed_session(id, :crashed)
      {:error, :not_live}
    else
      :unchanged
    end
  end

  @doc """
  Idempotently cleans up a session whose BEAM process disappeared unexpectedly
  (or was left non-ended without a process after Recovery completed).
  """
  @spec reap_crashed_session(String.t(), atom()) :: :ok
  def reap_crashed_session(session_id, reason \\ :crashed) when is_binary(session_id) do
    case Repo.get(Session, session_id) do
      %Session{} = row ->
        agent = Agents.get(row.agent_id)
        key = key(row.kind, agent, resume: row) || {:session, session_id}

        with_launch_lock(key, fn ->
          if whereis(session_id) != nil do
            :ok
          else
            current = Repo.get(Session, session_id)

            if current do
              Tokens.revoke(session_id)
              GateRows.close(session_id)
              Launch.delete_mcp_config(current)

              if Session.ended?(current) do
                Ontic.Env.unregister_session_callers(session_id)
              else
                Asks.settle([session_id])
                Asks.withdraw_messages(session_id)
                Reaper.reap(session_id, current.cwd)

                try do
                  Records.end_row!(current, reason, DateTime.utc_now())
                rescue
                  # Another caller may have concurrently ended or removed the row.
                  MatchError -> :ok
                  Ecto.NoResultsError -> :ok
                end

                Ontic.Env.unregister_session_callers(session_id)
                Ontic.Agents.Presence.announce(Repo.get(Session, session_id) || current)

                Phoenix.PubSub.broadcast(
                  Ontic.PubSub,
                  topic(session_id),
                  {:session, session_id, {:status, :ended}}
                )
              end
            end

            :ok
          end
        end)

      nil ->
        :ok
    end
  end

  @doc """
  The id of the live session under `key`, or nil. A session process that
  has died is not live, even before Registry drops its key.
  """
  @spec lookup(term()) :: String.t() | nil
  def lookup({:worker, _} = key) do
    case Registry.lookup(@registry, registry_key(key)) do
      [{pid, id}] when is_binary(id) -> if Process.alive?(pid), do: id
      _other -> nil
    end
  end

  def lookup(key) do
    case Registry.lookup(@registry, registry_key(key)) do
      [{pid, {id, _jti}}] -> if Process.alive?(pid), do: id
      _other -> nil
    end
  end

  if Mix.env() == :test do
    @doc false
    def registry_key({:test, _, _} = key), do: key
    def registry_key({:session, _} = key), do: key

    def registry_key(key) do
      case Ontic.Env.async_owner() do
        nil -> key
        owner -> {:test, owner, key}
      end
    end
  else
    @doc false
    def registry_key(key), do: key
  end

  @doc """
  Whether `key` has a live session: a running session process, or a row
  still live in the record with none, as Recovery leaves an idle session
  after a restart. Any key other than `{:chat, agent_id}`,
  `{:thread, thread_id}`, `{:worker, ticket_ref}` or `{:session, id}` has
  none. A project thread's rows never count for its PM's `{:chat, _}`.
  """
  @spec live?(term()) :: boolean()
  def live?(key), do: lookup(key) != nil or live_row?(key)

  defp live_row?({kind, value} = key)
       when kind in [:chat, :thread, :worker, :session] and is_binary(value),
       do: Repo.exists?(live_rows(key))

  defp live_row?(_key), do: false

  defp live_rows({:chat, agent_id}),
    do:
      from(s in Session,
        where:
          s.kind == :chat and s.agent_id == ^agent_id and is_nil(s.thread_id) and
            s.status != :ended
      )

  defp live_rows({:thread, thread_id}) do
    case Ecto.UUID.cast(thread_id) do
      {:ok, id} -> from(s in Session, where: s.thread_id == ^id and s.status != :ended)
      :error -> from(s in Session, where: false)
    end
  end

  defp live_rows({:worker, ticket_ref}),
    do:
      from(s in Session,
        where: s.kind == :worker and s.ticket_ref == ^ticket_ref and s.status != :ended
      )

  defp live_rows({:session, id}) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> from(s in Session, where: s.id == ^id and s.status != :ended)
      :error -> from(s in Session, where: false)
    end
  end

  defp ended?(row), do: match?(%Session{status: :ended}, row)

  @doc "The pid of live session `session_id`, or nil."
  @spec whereis(String.t()) :: pid() | nil
  def whereis(session_id) do
    @registry
    |> Registry.select([
      {{:_, :"$1", {session_id, :_}}, [], [:"$1"]},
      {{:_, :"$1", session_id}, [], [:"$1"]}
    ])
    |> Enum.find(&Process.alive?/1)
  end

  @doc "The harness of each live session: its session's id and its process id in the system."
  @spec harness_processes() :: [{String.t(), pos_integer()}]
  def harness_processes do
    Registry.select(@registry, [
      {{{:harness_process, :"$1"}, :_, :"$2"}, [{:is_integer, :"$2"}], [{{:"$1", :"$2"}}]}
    ])
  end

  @doc "The session ids and mcpd launch nonces for live, signed launches."
  @spec active_mcpd_sessions() :: [{String.t(), String.t()}]
  def active_mcpd_sessions do
    sessions =
      Registry.select(@registry, [
        {{:_, :"$1", {:"$2", :"$3"}}, [{:is_binary, :"$3"}], [{{:"$1", :"$2", :"$3"}}]}
      ])

    for {pid, sid, jti} <- sessions, Process.alive?(pid), do: {sid, jti}
  end

  @doc "The pubsub topic of a session's events."
  @spec topic(String.t()) :: String.t()
  defdelegate topic(session_id), to: SessionProcess

  @doc """
  Sends the owner's message to a live session. A message during a running turn
  waits in the inbox for the turn's end; a message id the session already
  took is dropped and answers `:duplicate`.
  """
  @spec send_message(String.t(), String.t(), String.t()) ::
          :ok | :duplicate | {:error, :not_live}
  def send_message(session_id, message_id, text),
    do: send_message(session_id, message_id, text, [])

  @doc """
  `send_message/3` with files. `starter: name` says that a program sent it in the owner's
  place, so the thread does not count it as their words.
  """
  @spec send_message(String.t(), String.t(), String.t(), [map()], keyword()) ::
          :ok | :duplicate | {:error, :not_live | :attachment_thread}
  def send_message(session_id, message_id, text, attachments, opts \\ []) do
    msg = %{
      message_id: message_id,
      by: :owner,
      text: text,
      attachments: attachments,
      starter: opts[:starter],
      from: nil
    }

    result = call(session_id, {:message, msg})

    # Ontic's own model may name or describe the thread (ontic.house.req.jobs).
    if result == :ok do
      Ontic.Threads.name_from_session(session_id, text)
      Ontic.House.message_sent(session_id, text, attachments)
    end

    result
  end

  @doc "Stop: cancels the running turn. The session stays live and idle."
  @spec stop_turn(String.t()) :: :ok | {:error, :not_live}
  def stop_turn(session_id), do: call(session_id, {:command, :stop})

  @doc "Withdraw a queued owner message without interrupting the running turn."
  @spec cancel_queued(String.t(), String.t()) :: {:ok, String.t()} | :gone | {:error, :not_live}
  def cancel_queued(session_id, message_id), do: call(session_id, {:cancel_queued, message_id})

  @doc "Takes back an agent's message that the session has not read, when its reader knows it already."
  @spec drop_peer(String.t(), String.t()) :: :ok | :gone | {:error, :not_live}
  def drop_peer(session_id, message_id), do: call(session_id, {:drop_peer, message_id})

  @doc "Send now: stops the running turn and makes the waiting message the next turn."
  @spec send_now(String.t(), String.t()) :: :ok | {:error, :not_live}
  def send_now(session_id, message_id), do: call(session_id, {:command, {:send_now, message_id}})

  @doc "Queues a message from Ontic for a live session's next turn."
  @spec send_system(String.t(), String.t(), String.t()) :: :ok | {:error, :not_live}
  def send_system(session_id, text, via),
    do: send_system(session_id, text, via, "sys-" <> Ecto.UUID.generate(version: 7))

  @doc false
  def send_system(session_id, text, via, message_id) do
    message = %{
      message_id: message_id,
      by: :system,
      from: %{via: via},
      text: text
    }

    case send_prompt(session_id, text, :system, message.from, message.message_id) do
      {:error, :not_live} ->
        case deliver_if_held(session_id, message) do
          {:ok, :queued} -> :ok
          :ok -> :ok
          other -> other
        end

      other ->
        other
    end
  end

  @doc """
  Queues a message from another agent's session. A caller can supply a stable
  message id so retrying the same delivery only starts one turn. A repeating
  watch distinguishes a timed out call from a recipient that is gone.
  """
  @spec send_peer(String.t(), String.t(), map(), keyword()) ::
          :ok
          | {:ok, :started | :queued}
          | {:error, :not_live | :pending | :stopped | {:timeout, pid()}}
  def send_peer(session_id, text, from, opts \\ []) do
    message_id =
      opts[:message_id] || from[:message_id] || "peer-" <> Ecto.UUID.generate(version: 7)

    message = %{message_id: message_id, by: :peer, from: from, text: text}

    if opts[:report_delivery] do
      case call(session_id, {:peer_message, message}, opts[:before_dispatch]) do
        {:error, :not_live} ->
          deliver_during_recovery(session_id, message, opts[:before_dispatch])

        result ->
          result
      end
    else
      case send_prompt(session_id, text, :peer, from, message_id) do
        {:error, :not_live} ->
          case deliver_if_held(session_id, message) do
            {:ok, :queued} -> :ok
            :ok -> :ok
            other -> other
          end

        other ->
          other
      end
    end
  end

  # Synchronizes helper answers and hold decisions with a pending deploy hold
  # or active boot recovery under the same launch lock so messages cannot be
  # inserted after a resumed session has already loaded its waiting inbox.
  defp deliver_if_held(id, message) do
    case Repo.get(Session, id) do
      %Session{status: status} = row when status != :ended ->
        agent = Agents.get(row.agent_id)
        key = key(row.kind, agent, resume: row) || {:session, id}

        with_launch_lock(key, fn ->
          cond do
            whereis(id) != nil ->
              send_prompt(id, message.text, message.by, message.from, message.message_id)

            Ontic.Ops.ShipReceipt.held?(key) ->
              queue_if_still_open(id, message)

            not Recovery.ready?() ->
              case Repo.get(Session, id) do
                %Session{status: st} when st in [:running, :waiting] ->
                  _ = Inbox.put(id, message)
                  {:ok, :queued}

                %Session{status: st} when st != :ended ->
                  if Records.open_turn(id) != nil do
                    _ = Inbox.put(id, message)
                    {:ok, :queued}
                  else
                    {:error, :not_live}
                  end

                _ended ->
                  {:error, :not_live}
              end

            true ->
              {:error, :not_live}
          end
        end)

      _ended ->
        {:error, :not_live}
    end
  end

  defp queue_if_still_open(id, message, before_dispatch \\ nil) do
    case Repo.get(Session, id) do
      %Session{status: st} when st != :ended ->
        case if(is_function(before_dispatch, 2), do: before_dispatch.(id, nil), else: :ok) do
          :ok ->
            _ = Inbox.put(id, message)
            {:ok, :queued}

          {:error, _} = error ->
            error
        end

      _ended ->
        {:error, :not_live}
    end
  end

  # Use the launch lock so Recovery either starts with this row in its
  # queue or receives the message in the session it just started. Only a row whose
  # turn was cut is sure to start again, so an idle one wakes here: Recovery may have
  # passed it. Once Recovery is ready and no deploy hold is active, never black-hole
  # into a process-less session's inbox.
  defp deliver_during_recovery(id, message, before_dispatch) do
    case Repo.get(Session, id) do
      %Session{status: status} = row when status != :ended ->
        agent = Agents.get(row.agent_id)
        key = key(row.kind, agent, resume: row) || {:session, id}

        with_launch_lock(key, fn ->
          cond do
            whereis(id) != nil ->
              call(id, {:peer_message, message}, before_dispatch)

            Ontic.Ops.ShipReceipt.held?(key) ->
              queue_if_still_open(id, message, before_dispatch)

            not Recovery.ready?() and cut?(id) ->
              queue_if_still_open(id, message, before_dispatch)

            true ->
              reconcile_or_wake_delivery(id, agent, message, before_dispatch)
          end
        end)

      _ended ->
        {:error, :not_live}
    end
  end

  defp cut?(id) do
    case Repo.get(Session, id) do
      %Session{status: status} when status in [:running, :waiting] -> true
      %Session{status: status} when status != :ended -> Records.open_turn(id) != nil
      _ended -> false
    end
  end

  defp reconcile_or_wake_delivery(id, agent, message, before_dispatch) do
    case Repo.get(Session, id) do
      %Session{status: status} = current when status in [:idle, :starting] ->
        if Records.open_turn(id) == nil do
          case start_session(agent,
                 resume: current,
                 ticket_ref: current.ticket_ref,
                 worktree: current.worktree,
                 thread_id: current.thread_id
               ) do
            {:ok, ^id} -> call(id, {:peer_message, message}, before_dispatch)
            _other -> {:error, :not_live}
          end
        else
          reap_crashed_session(id, :crashed)
          {:error, :not_live}
        end

      %Session{status: status} when status != :ended ->
        reap_crashed_session(id, :crashed)
        {:error, :not_live}

      _ended ->
        {:error, :not_live}
    end
  end

  defp send_prompt(session_id, text, by, from, message_id) do
    case call(session_id, {:message, %{message_id: message_id, by: by, from: from, text: text}}) do
      :duplicate -> :ok
      other -> other
    end
  end

  @doc """
  The owner's answer to an approval request. A deny's note, when given, is what
  the agent reads; without one it reads "the owner denied it."
  """
  @spec answer(String.t(), term(), :allow | :deny, String.t() | nil) :: :ok | {:error, :not_live}
  def answer(session_id, request_id, decision, note \\ nil),
    do: call(session_id, {:command, {:approval, request_id, decision, note}})

  @doc """
  An ask hold's decision or a question hold's answers (`Ontic.Holds`):
  like `answer/4`, but it reaches the harness only while the session still
  waits on `request_id`, and answers `{:error, :not_pending}` once the
  request's turn ended or the harness withdrew it. A question's answers
  come as `{:answers, %{question id => [answer]}}`.
  """
  @spec answer_waiting(String.t(), term(), :allow | :deny | {:answers, map()}, String.t() | nil) ::
          :ok | {:error, :not_live | :not_pending | :draining}
  def answer_waiting(session_id, request_id, decision, note \\ nil),
    do: answer_waiting(session_id, request_id, decision, note, fn -> :ok end)

  @doc false
  def answer_waiting(session_id, request_id, decision, note, persist)
      when is_function(persist, 0),
      do: call(session_id, {:answer, request_id, decision, note, persist})

  @doc """
  Drops a live session from run free to ask-first (`:ask`) or gate-answered.
  The harness changes mode mid-session where it can; the record keeps the
  mode.
  """
  @spec permission_mode(String.t(), :ask | :gate_answered) :: :ok | {:error, :not_live}
  def permission_mode(session_id, mode) when mode in [:ask, :gate_answered],
    do: call(session_id, {:command, {:permission_mode, mode}})

  @doc """
  Ends a live session. End session on the page ends it as ended_by_owner,
  the default, which also cancels the active watches of the session's
  chat, thread or worker (`Ontic.Watches.cancel_for_session/2`); an owner
  that gives up on its session names the real reason,
  as the eval runner ends a hung turn's session as hung and an abandoned
  run's as error.
  """
  @spec end_session(String.t(), atom() | String.t()) :: :ok | {:error, :not_live}
  def end_session(session_id, reason \\ :ended_by_owner) do
    reason = Ontic.Compat.LegacyOwner.end_reason(reason)
    result = call(session_id, {:command, {:end, reason}})

    if reason == :ended_by_owner do
      Ontic.Watches.cancel_for_session(session_id, reason)
    end

    result
  end

  @doc """
  Ends a session that never ran a turn and has no message, as an idle one ends. One that
  somebody wrote to stays, also when the message comes at the same time.
  """
  @spec end_unused(String.t()) :: :ok | {:error, :not_live}
  def end_unused(session_id), do: call(session_id, {:command, :end_unused})

  @doc """
  Rotates a live (or dormant non-ended) session cleanly without losing world
  memory, queued inbox deliveries, or active watches / PR watches:

    1. Synchronously captures a structured `Ontic.Context.Checkpoint` from the
       live session's `Ontic.Context.Snapshot` (stats, open loops, watch state,
       and optional `:summary`).
    2. Ends the session with reason `:handed_off`, **preserving all active
       watches and PR watches** (never calling `Ontic.Watches.cancel_for_session/2`)
       and keeping queued inbox rows for carry-over (`:handed_off` in
       `Ontic.Runtime.Inbox.@carry_after`).
    3. Enqueues `Ontic.Jobs.SessionDistill` to enrich the checkpoint from the
       finished session's transcript asynchronously.
    4. When `prewarm: true` is passed, starts the fresh replacement session
       cleanly after the rotated session finishes shutting down.
  """
  @spec rotate_session(String.t(), keyword()) ::
          {:ok,
           %{
             ended_session_id: String.t(),
             checkpoint: Context.Checkpoint.t() | nil,
             next_session_id: String.t() | nil
           }}
          | {:error, term()}
  def rotate_session(session_id, opts \\ []) when is_binary(session_id) do
    case Repo.get(Session, session_id) do
      nil ->
        {:error, :not_found}

      %Session{status: :ended} ->
        {:error, :not_live}

      %Session{} = session ->
        raw_trigger = Keyword.get(opts, :trigger, :rotate)
        trigger = normalize_rotation_trigger(raw_trigger)
        checkpoint = capture_rotation_checkpoint(session, raw_trigger, trigger, opts)

        case end_for_rotation(session) do
          :ok ->
            _ =
              Ontic.Jobs.SessionDistill.enqueue(session.id,
                trigger: trigger,
                checkpoint_id: checkpoint && checkpoint.id
              )

            case maybe_prewarm_after_rotation(session, opts) do
              {:ok, next_id} ->
                {:ok,
                 %{
                   ended_session_id: session.id,
                   checkpoint: checkpoint,
                   next_session_id: next_id
                 }}

              {:error, reason} ->
                {:error, reason}
            end

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  @doc "Bang variant of `rotate_session/2`."
  @spec rotate_session!(String.t(), keyword()) :: %{
          ended_session_id: String.t(),
          checkpoint: Context.Checkpoint.t() | nil,
          next_session_id: String.t() | nil
        }
  def rotate_session!(session_id, opts \\ []) do
    case rotate_session(session_id, opts) do
      {:ok, result} -> result
      {:error, reason} -> raise "rotate_session failed for #{session_id}: #{inspect(reason)}"
    end
  end

  defp normalize_rotation_trigger(t) when t in [:rotate, :idle, :ended, :pre_compact], do: t
  defp normalize_rotation_trigger(:context_exhausted), do: :pre_compact
  defp normalize_rotation_trigger("context_exhausted"), do: :pre_compact
  defp normalize_rotation_trigger("rotate"), do: :rotate
  defp normalize_rotation_trigger("idle"), do: :idle
  defp normalize_rotation_trigger("ended"), do: :ended
  defp normalize_rotation_trigger("pre_compact"), do: :pre_compact
  defp normalize_rotation_trigger(_other), do: :rotate

  defp capture_rotation_checkpoint(%Session{} = session, raw_trigger, trigger, opts) do
    snapshot = Context.Snapshot.build(session)

    carried_stats =
      if raw_trigger in [:context_exhausted, "context_exhausted"] do
        Map.put(snapshot.stats, :rotation_trigger, "context_exhausted")
      else
        snapshot.stats
      end

    open_loops =
      Keyword.get_lazy(opts, :open_loops, fn ->
        Enum.map(snapshot.commitments, fn
          %{kind: :ticket, ref: ref, summary: summary, status: status} ->
            "Commitment #{ref} (#{status}): #{summary}"

          %{kind: :promise, summary: summary, status: status} ->
            "Promise (#{status}): #{summary}"
        end)
      end)

    watch_findings =
      Keyword.get_lazy(opts, :watch_findings, fn ->
        pr =
          Enum.map(snapshot.pr_watches, fn w ->
            parts =
              [
                w.checks_state && "checks #{w.checks_state}",
                w.review_state && "review #{w.review_state}",
                w.mergeable == :conflicting && "merge conflict"
              ]
              |> Enum.filter(&is_binary/1)

            "PR #{w.repo_slug}##{w.pr_number}: #{if(parts == [], do: "active", else: Enum.join(parts, ", "))}"
          end)

        watches =
          Enum.map(snapshot.watches, fn w ->
            "#{w.label} [#{w.watch_kind}]#{if(w.last_finding, do: " (#{w.last_finding})", else: "")}"
          end)

        pr ++ watches
      end)

    case Context.Checkpoint.record(session,
           trigger: trigger,
           summary: opts[:summary],
           open_loops: open_loops,
           watch_findings: watch_findings,
           carried_stats: carried_stats
         ) do
      {:ok, cp} ->
        cp

      {:error, reason} ->
        Logger.warning(
          "rotate_session could not persist checkpoint for #{session.id}: #{inspect(reason)}"
        )

        nil
    end
  end

  defp end_for_rotation(%Session{id: id} = session) do
    case whereis(id) do
      pid when is_pid(pid) ->
        mon = Process.monitor(pid)

        case session_call(pid, {:command, {:end, :handed_off}}) do
          :ok ->
            receive do
              {:DOWN, ^mon, :process, ^pid, _reason} -> :ok
            after
              5_000 ->
                Process.demonitor(mon, [:flush])
                :ok
            end

          {:error, :not_live} ->
            Process.demonitor(mon, [:flush])
            end_dormant_for_rotation(session)

          {:error, reason} ->
            Process.demonitor(mon, [:flush])
            {:error, reason}
        end

      nil ->
        end_dormant_for_rotation(session)
    end
  end

  defp end_dormant_for_rotation(%Session{id: id} = session) do
    agent = Agents.get(session.agent_id)
    key = key(session.kind, agent, resume: session) || {:session, id}

    with_launch_lock(key, fn ->
      case {whereis(id), Repo.get(Session, id)} do
        {pid, _} when is_pid(pid) ->
          mon = Process.monitor(pid)

          case session_call(pid, {:command, {:end, :handed_off}}) do
            :ok ->
              receive do
                {:DOWN, ^mon, :process, ^pid, _reason} -> :ok
              after
                5_000 ->
                  Process.demonitor(mon, [:flush])
                  :ok
              end

            other ->
              Process.demonitor(mon, [:flush])
              other
          end

        {nil, %Session{status: :ended, end_reason: :handed_off}} ->
          :ok

        {nil, %Session{status: status} = current} when status != :ended ->
          Tokens.revoke(id)
          GateRows.close(id)
          Launch.delete_mcp_config(current)
          Asks.settle([id])
          Asks.withdraw_messages(id)
          Records.end_row!(current, :handed_off, DateTime.utc_now())
          Ontic.Agents.Presence.announce(Repo.get(Session, id) || current)

          Phoenix.PubSub.broadcast(
            Ontic.PubSub,
            topic(id),
            {:session, id, {:status, :ended}}
          )

          :ok

        _ ->
          {:error, :not_live}
      end
    end)
  end

  defp maybe_prewarm_after_rotation(%Session{} = session, opts) do
    if Keyword.get(opts, :prewarm, false) do
      start_opts =
        [kind: session.kind]
        |> then(
          &if(session.thread_id, do: Keyword.put(&1, :thread_id, session.thread_id), else: &1)
        )
        |> then(
          &if(session.ticket_ref, do: Keyword.put(&1, :ticket_ref, session.ticket_ref), else: &1)
        )
        |> then(&if(session.worktree, do: Keyword.put(&1, :worktree, session.worktree), else: &1))
        |> then(
          &if(session.kind == :worker and is_nil(session.project_id) and session.domain != nil,
            do: Keyword.put(&1, :domain, session.domain),
            else: &1
          )
        )
        |> Keyword.merge(worker_picks(session))
        |> Keyword.merge(
          Keyword.take(opts, [
            :harness,
            :profile,
            :model,
            :effort,
            :permission,
            :limits,
            :line_cap
          ])
        )

      start_session(session.agent_id, start_opts)
    else
      {:ok, nil}
    end
  end

  # A worker's start can have named them, and its template knows nothing of that.
  defp worker_picks(%Session{kind: :worker} = session),
    do: session |> Map.take([:harness, :profile, :model, :effort]) |> Map.to_list()

  defp worker_picks(_session), do: []

  @doc "The owner closes a worker, extractor or eval session after its last turn: finished."
  @spec close(String.t()) :: :ok | {:error, :not_live}
  def close(session_id), do: call(session_id, {:command, :close})

  @doc """
  Opens or closes a work item on a live session's core: `{:work_started,
  info}` or `{:work_done, info}` with a `:work_id`. A helper's parent
  carries one while the helper runs (`session:<helper id>`), so the idle
  reap waits for the answer.
  """
  @spec work(String.t(), {:work_started | :work_done, map()}) :: :ok | {:error, :not_live}
  def work(session_id, {kind, %{work_id: _}} = event) when kind in [:work_started, :work_done],
    do: call(session_id, {:command, {:work, event}})

  @doc "End a chat after its current turn. The next message starts it fresh."
  def restart_session(id) do
    case Repo.get(Session, id) do
      %Session{kind: :chat, status: status} = row when status != :ended ->
        key = if row.thread_id, do: {:thread, row.thread_id}, else: {:chat, row.agent_id}

        with_launch_lock(key, fn ->
          case {whereis(id), Repo.get(Session, id)} do
            {nil, %Session{status: :idle} = idle} ->
              # Recovery can leave an idle row without a process.
              Records.end_row!(idle, :restarted, DateTime.utc_now())
              :ok

            {nil, _} ->
              {:error, :not_live}

            {pid, _} ->
              session_call(pid, {:command, :restart})
          end
        end)

      _ ->
        {:error, :not_live}
    end
  end

  @doc "Request a restart only for chats running an older saved version."
  def restart_outdated(agent_id) do
    Repo.all(from s in outdated_chats([agent_id]), select: s.id)
    |> Enum.count(&(restart_session(&1) == :ok))
  end

  @doc "Which of these agents `restart_outdated/1` would find a chat to restart for."
  @spec outdated_agents([String.t()]) :: MapSet.t(String.t())
  def outdated_agents([]), do: MapSet.new()

  def outdated_agents(agent_ids) do
    MapSet.new(Repo.all(from s in outdated_chats(agent_ids), select: s.agent_id, distinct: true))
  end

  defp outdated_chats(agent_ids) do
    from s in Session,
      join: v in Version,
      on: v.id == s.agent_version_id and v.agent_id == s.agent_id,
      join: a in Agent,
      on: a.id == s.agent_id,
      where:
        s.agent_id in ^agent_ids and s.kind == :chat and s.status != :ended and v.n < a.version
  end

  @doc "A harness switch on the agent page ends the live session as harness_switched."
  @spec switch_harness(String.t()) :: :ok | {:error, :not_live}
  def switch_harness(session_id), do: call(session_id, {:command, :switch_harness})

  @doc """
  Ends the live session as harness_switched once its running turn is over, or
  now with none. Messages queued behind the turn start the next session.
  """
  @spec switch_after_turn(String.t()) :: :ok | {:error, :not_live}
  def switch_after_turn(session_id), do: call(session_id, {:command, :switch_after_turn})

  @doc "Takes `switch_after_turn/1` back while the turn still runs."
  @spec keep_harness(String.t()) :: :ok | {:error, :not_live}
  def keep_harness(session_id), do: call(session_id, {:command, :keep_harness})

  @doc """
  Tells the live session that the owner switched its program's own MCP servers:
  whether it runs with them, and whether it is to. When the two differ its program
  ends after the turn, and the next one starts with the conversation kept
  (`Ontic.OwnServers.set/3`).
  """
  @spec load_own_servers(String.t(), {boolean(), boolean()}) :: :ok | {:error, :not_live}
  def load_own_servers(session_id, {runs, wants}),
    do: call(session_id, {:command, {:own_servers, {runs, wants}}})

  @doc "A live session's status, seq and ring, with the turn number in `:turn` and its details in `:current_turn`."
  @spec info(String.t()) :: map() | {:error, :not_live}
  def info(session_id), do: call(session_id, :info)

  @doc """
  Whether `answer`, from `info/1`, is none in time from a session whose process lives. It can
  be busy, as after a restart on a loaded machine, and it has not ended.
  """
  @spec late?(term(), String.t() | nil) :: boolean()
  def late?({:error, _reason}, id) when is_binary(id), do: whereis(id) != nil
  def late?(_answer, _id), do: false

  @doc "How many ms to wait before a late session is asked again, after `tries` such pauses."
  @spec ask_pause(non_neg_integer()) :: pos_integer()
  def ask_pause(tries), do: min(2_000 * Integer.pow(2, min(tries, 5)), 60_000)

  @doc "What a live session's background command printed (`Core.job_output/2`)."
  @spec job_output(String.t(), String.t()) ::
          {String.t(), boolean()} | nil | {:error, :not_live | term()}
  def job_output(session_id, job_id), do: call(session_id, {:job_output, job_id})

  @doc """
  Keeps the compactions `rows` of a session's whole transcript. Its own process writes them
  while it runs, and the row of an ended one takes them here.
  """
  @spec compactions_read(String.t(), [map()]) :: :ok | {:error, term()}
  def compactions_read(session_id, rows) do
    with {:error, :not_live} <- call(session_id, {:compactions_read, rows}),
         # It can wake between the two, and then its process takes them after all.
         :live <- Records.compactions_read(session_id, rows),
         do: call(session_id, {:compactions_read, rows})
  end

  defp call(session_id, message, before_dispatch \\ nil) do
    case whereis(session_id) do
      nil -> {:error, :not_live}
      pid when is_nil(before_dispatch) -> session_call(pid, message)
      pid -> with :ok <- before_dispatch.(session_id, pid), do: session_call(pid, message)
    end
  end

  @doc false
  def watch_barrier(pid), do: session_call(pid, :watch_barrier, 250, :timeout)

  defp session_call(
         pid,
         {:peer_message, %{from: %{via: "watches", watch_kind: :interval}}} = message
       ) do
    timeout = Ontic.Env.get(__MODULE__, [])[:watch_timeout] || to_timeout(second: 15)
    session_call(pid, message, timeout, {:timeout, pid})
  end

  defp session_call(
         pid,
         {:peer_message, %{from: %{via: "pr.watch"}}} = message
       ) do
    timeout = Ontic.Env.get(__MODULE__, [])[:watch_timeout] || to_timeout(second: 15)
    session_call(pid, message, timeout, {:timeout, pid})
  end

  defp session_call(pid, message) do
    timeout = Ontic.Env.get(__MODULE__, [])[:call_timeout] || to_timeout(second: 15)
    session_call(pid, message, timeout, :not_live)
  end

  defp session_call(pid, message, timeout, on_timeout) do
    GenServer.call(pid, message, timeout)
  catch
    :exit, {:timeout, _} -> {:error, on_timeout}
    :exit, _ -> {:error, :not_live}
  end

  ## Launch

  defp key(:chat, %Agent{id: id}, opts) do
    case thread_id(opts) do
      nil -> {:chat, id}
      thread_id -> {:thread, thread_id}
    end
  end

  defp key(:worker, _agent, opts),
    do: {:worker, opts[:ticket_ref] || (opts[:resume] && opts[:resume].ticket_ref)}

  defp key(:helper, _agent, opts), do: opts[:resume] && {:session, opts[:resume].id}
  defp key(_kind, _agent, _opts), do: nil

  defp thread_id(opts), do: opts[:thread_id] || (opts[:resume] && opts[:resume].thread_id)

  defp check_chat_thread(_, nil, nil), do: :ok

  defp check_chat_thread(agent_id, id, %Thread{id: id, agent_id: agent_id} = thread) do
    if thread.archived_at || Ontic.Fleet.Copies.Archive.machine(thread),
      do: {:error, :archived},
      else: :ok
  end

  defp check_chat_thread(_, _, _), do: {:error, :no_thread}

  # A project thread's chat runs on its thread's picks. Its launch lock is
  # the one `Ontic.Threads.archive/1` takes, so an archived thread never
  # starts again.
  defp launch(%Agent{id: agent_id} = agent, :chat, opts) do
    id = thread_id(opts)
    thread = Ontic.Threads.get(id)

    with :ok <- check_chat_thread(agent_id, id, thread) do
      launch(agent, :chat, thread, Keyword.put(opts, :thread_id, id))
    end
  end

  # A /btw side chat (ontic.runtime.session.req.side_chat) runs for the
  # project of what it sits beside, a thread or the agent's canonical chat:
  # on that one's own profile when it runs on Claude, else on the first
  # Claude profile installed here in its domain, since only Claude runs with
  # its own tools off, and with none where that one runs. Its row carries neither the thread nor a parent
  # session, so nothing that follows a thread's sessions ever finds it.
  defp launch(%Agent{id: agent_id} = agent, :side_chat, opts) do
    case opts[:side_of] do
      %Thread{agent_id: ^agent_id} = thread ->
        side_chat(agent, thread, thread.project_id, opts)

      %Agent{id: ^agent_id, kind: :chat} ->
        side_chat(agent, Agents.current_version(agent), agent.project_id, opts)

      _other ->
        {:error, :no_thread}
    end
  end

  defp launch(agent, kind, opts), do: launch(agent, kind, nil, opts)

  defp side_chat(agent, picks, project_id, opts) do
    {harness, profile, model} = side_chat_runs(picks)
    project = project_id && Repo.get!(Project, project_id)

    opts =
      opts
      |> Keyword.drop([:thread_id, :parent_session_id, :resume])
      |> Keyword.merge(harness: harness, profile: profile, model: model, project: project)

    launch(agent, :side_chat, nil, opts)
  end

  # `picks` is a thread or an agent's current version: its harness, profile
  # and model.
  defp side_chat_runs(%{harness: :claude, profile: profile, model: model}),
    do: {:claude, profile, model || Models.default_model(:claude)}

  defp side_chat_runs(%{harness: harness, profile: profile, model: model}) do
    domain = Domains.domain_of({harness, profile})
    claude = Domains.default_profile(:claude, domain)

    # A Claude that a scan found takes nothing over from the program the thread runs on.
    if claude && not Ontic.Instances.Harnesses.found?(:claude) &&
         Domains.mapped?({:claude, claude}) &&
         Domains.domain_of({:claude, claude}) == domain,
       do: {:claude, claude, Models.default_model(:claude)},
       else: {harness, profile, model || Models.default_model(harness)}
  end

  # Each pick resolves resume > opts > thread > version: a resumed row runs
  # as it ran, a caller's pick (a helper's parent) beats the thread's, and
  # the thread's beats its PM's definition, which stays as it is.
  defp launch(agent, kind, thread, opts) do
    Ontic.Ops.Quiet.admit(
      fn -> launch_session(agent, kind, thread, opts) end,
      fn ->
        if opts[:pm_instruction_id],
          do: {:error, :pm_defer},
          else:
            {:error, {:refused, if(Ontic.Ops.Quiet.updating?(), do: @updating, else: @preparing)}}
      end
    )
  end

  defp launch_session(agent, kind, thread, opts) do
    resume = opts[:resume]
    version = agent |> version(resume) |> tried(kind, opts)
    harness = (resume && resume.harness) || opts[:harness] || pick(thread, :harness, version)
    profile = (resume && resume.profile) || opts[:profile] || pick(thread, :profile, version)
    profile = Domains.name_here({harness, profile})

    model =
      model(resume, version, harness, opts, thread_model(thread, harness))
      |> compatible_model(harness, profile)

    # A thread's effort wins over its PM's, even when the thread runs at the
    # harness's default, and a level the harness does not take drops to it.
    effort =
      ((resume && resume.effort) || opts[:effort] || pick(thread, :effort, version))
      |> Ontic.Helpers.effort()
      |> then(&Models.keep_effort(harness, &1))

    # Only Codex and Claude take a service tier, and only a thread picks one. A
    # helper, a worker and a side chat get no thread here, so none inherits it.
    tier = launch_tier(harness, thread)

    # A helper has the access program it was asked with, and its row keeps it.
    program =
      if kind == :helper,
        do: if(resume, do: resume.access_program, else: opts[:access_program]),
        else: access_program(harness, thread)

    project = Keyword.get_lazy(opts, :project, fn -> project(agent, kind, thread, opts) end)

    case Domains.refusal({harness, profile}) do
      nil ->
        now = DateTime.utc_now()

        native_policy? = Ontic.Runtime.Profiles.native_policy?(harness)

        worker_pick = worker_permission(kind, opts[:ticket_ref] || (resume && resume.ticket_ref))

        permission =
          cond do
            Ontic.Runtime.Profiles.clean_env?(harness) and own_operator?(agent, kind, thread) ->
              :ask

            native_policy? and kind == :helper and not is_nil(resume) ->
              permission(resume, version)

            native_policy? and not is_nil(resume) ->
              pick(thread, :permission) || worker_pick ||
                Agents.current_version(Agents.get(agent.id)).permission

            true ->
              opts[:permission] || operator_permission(agent, kind, thread) ||
                pick(thread, :permission) || worker_pick || permission(resume, version)
          end

        # The row of a thread, or of a worker the owner picked for, keeps the
        # mode it runs in, so a helper it asks for follows the pick, never the
        # definition.
        opts =
          if thread || worker_pick, do: Keyword.put(opts, :permission, permission), else: opts

        version = %{
          version
          | harness: harness,
            profile: profile,
            model: model,
            permission: permission
        }

        stand_ins = StandIns.given(opts)
        opts = Keyword.put(opts, :stand_ins, stand_ins)

        version =
          if stand_ins,
            do: StandIns.narrow(version),
            else: kind |> narrow(version) |> inherit_helper_mounts(kind, opts)

        opts =
          Keyword.merge(opts, effort: effort, service_tier: tier, access_program: program)

        with :ok <- Impact.authorize(project && project.id, version),
             {:ok, plan} <- plan(agent, kind, version, project, now, opts) do
          version = Launch.with_exoterm(version, kind)

          start(agent, kind, version, project, plan, now, opts)
        end

      reason ->
        {:error, {:refused, reason}}
    end
  end

  defp launch_tier(:codex, %Thread{service_tier: tier}), do: tier
  defp launch_tier(:claude, %Thread{harness: :claude, service_tier: tier}), do: tier
  defp launch_tier(_harness, _thread), do: nil

  defp access_program(:codex, %Thread{harness: :codex, access_program: program}), do: program
  defp access_program(_harness, _thread), do: nil

  defp pick(nil, field, version), do: Map.fetch!(version, field)
  defp pick(thread, field, _version), do: Map.fetch!(thread, field)

  defp pick(nil, _field), do: nil
  defp pick(thread, field), do: Map.fetch!(thread, field)

  # A thread's model applies on the thread's own harness only.
  defp thread_model(%Thread{harness: harness, model: model}, harness), do: model
  defp thread_model(_thread, _harness), do: nil

  # A helper or worker preserves the explicit model its row ran on, and any
  # live row reopened in place keeps its model. Never leak another harness's
  # version.model across harnesses (e.g. a Claude "opus" template into Codex).
  defp model(%Session{kind: kind, model: model}, _version, _harness, _opts, _tm)
       when kind in [:helper, :worker] and is_binary(model) and model != "",
       do: model

  defp model(%Session{status: status, model: model}, _version, _harness, _opts, _tm)
       when status != :ended and is_binary(model) and model != "",
       do: model

  defp model(%Session{thread_id: id, model: model}, version, harness, _opts, thread_model)
       when is_binary(id),
       do: thread_model || same_harness_model(version, harness) || model

  defp model(%Session{model: model}, version, harness, _opts, _tm),
    do: same_harness_model(version, harness) || model

  defp model(nil, version, harness, opts, thread_model),
    do: opts[:model] || thread_model || same_harness_model(version, harness)

  defp same_harness_model(%{harness: harness, model: model}, harness)
       when is_binary(model) and model != "",
       do: model

  defp same_harness_model(_version, _harness), do: nil

  defp compatible_model(model, harness, profile) when is_binary(model) and model != "" do
    if belongs_to_other_harness?(model, harness, profile) do
      fallback = default_harness_model(harness, profile)

      Logger.warning(
        "Runtime replaced incompatible model #{inspect(model)} for harness #{harness} with #{fallback}"
      )

      fallback
    else
      model
    end
  end

  defp compatible_model(_model, harness, profile), do: default_harness_model(harness, profile)

  defp default_harness_model(harness, profile) do
    case Models.models(harness, profile) do
      [first | _] -> first
      [] -> Models.default_model(harness)
    end
  end

  defp belongs_to_other_harness?(model, harness, profile) do
    known = Models.models(harness, profile) ++ Models.models(harness)

    if model in known do
      false
    else
      other_static? =
        Enum.any?(Models.harnesses() -- [harness], fn other ->
          model in Models.models(other)
        end)

      other_static? or foreign_model_family?(model, harness)
    end
  end

  defp foreign_model_family?(model, harness) do
    down = String.downcase(model)

    cond do
      harness != :claude and
          (down in ~w(opus sonnet haiku fable mythos) or String.starts_with?(down, "claude-")) ->
        true

      harness != :codex and String.starts_with?(down, "gpt-") ->
        true

      harness != :antigravity and String.starts_with?(down, "gemini-") ->
        true

      harness != :grok and String.starts_with?(down, "grok-") ->
        true

      true ->
        false
    end
  end

  # On legacy hosts the Operator starts running free, whatever its definition or an
  # earlier session's switch said (ontic.web.shell.req.diagnose_run_free);
  # The owner's switch turns it off for the live session alone.
  defp operator_permission(agent, kind, thread),
    do: if(own_operator?(agent, kind, thread), do: :run_free)

  # The Operator's own chat, until the owner picked how agents run here. From then on it goes by
  # its definition, as any agent does.
  defp own_operator?(agent, kind, thread),
    do:
      own_chat?(kind, thread) and Ontic.Operator.operator?(agent) and
        not Ontic.Safety.AskFirst.picked?()

  # An agent's own chat, which has no thread row and no picks.
  defp own_chat?(kind, thread), do: kind == :chat and is_nil(thread)

  defp worker_permission(:worker, ref) when is_binary(ref), do: Ontic.Workers.permission(ref)

  defp worker_permission(_kind, _ref), do: nil

  # A helper resumed runs in the mode its row holds: the parent's it
  # started in, or the owner's last pick on its switch.
  defp permission(%Session{kind: :helper, mode: :ask}, _version), do: :ask

  defp permission(%Session{kind: :helper, mode: mode}, _version)
       when mode in [:run_free, :gate_answered],
       do: :run_free

  # An agent's own chat that was made to ask still asks when its conversation cannot be resumed
  # and a new session starts from the version it ran on.
  defp permission(%Session{kind: :chat, status: status, mode: :ask}, _version)
       when status != :ended,
       do: :ask

  defp permission(_resume, version), do: version.permission

  # A trial tries a text that is not saved (ontic.evals.trial_runs_once).
  defp tried(version, :eval, opts),
    do: struct!(version, Keyword.take(opts, [:instructions, :builtin_tools, :tools, :autonomy]))

  defp tried(version, _kind, _opts), do: version

  # An eval session runs the PM's definition read-only
  # (ontic.visibility.eval_tools_read_only): the eval tool set, run free
  # with nothing to ask the owner, and no mcpd mount.
  defp narrow(:eval, version), do: Ontic.Evals.ToolSet.narrow(version)

  # A /btw side chat gets only the reads that write nothing
  # (`Ontic.Tools.Context.side_chat/1`).
  defp narrow(:side_chat, version), do: Ontic.Tools.Context.side_chat(version)

  defp narrow(_kind, version), do: version

  # A helper inherits its parent session's mcpd mounts when it runs in the
  # parent's domain on a non-native harness whose profile mcpd serves those
  # mounts to, so research helpers can read Slack, Jira, Datadog, or Sentry
  # directly while Gate keeps write/outbox walls enforced.
  defp inherit_helper_mounts(version, :helper, opts) do
    parent_id = opts[:parent_session_id] || (opts[:resume] && opts[:resume].parent_session_id)

    with id when is_binary(id) <- parent_id,
         false <- Ontic.Runtime.Profiles.native_policy?(version.harness),
         true <- Map.get(version, :builtin_tools, true) != false,
         %Session{} = parent <- Repo.get(Session, id),
         parent_domain = parent.domain || Domains.reads(parent),
         true <- helper_domain(version, id) == parent_domain,
         %Version{} = parent_version <-
           parent.agent_version_id && Repo.get(Version, parent.agent_version_id),
         [_ | _] = parent_mounts <- Version.normalize_mounts(parent_version.mcpd_mounts) do
      host = Ontic.HostCatalog.snapshot()
      allowed = Enum.filter(parent_mounts, &helper_mount_served?(host, &1, version))
      own = Version.normalize_mounts(Map.get(version, :mcpd_mounts))
      %{version | mcpd_mounts: Version.normalize_mounts(own ++ allowed)}
    else
      _ -> version
    end
  end

  defp inherit_helper_mounts(version, _kind, _opts), do: version

  defp helper_domain(%{harness: harness, profile: profile}, parent_id),
    do:
      Domains.reads(%{
        kind: :helper,
        parent_session_id: parent_id,
        harness: harness,
        profile: profile
      })

  defp helper_mount_served?(%{mcpd_off?: true}, _name, _version), do: false
  defp helper_mount_served?(%{checked_at: nil}, _name, _version), do: true
  defp helper_mount_served?(%{mounts_error: err}, _name, _version) when not is_nil(err), do: true

  defp helper_mount_served?(%{mounts: mounts}, name, version) do
    case Enum.find(mounts, &(&1.name == name)) do
      nil -> false
      %{profiles: nil} -> true
      %{profiles: profiles} -> Keys.profile_header(version.harness, version.profile) in profiles
    end
  end

  # A project thread runs for its thread's project; a standalone thread for
  # none (ontic.runtime.session.req.standalone_threads).
  defp project(_agent, :chat, %Thread{project_id: nil}, _opts), do: nil
  defp project(_agent, :chat, %Thread{project_id: id}, _opts), do: Repo.get!(Project, id)
  defp project(agent, kind, _thread, opts), do: project(agent, kind, opts)

  # A worker's project is its ticket's (:project), else the one its ticket's
  # last session ran for, so a hold's relaunch keeps it; any other
  # session's is its agent's.
  defp project(agent, :worker, opts) do
    ticket = opts[:ticket_ref] || (opts[:resume] && opts[:resume].ticket_ref)

    id =
      ticket &&
        Repo.one(
          from s in Session,
            where: s.kind == :worker and s.ticket_ref == ^ticket and not is_nil(s.project_id),
            order_by: [desc: s.inserted_at],
            limit: 1,
            select: s.project_id
        )

    if id, do: Repo.get!(Project, id), else: project(agent, :chat, opts)
  end

  # A helper picked up again runs for the project it was asked on.
  defp project(agent, :helper, opts) do
    case opts[:resume] do
      %Session{project_id: id} when is_binary(id) -> Repo.get!(Project, id)
      _fresh -> project(agent, :chat, opts)
    end
  end

  defp project(agent, _kind, _opts), do: agent.project_id && Repo.get!(Project, agent.project_id)

  # The definition the session runs. A row still live in the record starts
  # again in place on the version it ran, and so does a helper, with the
  # rights of today (`rights_now/3`). Anything else runs the agent's
  # current version, an ended row the reader resumes included, so a
  # permission, tool or mount taken away since stays away. The resumed
  # harness session keeps its row's harness, and its row's model when the
  # current version runs on another harness.
  defp version(agent, nil), do: Agents.current_version(agent)

  defp version(_agent, %Session{kind: :helper} = row), do: ran(row)
  defp version(_agent, %Session{status: status} = row) when status != :ended, do: ran(row)

  defp version(agent, %Session{harness: harness, model: model}) do
    case Agents.current_version(agent) do
      %Version{harness: ^harness} = current -> current
      current -> %{current | model: model}
    end
  end

  defp ran(row) do
    current =
      Repo.one(
        from v in Version,
          join: a in Agent,
          on: a.id == v.agent_id and a.version == v.n,
          where: a.id == ^row.agent_id
      )

    Version |> Repo.get!(row.agent_version_id) |> rights_now(row.kind, current)
  end

  # The owner's change to an agent's autonomy, and Ask me on its own chat, count at once
  # for a session that runs. One with no process finds them here. Its tools and mounts stay
  # those of its version, as they do while it runs.
  defp rights_now(version, _kind, nil), do: %{version | autonomy: Ontic.Autonomy.defaults()}

  defp rights_now(version, :chat, %Version{permission: :ask} = current),
    do: %{version | autonomy: current.autonomy, permission: :ask}

  defp rights_now(version, _kind, current), do: %{version | autonomy: current.autonomy}

  # What Domains.reads/1 asks of a session that has no row yet.
  defp session_fields(agent, kind, version, opts) do
    parent = opts[:parent_session_id] || (opts[:resume] && opts[:resume].parent_session_id)

    %{
      kind: kind,
      agent_id: agent.id,
      project_id: opts[:project] && opts[:project].id,
      parent_session_id: parent,
      harness: version.harness,
      profile: version.profile
    }
  end

  # How the session continues: in place (a row still live in the record),
  # by resuming the previous harness session in a new row, or fresh with the
  # context block.
  defp plan(agent, kind, version, project, now, opts) do
    with %{} = plan <- route(agent, kind, version, now, Keyword.put(opts, :project, project)) do
      bound = bound_thread(kind, opts)

      # Only a fresh session gets the full handoff block: one that resumes by
      # id already holds its conversation. When resuming an external CLI
      # session that has not yet been primed (`source == "external"` and
      # `context_primed_at == nil`), inject a one-time `:takeover`
      # `<ontic-context>` block (project facts, agent/thread orientation, MCP
      # primer) and stamp `context_primed_at` once sent.
      takeover_source = external_takeover_source(plan)

      moved = moved_thread(kind, plan, opts)

      {context, handoff} =
        cond do
          plan.resume_id != nil and moved != nil ->
            {moved_context(agent, project, version, plan, moved, now, opts), nil}

          plan.resume_id != nil and takeover_source != nil ->
            {takeover_context(agent, project, version, plan.domain, now, bound, opts), nil}

          plan.resume_id != nil ->
            {changed_context(agent, project, version, plan, bound, now, opts), nil}

          kind == :eval and is_binary(opts[:context]) ->
            {fn _domain, _now -> {opts[:context], []} end, nil}

          true ->
            agent
            |> Context.prepare(
              project,
              now,
              [
                domain: plan.domain,
                previous: plan.previous,
                thread_id: opts[:thread_id],
                tools: version.tools
              ] ++
                worktree_context(bound)
            )
            |> on_new_machine(moved, plan.previous)
        end

      {:ok,
       Map.merge(plan, %{
         context: context,
         handoff: handoff,
         bound: bound,
         folder: place_folder(kind, opts),
         takeover_source_id: takeover_source && takeover_source.id
       })}
    end
  end

  defp external_takeover_source(%{
         row: %Session{source: "external", context_primed_at: nil} = row
       }),
       do: row

  defp external_takeover_source(%{
         previous: %Session{source: "external", context_primed_at: nil} = previous
       }),
       do: previous

  defp external_takeover_source(_plan), do: nil

  # A thread the owner moved (`Ontic.Threads.Place`), when this session is the
  # first one in the new place and resumes the old one's conversation.
  defp moved_thread(:chat, %{row: nil, previous: %Session{} = previous}, opts) do
    thread = opts[:thread_id] && Ontic.Threads.get(opts[:thread_id])
    if Place.moved?(thread, previous), do: thread
  end

  defp moved_thread(_kind, _plan, _opts), do: nil

  # Only Claude takes instructions on a resume. A conversation on another harness reads
  # changed ones once, in its next turn, or nil when it knows them already.
  defp changed_context(agent, project, version, plan, bound, now, opts) do
    with [_ | _] = lines <- changed_instructions(version, plan),
         do: headed_context(agent, project, version, plan.domain, now, bound, lines, opts)
  end

  defp changed_instructions(%{harness: :claude}, _plan), do: nil

  defp changed_instructions(%{instructions: now} = version, plan) do
    known = known_instructions(version.harness, plan.resume_id)

    if is_binary(now) and is_binary(known) and known != now do
      [
        "## Your instructions changed",
        "These replace the ones you had until now. Where the two differ, only these count.",
        "",
        Ontic.Tools.wire_text(now)
      ]
    end
  end

  # What the conversation was told last: the text of its newest session that ran a turn. One
  # that ended before its first turn passed nothing on.
  defp known_instructions(harness, resume_id) do
    Repo.one(
      from s in Session,
        join: v in Version,
        on: v.id == s.agent_version_id,
        where: s.harness == ^harness and s.harness_session_id == ^resume_id,
        where: s.id in subquery(from t in Ontic.Sessions.Turn, select: t.session_id),
        order_by: [desc: s.inserted_at],
        limit: 1,
        select: v.instructions
    )
  end

  # The conversation is there already, so the block says only what the move changed. Codex and
  # Antigravity take instructions on a new session alone, so a new agent's come here.
  defp moved_context(agent, project, version, plan, thread, now, opts) do
    old = plan.previous
    path = Place.path(thread)

    lines =
      [
        "## This thread moved",
        "#{Ontic.Identity.display_name()} moved this thread. The conversation so far is complete and goes on here.",
        new_place(path, old),
        if(project,
          do: "The thread is now in the project #{project.name}.",
          else: "The thread is in no project."
        ),
        old.project_id not in [nil, project && project.id] &&
          "Its earlier part comes from another project. Take care what you carry from it into this one.",
        old.agent_id != agent.id && "You are now #{agent.name}.",
        old.agent_id != agent.id && version.harness != :claude && version.instructions
      ]
      |> Enum.concat((old.agent_id == agent.id && changed_instructions(version, plan)) || [])
      |> Enum.filter(&is_binary/1)

    headed_context(agent, project, version, plan.domain, now, thread, lines, opts)
  end

  # The conversation is full of the old machine, so the new one comes first.
  defp new_place(path, old) do
    case Ontic.Threads.Away.from(old) do
      nil ->
        path != old.cwd &&
          "You now work in #{path}. Files you know from #{old.cwd} are still there and did not move."

      from ->
        "You now run on the machine #{Ontic.Instances.name()}, no longer on #{from}. You work in #{path}. Files you know from #{old.cwd} are on #{from} and did not come along."
    end
  end

  defp takeover_context(agent, project, version, domain, now, bound, opts) do
    lines = takeover_orientation_lines(agent, project, version, opts[:thread_id])
    headed_context(agent, project, version, domain, now, bound, lines, opts)
  end

  # A summary that came from another machine still speaks of that one.
  defp on_new_machine({render, handoff}, %Thread{} = thread, old) do
    if Ontic.Threads.Away.from(old),
      do: {headed(render, ["## This thread moved", new_place(Place.path(thread), old)]), handoff},
      else: {render, handoff}
  end

  defp on_new_machine(prepared, _not_moved, _old), do: prepared

  defp headed(render, header) do
    fn domain, at ->
      {block, pins} = render.(domain, at)
      {inject_takeover_header(block, header), pins}
    end
  end

  defp headed_context(agent, project, version, domain, now, bound, header, opts) do
    {base_render, _handoff} =
      Context.prepare(
        agent,
        project,
        now,
        [
          domain: domain,
          previous: nil,
          thread_id: opts[:thread_id],
          tools: version.tools
        ] ++ worktree_context(bound)
      )

    headed(base_render, header)
  end

  defp takeover_orientation_lines(agent, project, version, thread_id) do
    project_line =
      if project do
        "Project: #{project.name} (domain: #{project.domain})."
      else
        "Standalone thread (no project assigned yet)."
      end

    thread_line =
      if is_binary(thread_id), do: "Thread: #{thread_id}.", else: "Canonical agent chat."

    mounts = Ontic.Agents.Version.normalize_mounts(Map.get(version, :mcpd_mounts))

    mcp_line =
      case mounts do
        [] ->
          "MCP servers available: ontic (ontology, threads, watches, and workspace tools)."

        list ->
          "MCP servers available: ontic, #{Enum.join(list, ", ")}."
      end

    [
      "## Ontic session takeover",
      "This conversation originated outside Ontic in a #{Harness.label(version.harness)} CLI session and is now resumed natively inside Ontic.",
      "You are acting as #{agent.name}. #{project_line} #{thread_line}",
      mcp_line,
      "Continue naturally from the existing conversation using the Ontic project facts and tools below."
    ]
  end

  defp inject_takeover_header(block, lines) do
    section = Enum.join(lines, "\n")

    case String.split(block, "<ontic-context>\n\n", parts: 2) do
      ["", rest] -> "<ontic-context>\n\n" <> section <> "\n\n" <> rest
      _ -> "<ontic-context>\n\n" <> section <> "\n\n" <> block <> "\n\n</ontic-context>"
    end
  end

  defp worktree_context(%Thread{worktree: "/" <> _ = path, worktree_error: problem}),
    do: [worktree: path, worktree_problem: problem]

  defp worktree_context(_unbound), do: []

  defp place_folder(:chat, opts) do
    with id when is_binary(id) <- opts[:thread_id],
         %Thread{folder: folder} <- Ontic.Threads.get(id),
         do: folder
  end

  defp place_folder(:eval, opts), do: opts[:folder]
  defp place_folder(_kind, _opts), do: nil

  # A chat in a thread bound to a worktree (ontic.worktrees.thread_binding).
  defp bound_thread(:chat, opts) do
    case opts[:thread_id] && Ontic.Threads.get(opts[:thread_id]) do
      %Thread{worktree_state: state} = thread when state != nil -> thread
      _ -> nil
    end
  end

  defp bound_thread(_kind, _opts), do: nil

  defp route(agent, kind, version, now, opts) do
    domain = Domains.reads(session_fields(agent, kind, version, opts))
    previous = if opts[:resume], do: opts[:resume], else: previous(agent, kind, opts)
    module = Harness.module(version.harness)

    # The owner moved this thread and its conversation: its folder, project
    # and agent are new, and the conversation goes on.
    thread = if kind == :chat && opts[:thread_id], do: Ontic.Threads.get(opts[:thread_id])
    moved? = Place.moved?(thread, previous)
    carried? = moved? and Place.whole?(previous)

    same_scope? = moved? or domain != :work or same_work_scope?(previous, opts[:project])
    renamed? = kind == :chat and opts[:require_same_row] != true and renamed?(agent, previous)

    # Claude's --resume is scoped to its cwd's store, so a thread that moved
    # into a worktree starts fresh there, with the handoff. A thread handed
    # to another agent (a move into a project with a PM) starts fresh with
    # that agent's instructions, and a changed service tier starts fresh,
    # since a resumed Codex thread keeps the tier it ran on. Claude takes the
    # tier with each launch, so an ended conversation goes on at the new one.
    # Codex takes the access program with each turn, so there it goes on too.
    same? =
      opts[:fresh] != true and not renamed? and same_scope? and previous != nil and
        previous.harness == version.harness and
        Ontic.Runtime.Profiles.same_login?(
          version.harness,
          previous.profile,
          version.profile
        ) and
        (carried? or
           (same_cwd?(previous, thread) and same_speaker?(previous, agent, kind))) and
        (previous.service_tier == opts[:service_tier] or
           (version.harness == :claude and previous.status == :ended)) and
        (previous.access_program == opts[:access_program] or previous.status == :ended)

    cond do
      same? and opts[:require_same_row] == true and Ontic.Workers.Commitment.reserved?(previous) and
          is_nil(previous.harness_session_id) ->
        %{row: previous, resume_id: nil, previous: nil, domain: domain}

      previous && previous.status != :ended && same? && not moved? && resumes?(previous, module) ->
        %{row: previous, resume_id: previous.harness_session_id, previous: nil, domain: domain}

      # A helper's Resume reopens its own row, so its thread keeps its link.
      kind == :helper && previous && same? && resumes?(previous, module) ->
        %{row: previous, resume_id: previous.harness_session_id, previous: nil, domain: domain}

      # A helper that waited in line has its row and its brief, and no program yet.
      kind == :helper && previous && not_begun?(previous) && opts[:fresh] != true ->
        %{row: previous, resume_id: nil, previous: nil, domain: domain}

      # A helper its harness can no longer resume starts nothing: a fresh
      # session would take its key with none of its conversation. A row
      # still live in the record ends as idle, as a chat's does.
      kind == :helper && previous ->
        if previous.status != :ended, do: Records.end_row!(previous, :idle, now)
        {:error, :not_resumable}

      # Deployment recovery requires reopening the exact original session row;
      # never silently end it and spawn a fresh conversation on mismatch.
      opts[:require_same_row] ->
        {:error, :not_resumable}

      # A row still live in the record whose harness session can no longer
      # resume (its store is gone), or began under the agent's earlier name, ends
      # as idle, and the session starts fresh with the context block.
      previous && previous.status != :ended && (same? or renamed?) ->
        Records.end_row!(previous, :idle, now)
        route(agent, kind, version, now, Keyword.delete(opts, :resume))

      previous && previous.status != :ended ->
        Records.end_row!(previous, :harness_switched, now)
        route(agent, kind, version, now, Keyword.delete(opts, :resume))

      same? and previous.end_reason != :restarted and
        (opts[:resume] != nil or previous.end_reason in @resume_after) and
          natively_resumable?(previous, module) ->
        %{row: nil, resume_id: previous.harness_session_id, previous: previous, domain: domain}

      opts[:require_resume] ->
        {:error, :not_resumable}

      true ->
        carried = if moved? or domain != :work or carries?(previous, opts[:project]), do: previous
        %{row: nil, resume_id: nil, previous: carried, domain: domain}
    end
  end

  # A session that resumes another goes on in its conversation, so the context is as full as it
  # was. One that only names a parent, as a helper does, or starts with a handoff has its own.
  defp context_kept(%{resume_id: id, previous: %Session{} = previous}) when is_binary(id),
    do: Map.take(previous, [:fill, :compactions, :compactions_total, :compactions_backfilled_at])

  defp context_kept(_plan), do: %{}

  # A renamed agent's new conversation names the old one also when nothing of it could be
  # read, since the chat shows its older messages through that link.
  defp handoff_from(%{handoff: nil, resume_id: nil, previous: %Session{} = previous}),
    do: if(Ontic.Operator.before_rename?(previous), do: previous.id)

  defp handoff_from(%{handoff: nil}), do: nil
  defp handoff_from(plan), do: plan.previous.id

  # A conversation from before Diagnose became the Operator still speaks as Diagnose, so
  # no message resumes it. A turn that a restart cut goes on in it.
  defp renamed?(agent, %Session{status: status} = previous) when status in [:idle, :ended] do
    Ontic.Operator.operator?(agent) and Records.open_turn(previous.id) == nil and
      Ontic.Operator.before_rename?(previous)
  end

  defp renamed?(_agent, _previous), do: false

  @doc "Whether helper `row` waits in line for its first turn (`Ontic.Runtime.Places`)."
  @spec not_begun?(Session.t()) :: boolean()
  def not_begun?(%Session{kind: :helper, status: :starting, harness_session_id: nil, id: id}),
    do: whereis(id) == nil and Records.last_turn(id) == nil

  def not_begun?(_row), do: false

  # A resumed harness both reads and appends to the original transcript, so a
  # thread that left a personal project starts fresh. The marks do not count
  # here: a session resumes only on the login it ran on, which holds the
  # transcript already.
  defp same_work_scope?(nil, _project), do: true
  defp same_work_scope?(%{project_id: id}, %{id: id, domain: :work}), do: true
  defp same_work_scope?(%{project_id: id}, %{id: id}), do: true
  defp same_work_scope?(_previous, %{domain: :personal}), do: false
  defp same_work_scope?(previous, project), do: carries?(previous, project)

  # A thread keeps its conversation on whichever login the owner moves it to,
  # but one that leaves a personal project leaves the project's text behind.
  defp carries?(nil, _project), do: true
  defp carries?(%{project_id: nil}, _project), do: true
  defp carries?(%{project_id: id}, %{id: id}), do: true

  defp carries?(%{project_id: id}, _project),
    do: not is_nil(Ontic.Projects.get(id, as: {:agent, :work}))

  # A thread's new row that resumes its harness session by id runs where
  # that session ran, so filing a standalone thread under a project later
  # keeps its conversation (ontic.runtime.session.req.standalone_threads).
  # For an externally attached session, fall back to the thread workdir if
  # the original directory no longer exists on disk.
  defp resumed_cwd(
         %{resume_id: id, previous: %Session{source: "external", cwd: "/" <> _ = cwd}},
         thread_id
       )
       when is_binary(id) and is_binary(thread_id) do
    if File.dir?(cwd), do: cwd, else: nil
  end

  defp resumed_cwd(%{resume_id: id, previous: %Session{cwd: "/" <> _ = cwd}}, thread_id)
       when is_binary(id) and is_binary(thread_id),
       do: cwd

  defp resumed_cwd(_plan, _thread_id), do: nil

  defp same_cwd?(previous, %Thread{worktree: "/" <> _ = path}), do: previous.cwd == path
  defp same_cwd?(previous, %Thread{folder: "/" <> _ = path}), do: previous.cwd == path
  defp same_cwd?(_previous, _thread), do: true

  # A thread's chain follows the thread whoever spoke in it (previous/3),
  # but only the same agent resumes it.
  defp same_speaker?(previous, agent, :chat), do: previous.agent_id == agent.id
  defp same_speaker?(_previous, _agent, _kind), do: true

  @doc "Whether the harness still has the conversation of the session `row`, so it can go on."
  @spec can_resume?(Session.t()) :: boolean()
  def can_resume?(%Session{harness: harness} = row),
    do: natively_resumable?(row, Harness.module(harness))

  defp resumes?(row, module), do: natively_resumable?(row, module)

  # Standalone external files located outside any profile home (`pointer["home"]`
  # absent) can be read zero-copy, but the CLI cannot natively `--resume` them by
  # id; fall back to a fresh session carrying their transcript via Handoff.
  defp natively_resumable?(%Session{harness_session_id: nil}, _module), do: false

  defp natively_resumable?(%Session{source: "external", pointer: pointer}, module)
       when is_map(pointer) do
    is_binary(pointer["home"]) and pointer["home"] != "" and module.resumable?(pointer)
  end

  defp natively_resumable?(%Session{pointer: pointer}, module), do: module.resumable?(pointer)

  defp previous(_agent, kind, _opts) when kind in [:extractor, :eval, :helper, :side_chat],
    do: nil

  # The session this one continues: the newest of the agent's kind, on the
  # same ticket for a worker and in the same project thread for a chat (the
  # canonical chat's thread is nil), so no thread takes a sibling's chain.
  # A thread's chain follows the thread, whoever speaks in it, so a thread
  # handed to a project's PM keeps its handoff.
  defp previous(agent, kind, opts) do
    ticket = opts[:ticket_ref]

    Repo.one(
      from s in Session,
        as: :session,
        where: s.kind == ^kind,
        where: ^owner_filter(agent, kind, opts[:thread_id]),
        where: ^ticket_filter(ticket),
        where: ^thread_filter(opts[:thread_id]),
        # One that nobody used (`end_unused/1`) has no conversation of its harness, no turn and
        # no message that waits, so the next goes on from what was there before it.
        where:
          is_nil(s.end_reason) or s.end_reason != :idle or not is_nil(s.harness_session_id) or
            exists(
              from t in Ontic.Sessions.Turn,
                where: t.session_id == parent_as(:session).id,
                select: 1
            ) or
            exists(
              from r in Ontic.Runtime.Inbox.Row,
                where: r.session_id == parent_as(:session).id and is_nil(r.delivered_at),
                select: 1
            ),
        order_by: [desc: s.inserted_at],
        limit: 1
    )
    |> restart_source()
  end

  # A failed replacement never ran a turn. Retry from the original session,
  # including after consecutive failures.
  defp restart_source(
         %Session{kind: kind, end_reason: :error, last_seq: 0, handoff_from_id: id} = failed
       )
       when kind in [:chat, :worker] and is_binary(id) do
    case Repo.get(Session, id) do
      %Session{
        end_reason: reason
      } = source
      when reason in [
             :restarted,
             :host_restarted,
             :crashed,
             :error,
             :idle,
             :quota,
             :hung,
             :harness_switched,
             :login_expired,
             :handed_off
           ] ->
        source

      _ ->
        failed
    end
  end

  defp restart_source(row), do: row

  defp owner_filter(_agent, :chat, thread_id) when is_binary(thread_id), do: true

  defp owner_filter(agent, _kind, _thread_id),
    do: Ecto.Query.dynamic([s], s.agent_id == ^agent.id)

  defp ticket_filter(nil), do: true
  defp ticket_filter(ticket), do: Ecto.Query.dynamic([s], s.ticket_ref == ^ticket)

  defp thread_filter(nil), do: Ecto.Query.dynamic([s], is_nil(s.thread_id))
  defp thread_filter(thread_id), do: Ecto.Query.dynamic([s], s.thread_id == ^thread_id)

  # A session in a git worktree, a bound thread's or a worker's, starts
  # under a lock on the path, so two keys never both take one worktree and
  # edit the same files at once (ontic.worktrees.one_live_session).
  defp start(agent, kind, version, project, plan, now, opts) do
    case in_worktree(kind, plan, opts) do
      nil ->
        if folder_gone?(plan[:folder]),
          do: {:error, :folder_gone},
          else: start_in(agent, kind, version, project, plan, now, opts)

      {:error, _} = error ->
        error

      {path, owner} ->
        Worktrees.locked(path, fn ->
          cond do
            Worktrees.live_in?(path, owner) -> {:error, :worktree_busy}
            there?(path, owner, plan) -> start_in(agent, kind, version, project, plan, now, opts)
            true -> {:error, :worktree_gone}
          end
        end)
    end
  end

  # Ontic makes a thread's own folder again. One the owner picked is theirs.
  defp folder_gone?("/" <> _ = path), do: not Place.own?(path) and not File.dir?(path)
  defp folder_gone?(_none), do: false

  # A folder that was put away or deleted comes back first
  # (ontic.worktrees.bound_launch). A bound thread runs there only when that
  # is a checkout of its worktree's repo, and never falls back to another cwd.
  # A worker's conversation goes on without it (ontic.workers.over_by_owner), in an
  # empty folder at the same path, since a harness finds a conversation by its folder.
  defp there?(path, {:thread, _id}, %{bound: %Thread{} = thread}) do
    with "/" <> _ = repo <- Ontic.Threads.repo(thread),
         {:ok, common} <- Worktrees.common_dir(repo) do
      back?(path, repo, thread.worktree_branch) and Worktrees.checkout_of?(path, common)
    else
      _ -> false
    end
  end

  defp there?(path, {:worker, ref}, plan) do
    case ref && Ontic.Workers.get(ref) do
      %{repo: "/" <> _ = repo} ->
        # The empty folder of an earlier try is no worktree, so this tries again.
        resumes? = plan.resume_id != nil
        if resumes?, do: File.rmdir(path)
        back?(path, repo, ref) or resumes?

      _none ->
        true
    end
  end

  defp back?(path, repo, branch) do
    with false <- File.exists?(path),
         {:error, message} <- Worktrees.bring_back(path, repo, branch) do
      Logger.warning("worktree #{path} did not come back: #{message}")
      false
    else
      _there -> true
    end
  end

  defp in_worktree(:chat, %{bound: %Thread{} = thread} = plan, _opts) do
    case thread do
      # A moved thread goes on where it was until its new worktree is ready.
      %Thread{worktree_state: :pending, carry_from_id: id}
      when is_binary(id) and plan.row.id == id ->
        nil

      %Thread{worktree_state: :pending} ->
        {:error, :worktree_pending}

      %Thread{worktree_state: :failed} ->
        {:error, :worktree_failed}

      %Thread{worktree: path, id: id} ->
        {path, {:thread, id}}
    end
  end

  defp in_worktree(:worker, plan, opts) do
    case opts[:worktree] || (plan.row && plan.row.worktree) do
      "/" <> _ = path -> {path, {:worker, worker_ref(plan, opts)}}
      _ -> nil
    end
  end

  defp in_worktree(_kind, _plan, _opts), do: nil

  defp worker_ref(plan, opts),
    do: opts[:ticket_ref] || (plan.row || opts[:resume] || %{ticket_ref: nil}).ticket_ref

  defp start_in(agent, kind, version, project, plan, now, opts) do
    worktree = opts[:worktree] || (plan.row && plan.row.worktree)
    # The id comes first, so a new helper's cwd can carry it.
    id = (plan.row && plan.row.id) || Ecto.UUID.generate(version: 7)
    thread_id = opts[:thread_id]
    seat = opts[:council]

    # A bound thread's worktree is its cwd and never its `worktree`, which
    # stays a worker's: the Gate then counts it among the session's roots
    # without taking it for the session's own to force-remove.
    where = %{
      id: id,
      kind: kind,
      worktree: worktree,
      cwd:
        (plan.bound && plan.bound.worktree) || (plan.row && plan.row.cwd) || plan.folder ||
          resumed_cwd(plan, thread_id),
      thread_id: thread_id,
      room: opts[:room]
    }

    with {:ok, cwd} <- Launch.cwd(where, project),
         {:ok, {session, token}} <-
           Impact.admit(project, version, fn ->
             case plan.row do
               %Session{} = row ->
                 reopen!(row, version)

               nil ->
                 external_source? =
                   plan.resume_id != nil and match?(%Session{source: "external"}, plan.previous)

                 plan
                 |> context_kept()
                 |> Map.merge(%{
                   id: id,
                   agent_id: agent.id,
                   agent_version_id: version.id,
                   kind: kind,
                   stand_ins: opts[:stand_ins],
                   harness: version.harness,
                   model: version.model,
                   effort: opts[:effort],
                   service_tier: opts[:service_tier],
                   access_program: opts[:access_program],
                   profile: version.profile,
                   domain: plan.domain,
                   project_id: project && project.id,
                   thread_id: thread_id,
                   ticket_ref: opts[:ticket_ref],
                   worktree: worktree,
                   cwd: cwd,
                   started_at: now,
                   parent_session_id:
                     if(plan.resume_id && plan.previous,
                       do: plan.previous.id,
                       else: opts[:parent_session_id]
                     ),
                   root_session_id:
                     if(kind in [:helper, :worker],
                       do: Ontic.Helpers.root(opts[:parent_session_id])
                     ),
                   handoff_from_id: handoff_from(plan),
                   source: if(external_source?, do: "external", else: "ontic"),
                   context_primed_at:
                     if(external_source?, do: plan.previous.context_primed_at, else: nil),
                   external_path:
                     if(external_source?, do: plan.previous.external_path, else: nil),
                   mode:
                     if(Ontic.Runtime.Profiles.native_policy?(version.harness),
                       do: version.permission || :ask,
                       else: opts[:permission]
                     ),
                   title: if(kind == :helper, do: opts[:title]),
                   council_id: seat && seat.id,
                   council_topic: seat && seat.topic,
                   council_role: seat && seat.role,
                   council_position: seat && seat.position,
                   council_outcome: seat && :running
                 })
                 |> Records.create!()
             end
             |> Ontic.Workers.Commitment.admit!(opts)
           end) do
      {carried_source_rows, carried_staged_rows} =
        if plan.row == nil do
          skip_deploy_id =
            case plan.handoff do
              %{deploy_receipt: %{deploy_id: did}} when is_binary(did) -> did
              _ -> nil
            end

          Ontic.Ops.ShipReceipt.stage_deploy_inbox_carry(session, skip_deploy_id: skip_deploy_id)
        else
          {[], []}
        end

      Ontic.Env.register_bearer_callers(token, Ontic.Env.test_callers())
      key = opts[:key] || {:session, session.id}
      in_line? = opts[:in_line] == true and plan.row == nil

      launching = %{
        id: session.id,
        kind: kind,
        stand_ins: session.stand_ins,
        token: token,
        worktree: worktree,
        cwd: cwd,
        room: opts[:room],
        thread_id: thread_id,
        resume_id: plan.resume_id,
        effort: session.effort && Atom.to_string(session.effort),
        service_tier: session.service_tier,
        access_program: session.access_program,
        mcpd: mcpd_launch(version, session.id, cwd, project),
        plan_tool_known?: Ontic.Harness.PlanTool.known?(version)
      }

      launching =
        Map.put(
          launching,
          :own_servers,
          Ontic.OwnServers.plan(session, version, launching, project)
        )

      with false <- in_line?,
           {:ok, launch} <- Launch.build(version, launching, project),
           launch = narrowed(launch, session, plan),
           :ok <- File.mkdir_p(launch.cwd),
           launch = SessionTmp.prepare(launch),
           {:ok, launch} <- prepare_launch(launch),
           :ok <- skills_json(launch),
           {:ok, _pid} <- start_session_child(child(session, launch, key, plan, opts)) do
        Ontic.Ops.ShipReceipt.confirm_deploy_inbox_carry(carried_source_rows)
        follow_worker(session)
        {:ok, session.id}
      else
        # Its program starts when it has a place (`Ontic.Runtime.Places`).
        true ->
          Tokens.revoke(session.id)
          Ontic.Agents.Presence.announce(session)
          {:ok, session.id}

        {:error, reason} ->
          Ontic.Ops.ShipReceipt.abort_deploy_inbox_carry(carried_staged_rows)
          Tokens.revoke(session.id)

          {:ok, _} =
            Repo.transaction(fn ->
              Inbox.restore_after_restart(plan.previous, session)

              if plan.row && plan.row.status in [:idle, :starting] do
                # A failed wake must leave the original live row, inbox and pending holds intact.
                Repo.update_all(
                  from(s in Session, where: s.id == ^session.id and s.status == :starting),
                  set: [
                    status: plan.row.status,
                    mode: plan.row.mode,
                    updated_at: DateTime.utc_now()
                  ]
                )
              else
                Records.end_row!(Repo.reload!(session), :error, DateTime.utc_now())
              end
            end)

          {:error, launch_error(reason)}
      end
    end
  end

  defp start_session_child(spec) do
    DynamicSupervisor.start_child(@supervisor, spec)
  catch
    :exit, reason -> {:error, {:supervisor_unavailable, reason}}
  end

  defp mcpd_launch(%{harness: harness, mcpd_mounts: [_ | _]} = version, sid, cwd, project)
       when harness in [:claude, :codex, :antigravity, :grok] do
    jti = Keys.nonce()
    iat = System.system_time(:second)

    extra = Ontic.Mcpd.Sync.extra_claims(version, project)

    claims =
      Map.merge(
        %{
          "v" => 1,
          "b" => Ontic.Application.boot_id(),
          "sid" => sid,
          "jti" => jti,
          "c" => Atom.to_string(harness),
          "p" => Keys.profile_header(harness, version.profile),
          "cwd" => cwd,
          "iat" => iat
        },
        if(is_map(extra), do: extra, else: %{})
      )

    %{
      token: credential(Keys.client_token()),
      session_token: credential(Keys.session_token(claims, [])),
      jti: jti,
      iat: iat
    }
  end

  defp mcpd_launch(_version, _sid, _cwd, _project), do: %{}

  defp credential({:ok, value}), do: value
  defp credential({:error, _}), do: nil

  defp prepare_launch(%Launch{harness: :codex, own_servers: %{on?: true}} = launch) do
    with {:off, launch} <- Ontic.OwnServers.Codex.prepare(launch), do: prepare_launch(launch)
  end

  defp prepare_launch(%Launch{native?: true, harness: :codex} = launch) do
    env = Ontic.Runtime.ChildEnv.native(launch.profile_home)

    mounts = launch.mcpd_mounts
    {guard, notice} = codex_project(launch)

    with {:ok, flags} <-
           Ontic.Runtime.HookPlan.isolate(launch.executable, env, launch.cwd, mounts, guard) do
      # The flags switch off every server the agent does not mount.
      plan =
        if mounts != [] or notice,
          do: %{Codex.mcp_plan(launch.profile_home, mounts) | disabled: []}

      {:ok,
       noticed(%{launch | argv: launch.argv ++ guard ++ flags, codex_mcp_plan: plan}, notice)}
    end
  end

  defp prepare_launch(%Launch{harness: :codex} = launch) do
    {guard, notice} = codex_project(launch)
    plan = Codex.mcp_plan(launch.profile_home, launch.mcpd_mounts)
    {:ok, noticed(%{launch | argv: launch.argv ++ guard, codex_mcp_plan: plan}, notice)}
  end

  defp prepare_launch(%Launch{harness: :antigravity} = launch),
    do: Ontic.OwnServers.Antigravity.prepare(launch)

  defp prepare_launch(%Launch{harness: :claude} = launch),
    do: {:ok, Ontic.Runtime.ClaudeProject.prepare(launch)}

  defp prepare_launch(launch), do: {:ok, launch}

  defp codex_project(launch) do
    names = ["ontic" | launch.mcpd_mounts]
    Ontic.Runtime.CodexProject.guard(launch.cwd, launch.profile_home, names)
  end

  defp noticed(launch, nil), do: launch

  defp noticed(launch, notice),
    do: update_in(launch.codex_mcp_plan.notices, &(&1 ++ [notice]))

  # Worker repositories and links out of Ontic's state directory belong to
  # their owners. Only Ontic's own workdirs get the global exclusions.
  defp skills_json(%Launch{harness: :antigravity, kind: kind, cwd: cwd}) when kind != :worker do
    path = Path.join([cwd, ".agents", "skills.json"])

    with [_ | _] <- Launch.hidden_skills(),
         root when is_binary(root) <- Normalize.resolve(Ontic.Paths.state_dir(), nil),
         resolved = Normalize.resolve(path, nil),
         true <- resolved != root and Normalize.inside?(resolved, root) do
      with {:ok, settings} <- read_skills_json(path) do
        case Launch.skills_json(settings) do
          nil -> :ok
          json -> Launch.write_skills_json(path, json)
        end
      end
    else
      _ -> :ok
    end
  end

  defp skills_json(_launch), do: :ok

  defp read_skills_json(path) do
    case File.read(path) do
      {:ok, json} ->
        case Jason.decode(json) do
          {:ok, settings} when is_map(settings) -> {:ok, settings}
          _ -> {:error, :invalid_skills_json}
        end

      {:error, :enoent} ->
        {:ok, %{}}

      {:error, _} = error ->
        error
    end
  end

  # Every worker session on a ticket is followed for its track and its
  # slot, whoever starts it: Ontic.Workers, a hold's relaunch or Recovery.
  defp follow_worker(%Session{kind: :worker, ticket_ref: ref} = session) when is_binary(ref) do
    Ontic.Workers.resumed(session)
    Ontic.Workers.Server.watch(session.id, ref)
  end

  defp follow_worker(_session), do: :ok

  # A session reopened in place keeps the mode the owner picked for it, so its
  # harness relaunches asking the owner or gate-answered. The definition keeps
  # its own permission.
  defp narrowed(%Launch{native?: true} = launch, _, _), do: launch

  defp narrowed(launch, %Session{mode: mode}, %{row: %Session{}})
       when mode in [:ask, :gate_answered],
       do: %{launch | permission: mode}

  defp narrowed(launch, _session, _plan), do: launch

  # A row still live in the record starts again in place, with a new bearer. A chat that
  # was made to ask while it had no process says so on its row, which its helpers follow.
  defp reopen!(row, %{permission: permission, profile: profile}) do
    Tokens.revoke(row.id)

    changes = [
      status: :starting,
      profile: profile,
      ended_at: nil,
      end_reason: nil,
      updated_at: DateTime.utc_now()
    ]

    changes =
      if Ontic.Runtime.Profiles.native_policy?(row.harness) or
           (row.kind == :chat and permission == :ask),
         do: [mode: permission || :ask] ++ changes,
         else: changes

    Repo.update_all(from(s in Session, where: s.id == ^row.id), set: changes)

    Repo.reload!(row)
  end

  defp child(session, launch, key, plan, opts) do
    Inbox.move_after_restart(plan.previous, session)
    queue = session.id |> Inbox.waiting() |> Enum.map(&Inbox.Row.message/1)

    last_turn =
      Repo.one(from t in Turn, where: t.session_id == ^session.id, select: max(t.seq)) || 0

    limits =
      Ontic.Env.get(SessionProcess, [])
      |> Keyword.take([
        :idle_ms,
        :idle_recheck_ms,
        :hang_ms,
        :tool_hang_ms,
        :cancel_wait_ms,
        :steer_wait_ms,
        :pace,
        :pace_ms,
        :pace_idle_ms
      ])
      |> Map.new()
      |> Map.merge(Map.new(Keyword.get(opts, :limits, %{})))
      |> SessionProcess.Core.merge_limits(SessionProcess.Core.defaults())

    context =
      case {plan[:takeover_source_id], plan.context} do
        {source_id, fun} when is_binary(source_id) and is_function(fun, 2) ->
          ids = Enum.uniq([source_id, session.id])

          fn current_domain, at ->
            result = fun.(current_domain, at)
            stamp_context_primed!(ids, at)
            result
          end

        {_none, other} ->
          other
      end

    {SessionProcess,
     %{
       session: session,
       side_project: if(session.kind == :side_chat, do: opts[:project]),
       launch: launch,
       key: key,
       registry_key: registry_key(key),
       line_cap: opts[:line_cap],
       test_callers: Ontic.Env.test_callers(),
       core:
         [
           id: session.id,
           kind: session.kind,
           last_seq: session.last_seq,
           fill: session.fill,
           last_turn: last_turn,
           context: context,
           queue: queue,
           seen: Inbox.message_ids(session.id),
           limits: limits
         ] ++ floor(launch, plan)
     }}
  end

  defp stamp_context_primed!(session_ids, at) do
    Repo.update_all(
      from(s in Session, where: s.id in ^session_ids and is_nil(s.context_primed_at)),
      set: [context_primed_at: at, updated_at: DateTime.utc_now()]
    )

    :ok
  rescue
    _ -> :ok
  end

  # The floor's start (ontic.runtime.floor.hello_or_ask_him): a run-free
  # session sends its first prompt at once. A session reopened in place runs
  # in the mode it had dropped to (`narrowed/3`).
  defp floor(launch, _plan), do: [mode: launch.permission]

  defp launch_error({:launch_failed, reason}), do: reason
  defp launch_error(reason), do: reason
end
