defmodule Ontic.Runtime.Gate.Rows do
  @moduledoc """
  The gate's in-memory rows, one per live session, in a public ETS table this
  process owns (ontic.runtime.floor.gate_hot_path). `POST /gate` answers
  allow and deny from them with no database query.

  A session's process opens its row when it starts (`Ontic.Runtime.Session`)
  and closes it at its end. The table owner also monitors the session and
  clears its entries if it exits without closing them.
  The row holds the session's gate context (`Ontic.Runtime.Gate.context/1`),
  its domain and MCP tool snapshot, its ids, its pid and the hash of its
  bearer. Beside it live the gate
  checks by tool-use id, which the cross-check reads, and the
  session allowances the owner grants with Allow for this session.

  The session also publishes here what its harness reports
  (ontic.runtime.session.req.live_catalogs): its command catalog
  (`Ontic.Commands.catalog/2`), its MCP servers' status and the command
  name of each turn a leading command started, all cleared with the row,
  and each agent's last catalog, which outlives the session for the 64
  agents that reported one most recently. Pages read them straight from
  the table, never through this process.
  """
  use GenServer

  @table :ontic_gate
  @last_commands_max 64

  @doc false
  def start_link(_arg), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl GenServer
  def init(nil) do
    :ets.new(@table, [
      :named_table,
      :public,
      :set,
      read_concurrency: true,
      write_concurrency: true
    ])

    {:ok, %{}}
  end

  @doc "Opens a live session's row."
  @spec open(String.t(), map()) :: :ok
  def open(session_id, row), do: GenServer.call(__MODULE__, {:open, session_id, row})

  @doc "Closes a session's row with its checks and allowances."
  @spec close(String.t()) :: :ok
  def close(session_id), do: GenServer.call(__MODULE__, {:close, session_id})

  @impl GenServer
  def handle_call({:open, id, row}, _from, monitors) do
    monitors =
      case {monitors[id], row[:pid]} do
        {{pid, _ref}, pid} ->
          monitors

        {_old, pid} ->
          monitors = forget(monitors, id)

          if is_pid(pid) do
            Map.put(monitors, id, {pid, Process.monitor(pid)})
          else
            monitors
          end
      end

    :ets.insert(@table, {{:row, id}, Map.put(row, :session_id, id)})
    {:reply, :ok, monitors}
  end

  def handle_call({:close, id}, _from, monitors) do
    clear(id)
    {:reply, :ok, forget(monitors, id)}
  end

  def handle_call({:allow_servers, id, servers}, _from, monitors) do
    answer = if get(id), do: put_servers(id, servers), else: {:error, :not_live}
    {:reply, answer, monitors}
  end

  @impl GenServer
  def handle_info({:DOWN, ref, :process, pid, reason}, monitors) do
    case Enum.find(monitors, fn {_id, monitor} -> monitor == {pid, ref} end) do
      {id, _monitor} ->
        row = get(id)
        clear(id)
        notify_helper_down(row, id, reason)
        reconcile_crashed(row, id, reason)
        {:noreply, Map.delete(monitors, id)}

      nil ->
        {:noreply, monitors}
    end
  end

  defp put_servers(id, servers) do
    for {server, digest} <- servers,
        do: :ets.insert(@table, {{:allow, id, {:own_server, server}}, digest})

    for [server] <- :ets.match(@table, {{:allow, id, {:own_server, :"$1"}}, :_}),
        not is_map_key(servers, server),
        do: :ets.delete(@table, {:allow, id, {:own_server, server}})

    :ok
  end

  # Session.init closes the row on a launch failure. Recovery owns that outcome.
  defp notify_helper_down(%{kind: :helper}, id, reason) do
    Phoenix.PubSub.broadcast(
      Ontic.PubSub,
      Ontic.Runtime.topic(id),
      {:helper_session_down, id, reason}
    )
  end

  defp notify_helper_down(_row, _id, _reason), do: :ok

  # When a chat or worker session process dies abnormally without running
  # finish/1 (e.g. :kill / OOM), reap its zombie DB row and relaunch if
  # undelivered inbox messages are waiting.
  defp reconcile_crashed(%{kind: kind} = row, id, reason) when kind in [:chat, :worker] do
    if abnormal_exit?(reason) do
      callers = row[:test_callers]

      Task.Supervisor.start_child(Ontic.Ops.Health.Tasks, fn ->
        Ontic.Env.adopt_callers(callers)

        try do
          Ontic.Runtime.reap_crashed_session(id, :crashed)
          relaunch_if_waiting(id)
        rescue
          _ -> :ok
        catch
          _, _ -> :ok
        end
      end)
    end

    :ok
  end

  defp reconcile_crashed(_row, _id, _reason), do: :ok

  defp abnormal_exit?(:normal), do: false
  defp abnormal_exit?(:shutdown), do: false
  defp abnormal_exit?({:shutdown, _}), do: false
  defp abnormal_exit?(_), do: true

  defp relaunch_if_waiting(id) do
    if Ontic.Runtime.Inbox.waiting(id) != [] do
      case Ontic.Repo.get(Ontic.Sessions.Session, id) do
        %Ontic.Sessions.Session{kind: :worker} = row ->
          opts = [
            kind: :worker,
            resume: row,
            ticket_ref: row.ticket_ref,
            worktree: row.worktree,
            harness: row.harness,
            profile: row.profile,
            model: row.model,
            effort: row.effort,
            domain: row.domain
          ]

          _ = Ontic.Runtime.start_session(row.agent_id, opts)
          :ok

        %Ontic.Sessions.Session{kind: :chat, thread_id: thread_id} when is_binary(thread_id) ->
          case Ontic.Threads.get(thread_id) do
            %{archived_at: nil, agent_id: agent_id} when is_binary(agent_id) ->
              _ = Ontic.Runtime.start_session(agent_id, kind: :chat, thread_id: thread_id)
              :ok

            _archived_or_missing ->
              :ok
          end

        %Ontic.Sessions.Session{kind: :chat} = row ->
          _ = Ontic.Runtime.start_session(row.agent_id, kind: :chat, thread_id: nil)
          :ok

        _ ->
          :ok
      end
    end
  rescue
    _ -> :ok
  end

  defp forget(monitors, id) do
    {monitor, monitors} = Map.pop(monitors, id)
    if monitor, do: Process.demonitor(elem(monitor, 1), [:flush])
    monitors
  end

  defp clear(session_id) do
    :ets.delete(@table, {:row, session_id})
    :ets.match_delete(@table, {{:check, session_id, :_}, :_})
    :ets.match_delete(@table, {{:cwd, session_id, :_}, :_})
    :ets.match_delete(@table, {{:allow, session_id, :_}, :_})
    :ets.delete(@table, {:commands, session_id})
    :ets.delete(@table, {:mcp_status, session_id})
    :ets.match_delete(@table, {{:turn_command, session_id, :_}, :_})
    :ok
  end

  @doc "A live session's row, or nil."
  @spec get(String.t() | nil) :: map() | nil
  def get(nil), do: nil

  def get(session_id) do
    case :ets.lookup(@table, {:row, session_id}) do
      [{_key, row}] -> row
      [] -> nil
    end
  end

  @doc """
  The row of the session `session_id` names, when `token` is the bearer
  Ontic issued to it: `{:ok, row}` or `:error`.
  """
  @spec authorize(term(), term()) :: {:ok, map()} | :error
  def authorize(session_id, token) when is_binary(session_id) and is_binary(token) do
    with %{token_hash: hash} = row <- get(session_id),
         true <- valid_token?(row, hash, token) do
      {:ok, row}
    else
      _ -> :error
    end
  end

  def authorize(_session_id, _token), do: :error

  defp valid_token?(%{native?: true, session_id: id}, hash, token),
    do: Plug.Crypto.secure_compare(token, Ontic.Runtime.HookPlan.token(id, hash))

  defp valid_token?(_, hash, token),
    do: Plug.Crypto.secure_compare(hash, Ontic.Sessions.McpToken.hash(token))

  @doc "Updates a live session's row; only its own process calls it."
  @spec update(String.t(), (map() -> map())) :: :ok
  def update(session_id, fun) do
    case get(session_id) do
      nil ->
        :ok

      row ->
        # A timeout fallback can close the row while the session prepares an update.
        :ets.update_element(@table, {:row, session_id}, {2, fun.(row)})
        :ok
    end
  end

  @doc "The live session's resolved autonomy map, or nil when no live row exists."
  @spec autonomy(String.t() | nil) :: Ontic.Autonomy.t() | nil
  def autonomy(session_id) do
    case get(session_id) do
      %{autonomy: %{} = autonomy} -> autonomy
      _ -> nil
    end
  end

  @doc "Updates a live session row's resolved autonomy grants in place."
  @spec update_autonomy(String.t(), map() | nil) :: :ok
  def update_autonomy(session_id, autonomy) do
    effective = Ontic.Autonomy.effective(autonomy, nil)
    update(session_id, &Map.put(&1, :autonomy, effective))
  end

  @doc """
  Refreshes the resolved autonomy grants on every live session row belonging
  to `project` (struct or id) so UI/owner autonomy toggles take effect
  immediately without restarting running sessions.
  """
  @spec refresh_for_project(Ontic.Projects.Project.t() | String.t() | nil) :: :ok
  def refresh_for_project(nil), do: :ok

  def refresh_for_project(project_or_id) do
    with true <- :ets.whereis(@table) != :undefined,
         %Ontic.Projects.Project{id: project_id} = project <- resolve_project(project_or_id) do
      for {{:row, sid}, %{project_id: ^project_id} = row} <- all_rows() do
        version = safe_current_version(row[:agent_id])
        update_autonomy(sid, Ontic.Autonomy.effective(project, version))
      end

      :ok
    else
      _ -> :ok
    end
  end

  @doc """
  Refreshes the resolved autonomy grants on every live session row running
  `agent` (struct or id), using `version` (or the agent's current version).
  """
  @spec refresh_for_agent(
          Ontic.Agents.Agent.t() | String.t() | nil,
          Ontic.Agents.Version.t() | nil
        ) :: :ok
  def refresh_for_agent(agent_or_id, version \\ nil)
  def refresh_for_agent(nil, _version), do: :ok

  def refresh_for_agent(agent_or_id, version) do
    with true <- :ets.whereis(@table) != :undefined,
         agent_id when is_binary(agent_id) <- agent_id(agent_or_id) do
      version = version || safe_current_version(agent_id)

      for {{:row, sid}, %{agent_id: ^agent_id} = row} <- all_rows() do
        project = resolve_project(row[:project_id])
        update_autonomy(sid, Ontic.Autonomy.effective(project, version))
      end

      :ok
    else
      _ -> :ok
    end
  end

  defp all_rows do
    :ets.select(@table, [{{{:row, :"$1"}, :"$2"}, [], [{{{{:row, :"$1"}}, :"$2"}}]}])
  rescue
    ArgumentError -> []
  end

  defp resolve_project(%Ontic.Projects.Project{} = project), do: project

  defp resolve_project(id) when is_binary(id) do
    Ontic.Projects.get(id, as: :owner)
  rescue
    _ -> nil
  end

  defp resolve_project(_), do: nil

  defp agent_id(%Ontic.Agents.Agent{id: id}), do: id
  defp agent_id(id) when is_binary(id), do: id
  defp agent_id(_), do: nil

  defp safe_current_version(nil), do: nil

  defp safe_current_version(agent_id) do
    case Ontic.Agents.get(agent_id) do
      nil -> nil
      agent -> Ontic.Agents.current_version(agent)
    end
  rescue
    _ -> nil
  end

  @doc "Records the gate's answer for a tool-use id."
  @spec checked!(String.t(), String.t() | {String.t(), String.t()} | nil, atom()) :: :ok
  def checked!(_session_id, nil, _answer), do: :ok

  def checked!(session_id, tool_use_id, answer) do
    :ets.insert(@table, {{:check, session_id, tool_use_id}, answer})
    :ok
  end

  @doc """
  Keeps the folder the shell stands in for a tool-use id, as the harness's own hook names it.
  The permission request that follows does not name it.
  """
  @spec put_cwd(String.t() | nil, String.t() | nil, String.t() | nil) :: :ok
  def put_cwd(session_id, tool_use_id, cwd)
      when is_binary(session_id) and is_binary(tool_use_id) do
    :ets.insert(@table, {{:cwd, session_id, tool_use_id}, cwd})
    :ok
  rescue
    # With no table nothing is kept, and the call goes on to the gate.
    ArgumentError -> :ok
  end

  def put_cwd(_session_id, _tool_use_id, _cwd), do: :ok

  @doc "The folder `put_cwd/3` kept for a tool-use id, or nil."
  @spec cwd(String.t() | nil, String.t() | nil) :: String.t() | nil
  def cwd(session_id, tool_use_id), do: lookup({:cwd, session_id, tool_use_id})

  @doc "The gate's recorded answer for a tool-use id, or for one with its call's digest, or nil."
  @spec verdict(String.t(), String.t() | {String.t(), String.t()}) :: atom()
  def verdict(session_id, tool_use_id),
    do: :ets.lookup_element(@table, {:check, session_id, tool_use_id}, 2, nil)

  @doc "Whether the gate answered for a tool-use id."
  @spec checked?(String.t(), String.t()) :: boolean()
  def checked?(session_id, tool_use_id), do: verdict(session_id, tool_use_id) != nil

  @doc """
  Whether the session is to be pointed to the desktop driver in place of `program`: yes the
  first time, and again for that very call, whose id two checks can ask about.
  """
  @spec point_once?(String.t(), String.t(), String.t() | nil) :: boolean()
  def point_once?(session_id, program, tool_use_id) do
    key = {:allow, session_id, {:pointed, program}}

    :ets.insert_new(@table, {key, tool_use_id}) or
      (is_binary(tool_use_id) and lookup(key) == tool_use_id)
  end

  @doc "Records Allow for this session for a session key (`Ontic.Runtime.Gate.session_key/1`)."
  @spec allow_session!(String.t(), String.t() | {:cross_domain, term()}) :: :ok
  def allow_session!(session_id, key) do
    :ets.insert(@table, {{:allow, session_id, key}, true})
    :ok
  end

  @doc "Whether the owner allowed a session key for this session."
  @spec session_allowed?(String.t(), String.t() | {:cross_domain, term()}) :: boolean()
  def session_allowed?(session_id, key), do: :ets.member(@table, {:allow, session_id, key})

  # `allow_session!/2` alone writes true. A key marked `:pointed` holds the id of a call and an
  # own server the digest of its setup, and neither is an Allow for this session.
  @allowed {{:allow, :_, :_}, true}

  @doc "Whether an Allow for this session counts in any session now."
  @spec any_allowed?() :: boolean()
  def any_allowed?, do: :ets.match(@table, @allowed, 1) != :"$end_of_table"

  @doc "Takes back every Allow for this session, in all sessions."
  @spec take_allowed_back() :: :ok
  def take_allowed_back do
    :ets.match_delete(@table, @allowed)
    :ok
  end

  @doc """
  Sets which of the servers its program has set up itself the owner allowed in this thread,
  each with the digest of its setup then, in place of those before. Only `Ontic.OwnServers.Allowances` calls it, which keeps
  them. The table's owner writes them, as it closes the row, so a session that ended first
  takes none.
  """
  @spec allow_servers(String.t(), %{String.t() => String.t()}) :: :ok | {:error, :not_live}
  def allow_servers(session_id, servers),
    do: GenServer.call(__MODULE__, {:allow_servers, session_id, servers})

  @doc """
  Whether the owner's Allow in this thread counts for `server` from `source`, as `row` knows
  that server. The digest covers the source too. One write puts a report's sources and
  digests in the row, so an older yes never meets a newer server.
  """
  @spec server_allowed?(map() | nil, String.t(), String.t() | nil) :: boolean()
  def server_allowed?(%{session_id: id} = row, server, source) do
    digest = Map.get(row[:own_same] || %{}, {server, source})
    digest != nil and lookup({:allow, id, {:own_server, server}}) == digest
  end

  def server_allowed?(nil, _server, _source), do: false

  @doc """
  Records the owner's Allow for this session on a cross-domain message: the
  sender session's later messages to `domain` deliver with no notice until
  the session ends, when `close/1` clears it with its other allowances.
  """
  @spec allow_cross_domain!(String.t(), :work | :personal) :: :ok
  def allow_cross_domain!(session_id, domain),
    do: allow_session!(session_id, {:cross_domain, domain})

  @doc "Whether the owner allowed this session's messages to `domain` for the session."
  @spec cross_domain_allowed?(String.t(), :work | :personal) :: boolean()
  def cross_domain_allowed?(session_id, domain),
    do: session_allowed?(session_id, {:cross_domain, domain})

  @doc """
  Publishes a live session's command catalog and keeps it as agent
  `agent_id`'s last one. Only the session's own process calls it.
  """
  @spec put_commands(String.t(), String.t() | nil, map()) :: :ok
  def put_commands(session_id, agent_id, catalog) do
    :ets.insert(@table, {{:commands, session_id}, catalog})
    if agent_id, do: put_last_commands(agent_id, catalog)
    :ok
  end

  # Writes are rare (a catalog per session start or change), so the cap
  # trims by scanning the last-catalog keys after each one.
  defp put_last_commands(agent_id, catalog) do
    :ets.insert(
      @table,
      {{:last_commands, agent_id}, {System.unique_integer([:monotonic]), catalog}}
    )

    stamps =
      :ets.select(@table, [{{{:last_commands, :"$1"}, {:"$2", :_}}, [], [{{:"$2", :"$1"}}]}])

    over = length(stamps) - @last_commands_max

    if over > 0 do
      stamps
      |> Enum.sort()
      |> Enum.take(over)
      |> Enum.each(fn {_stamp, agent} -> :ets.delete(@table, {:last_commands, agent}) end)
    end
  end

  @doc "A live session's command catalog, or nil before its harness reported one."
  @spec commands(String.t()) :: map() | nil
  def commands(session_id), do: lookup({:commands, session_id})

  @doc "The last catalog a session of agent `agent_id` reported, or nil."
  @spec last_commands(String.t()) :: map() | nil
  def last_commands(agent_id) do
    case lookup({:last_commands, agent_id}) do
      {_stamp, catalog} -> catalog
      nil -> nil
    end
  end

  @doc "Publishes a live session's MCP server status. Only its own process calls it."
  @spec put_mcp_status(String.t(), map()) :: :ok
  def put_mcp_status(session_id, status) do
    :ets.insert(@table, {{:mcp_status, session_id}, status})
    :ok
  end

  @doc """
  A live session's MCP server status (`%{servers, updated_at}`), or nil. Each of the
  program's own servers says whether the owner allowed it in this thread (`allowed?`).
  """
  @spec mcp_status(String.t()) :: map() | nil
  def mcp_status(session_id) do
    with %{servers: servers} = status <- lookup({:mcp_status, session_id}) do
      row = get(session_id)
      %{status | servers: Enum.map(servers, &allowed(&1, row))}
    end
  end

  defp allowed(%{own?: true, name: name} = server, row),
    do: Map.put(server, :allowed?, server_allowed?(row, name, server[:source]))

  defp allowed(server, _row), do: server

  @doc "Records the command a live session's turn started with. Only its own process calls it."
  @spec put_turn_command(String.t(), %{turn: pos_integer(), name: String.t()}) :: :ok
  def put_turn_command(session_id, %{turn: turn, name: name}) do
    :ets.insert(@table, {{:turn_command, session_id, turn}, name})
    :ok
  end

  @doc "The command each of a live session's turns started with, by turn number."
  @spec turn_commands(String.t()) :: %{pos_integer() => String.t()}
  def turn_commands(session_id) do
    @table
    |> :ets.match({{:turn_command, session_id, :"$1"}, :"$2"})
    |> Map.new(fn [turn, name] -> {turn, name} end)
  end

  defp lookup(key) do
    case :ets.lookup(@table, key) do
      [{_key, value}] -> value
      [] -> nil
    end
  end
end
