defmodule Ontic.Harness.Antigravity do
  @moduledoc """
  Agents on Antigravity (ontic.harness.acp): the unmodified `agy acp` on
  the ACP core in `Ontic.Harness.ACP`, pinned to what spike S0a recorded
  on agy 1.5.24.

  The launch is the agy agent shim by its absolute path with `acp` and the
  folder of Ontic's hook (`argv/1`): never `--override_user_agent_name` or
  `--cloud_code_endpoint`, no `--sandbox` (ontic.decision.friction_floor)
  and never `--dangerously-skip-permissions`. The shim sets
  `AGENT_REALM_PROFILE=antigravity-default` and agy uses its one home,
  `.gemini` in the home Ontic runs with. Ontic keeps no second
  account, never rotates one and never reads agy's credential files.

  `session/new` carries the definition's instructions in
  `_meta.antigravity.systemPrompt.append` (agy advertises append only) and
  lists Ontic's `/mcp` and the definition's mcpd mounts as HTTP servers,
  which S0a showed agy's MCP client takes although it does not advertise
  it. A resume sends fresh MCP servers and keeps the existing system prompt. The definition's model is set
  with `session/set_config_option` before the first prompt, split into
  model and thinking level when it names both (gemini-4-neon-xhigh).

  The floor (ontic.runtime.floor). Ontic never passes
  `--dangerously-skip-permissions`, so agy asks permission for each tool
  call (its default mode) and the owner's live pick of Ask me still reaches
  it. The owner's own allow rules or Turbo would let a call run unasked, so
  a hook makes agy ask for every MCP call (`Ontic.Harness.Antigravity.Hook`). That request is where the gate checks the call: Ontic answers a
  run-free or gate-answered session's requests at once from
  `Gate.answer/2`. Run free has no shell floor
  (ontic.runtime.floor.run_free_no_floor), so every request gets
  `allow_once` except an unmounted server's tool and a Slack, Jira or
  mcpd-questions write, which get `reject_once`. The reply carries no reason, so the agent reads only that
  the call was rejected. A plugin hook of the owner's that posts to `POST /gate`
  runs before agy asks (S0a), and a call it took through the gate is answered
  from that check instead of a second one. No request reaches
  the owner unless the session asks them. Ask-first sessions turn each request
  into an ask hold; Ontic's own tools get `allow_once` at once in every
  mode.

  agy tool calls reach the thread and the cross-check as `tool_started`
  events named as the gate reads them: `run_command` as Bash,
  `mcp_<server>_<tool>` as `mcp__<server>__<tool>`, and `call_mcp_tool`,
  agy's lazy MCP call, as `mcp__<ServerName>__<ToolName>` with its
  Arguments. An MCP server the definition does not
  mount keeps the session running with its tools denied and one warning
  line. With the owner's switch on, those the owner set up in agy go to the gate as own
  servers (`Ontic.OwnServers.Antigravity`).

  History comes from agy's store, never a second agy
  (`Ontic.Harness.ACP.AgyStore`). The S0a quota error was never observed,
  so a prompt error whose text names a quota or rate limit ends the turn as
  :quota, with the reset time from its text or else from `Ontic.Usage`.

  A subagent agy starts with `invoke_subagent` runs as a conversation of
  its own in the same store. When the call or its result names that
  conversation (`conversationId`), the subagent takes its id, and
  `subagent_history/3` reads it from the store; a subagent known only by
  its call finds its conversation through the call's stored result.

  agy 1.5.27 runs `invoke_subagent` in the background: the call completes
  with no output as soon as the subagent starts (`async_launch?`), and the
  subagent's own tool calls and permission requests arrive on the parent's
  stream with ids `<conversation uuid>:<call id>` (`subagent_child/1`).
  A conversation's calls find their launch in the parent's store
  (`AgyStore.call_id_for_subagent/2`) when the file is there, while a
  plugin hook sees each one under its bare call id.

  Config, `config :ontic, Ontic.Harness.Antigravity`: `:home` (the agy
  home, default `.gemini` in Ontic's home),
  `:gate`, `:usage` and `:sqlite3`.
  """
  @behaviour Ontic.Harness
  @behaviour Ontic.Harness.ACP

  alias Ontic.Mcpd.Keys
  alias Ontic.Harness.ACP
  alias Ontic.Harness.ACP.{AgyStore, Canary}
  alias Ontic.Harness.Subagent
  alias Ontic.Ops.Disk
  alias Ontic.Runtime.Gate.Normalize
  alias Ontic.Runtime.Launch
  alias Ontic.Schedules.Cadence

  @recording Path.expand("../../../test/fixtures/acp/agy_initialize_reply.json", __DIR__)
  @external_resource @recording
  @recorded @recording |> File.read!() |> Jason.decode!() |> get_in(["msg", "result"])

  @unnamed "an unnamed MCP server"
  @unsure "an MCP server with an unsure name"
  @quota ~r/quota|rate.?limit|RESOURCE_EXHAUSTED|\b429\b|usage limit|limit (?:reached|exceeded)/i
  # An error in the log always carries the code of a limit, so there only the
  # words of one count.
  @limit ~r/\b(?:usage|rate|spending) limit\b|quota (?:reached|exceeded|exhausted|will reset)|(?:reached|exceeded|exhausted) your[^.]* quota/i
  @log_prompt "ACP Request received: session/prompt"
  @log_error ~r/\] agent executor error: (?:generating and executing: )?(?:transport error \([^)]*\): )?(.*)\z/
  @log_tail 262_144
  @log_wait 1_000
  # A turn's end waits for it.
  @look_ms 1_500
  @timestamp ~r/\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:\d{2})/

  @doc "The initialize reply S0a recorded on agy 1.5.24."
  @spec recording() :: map()
  def recording, do: @recorded

  @doc "The one agy home: `.gemini` in Ontic's home unless config names another."
  @spec home() :: Path.t()
  def home,
    do: Keyword.get_lazy(config(), :home, fn -> Path.join(Ontic.Paths.home(), ".gemini") end)

  ## Launch

  @doc "The launch's own argv: Antigravity adds no flag."
  @impl Ontic.Harness
  def argv(%Launch{argv: argv}), do: argv

  @impl Ontic.Harness
  def handshake(%Launch{} = launch) do
    ACP.start(__MODULE__, launch,
      harness: :antigravity,
      gate: Keyword.get(config(), :gate, Ontic.Runtime.Gate),
      home: home(),
      extra: %{
        mcpd: launch.mcpd,
        note: launch.own_servers && launch.own_servers.note,
        since: DateTime.utc_now(),
        checkpoint: -1
      }
    )
  end

  @impl Ontic.Harness
  def handle_line(line, state) do
    {events, lines, state} = ACP.handle_line(line, state)

    if Enum.any?(events, &match?({end_, _} when end_ in [:turn_done, :turn_failed], &1)) do
      {compacted, state} = compacted(state)
      {compacted ++ events, lines, state}
    else
      {events, lines, state}
    end
  end

  # agy says nothing on the wire when it compacts the context, so its store tells at the end of
  # each turn (ontic.harness.acp.req.compaction). What was there before this process is history.
  defp compacted(%{acp_id: id, extra: %{since: since, checkpoint: last}} = state)
       when is_binary(id) do
    with true <- File.regular?(AgyStore.path(state.home, id)),
         {:ok, [_ | _] = found} <-
           AgyStore.compactions(%{"home" => state.home, "id" => id},
             after: last,
             timeout: @look_ms
           ) do
      events =
        for %{at: at} = one <- found, at != nil and since?(at, since) do
          info = Map.take(one, [:message_id, :at, :pre_tokens, :post_tokens, :summary?])
          {:compacted, Map.reject(info, fn {_key, value} -> value == nil end)}
        end

      checkpoint = AgyStore.step_of(List.last(found).message_id)
      {events, %{state | extra: %{state.extra | checkpoint: checkpoint}}}
    else
      _none -> {[], state}
    end
  end

  defp compacted(state), do: {[], state}

  defp since?(at, since) do
    {:ok, at, _offset} = DateTime.from_iso8601(at)
    not DateTime.before?(at, since)
  end

  @impl Ontic.Harness
  defdelegate command(command, state), to: ACP

  @impl Ontic.Harness
  defdelegate classify_exit(status, stderr_tail, state), to: ACP

  @impl Ontic.Harness
  defdelegate handshake_wait_ms(), to: ACP

  @doc """
  Whether the next session can resume the one a pointer names: its store
  file is there, and agy's last initialize reply (the recording before any)
  advertised resume or load.
  """
  @impl Ontic.Harness
  def resumable?(pointer) do
    match?({:ok, _path}, AgyStore.locate(pointer)) and
      ACP.resumes?(ACP.last_capabilities(:antigravity, ACP.capabilities(@recorded)))
  end

  @impl Ontic.Harness
  def history(pointer), do: AgyStore.read(pointer)

  @doc """
  The transcript of a subagent agy ran as conversation `work_id`, or as the
  conversation the stored result of call `work_id` names, read from its
  store file inside `<home>/antigravity-cli/conversations/`
  (ontic.harness.acp.req.subagent_projection). `{:error, :gone}` when agy
  keeps no such conversation.
  """
  @impl Ontic.Harness
  def subagent_history(pointer, work_id, opts)

  def subagent_history(%{"home" => "/" <> _ = home} = pointer, work_id, opts) do
    conversations = Path.join([home, "antigravity-cli", "conversations"])

    with {:ok, id} <- conversation(pointer, work_id),
         {:ok, _path} <- Subagent.contained_file(AgyStore.path(home, id), [conversations], opts),
         {:ok, page} <- AgyStore.window(%{"home" => home, "id" => id}, nil, nil) do
      page.messages
      |> Enum.reject(&(&1.role == :compaction))
      |> Subagent.finish(page.cursor != nil, opts)
    end
  end

  def subagent_history(_pointer, _work_id, _opts), do: {:error, :gone}

  defp conversation(%{"home" => home} = pointer, work_id) do
    if match?({:ok, _}, AgyStore.locate(%{"home" => home, "id" => work_id})) do
      {:ok, work_id}
    else
      with %{output: output} <- AgyStore.call(pointer, work_id),
           id when is_binary(id) <- conversation_id(output) do
        {:ok, id}
      else
        _ -> {:error, :gone}
      end
    end
  end

  @doc """
  The conversation an `invoke_subagent` call or result names: its
  `conversationId` (or `conversation_id`) in a JSON object or in the text,
  when it is a plain id. Nil otherwise.
  """
  @spec conversation_id(term()) :: String.t() | nil
  def conversation_id(%{} = map) do
    Enum.find_value(["conversationId", "conversation_id"], fn key ->
      if Subagent.valid_id?(map[key]), do: map[key]
    end)
  end

  def conversation_id(text) when is_binary(text) do
    case Jason.decode(text) do
      {:ok, %{} = map} ->
        conversation_id(map)

      _not_json ->
        case Regex.run(~r/conversation_?id"?\s*[:=]\s*"?([A-Za-z0-9][A-Za-z0-9_-]{0,127})/i, text) do
          [_, id] -> id
          nil -> nil
        end
    end
  end

  def conversation_id(_value), do: nil

  ## The ACP callbacks

  @doc "What a session with agy's own MCP servers leaves out, or why they stay off."
  @impl Ontic.Harness.ACP
  def opened(%{extra: %{note: "" <> _ = note}}), do: [{:notice, %{text: note, severity: :info}}]
  def opened(_state), do: []

  @impl Ontic.Harness.ACP
  def open_params(:new, state) do
    base = %{"cwd" => state.cwd, "mcpServers" => mcp_servers(state)}

    case state.instructions do
      "" -> base
      text -> Map.put(base, "_meta", %{"antigravity" => %{"systemPrompt" => %{"append" => text}}})
    end
  end

  def open_params(_resume_or_load, state),
    do: %{"cwd" => state.cwd, "mcpServers" => mcp_servers(state)}

  @doc """
  The MCP servers of a session: Ontic's `/mcp` with the session's bearer,
  then one entry per mcpd mount, shaped as the profile manager renders mcpd
  entries for Antigravity. All HTTP.
  """
  @spec mcp_servers(ACP.t()) :: [map()]
  def mcp_servers(state) do
    bearer = if state.token, do: [header("Authorization", "Bearer " <> state.token)], else: []

    ontic = %{
      "type" => "http",
      "name" => "ontic",
      "url" => Launch.agent_url() <> "/mcp",
      "headers" => bearer
    }

    [ontic | Enum.map(state.mcpd_mounts, &mount(&1, state))]
  end

  defp mount(name, state) do
    mcpd = state.extra[:mcpd]

    headers = [
      {"X-Mcpd-Client", "antigravity"},
      {"X-Mcpd-Profile", Keys.profile_header(:antigravity, nil)},
      {"X-Mcpd-Token", mcpd[:token]},
      {"X-Mcpd-Ontic-Session", mcpd[:session_token]}
    ]

    %{
      "type" => "http",
      "name" => name,
      "url" => mcpd_url() <> "/mcp/" <> name,
      "headers" => for({name, value} <- headers, is_binary(value), do: header(name, value))
    }
  end

  defp header(name, value), do: %{"name" => name, "value" => value}

  @doc """
  The subagent an `invoke_subagent` call starts, as `ACP.subagent/2` reads
  it, with the conversation its update names, in `_meta`, `rawInput` or an
  already finished result, as its id. `invoke_subagent` only launches it
  (`async_launch?`).
  """
  @impl Ontic.Harness.ACP
  def subagent_call(update, %{name: "run_workflow"} = tool) do
    # agy tells the start and the end, and each agent's own calls. It keeps
    # the phases and the answers to itself.
    %{
      work_id: tool.call_id,
      call_id: tool.call_id,
      name: text(input(update)["Description"]) || "Workflow",
      workflow: %{phases: [], agents: [], untold?: true}
    }
  end

  def subagent_call(update, %{name: "swarm"} = tool) do
    case input(update) do
      %{"action" => "add"} = add ->
        %{
          work_id: tool.call_id,
          call_id: tool.call_id,
          name: text(add["name"]) || "Swarm worker",
          agent_type: "Swarm worker",
          async_launch?: true
        }

      _other ->
        nil
    end
  end

  def subagent_call(update, tool) do
    with %{} = work <- ACP.subagent(update, tool) do
      meta = if is_map(update["_meta"]), do: update["_meta"]["antigravity"]

      found =
        Enum.find_value([meta, update["rawInput"], update["rawOutput"]], &conversation_id/1)

      work = if found, do: %{work | work_id: found}, else: work
      if tool.name == "invoke_subagent", do: Map.put(work, :async_launch?, true), else: work
    end
  end

  defp input(%{"rawInput" => %{} = input}), do: input
  defp input(%{"args" => %{} = input}), do: input
  defp input(_update), do: %{}

  @doc """
  What a call leaves running (probes own_background, own_server and
  own_timer): `run_command` goes on in the background once agy stops
  waiting for it, a daemon also after the turn, and `schedule` is a timer or,
  with a cron rule, a loop. Each call stays open until its work ends.
  """
  @impl Ontic.Harness.ACP
  def own_job(update, %{name: "schedule"}) do
    input = input(update)
    cron = text(input["CronExpression"])

    {:now,
     %{
       kind: "schedule",
       shows: if(cron, do: :loop, else: :timer),
       name: text(input["Prompt"]),
       every: cron && Cadence.phrase(cron),
       cron: cron,
       in_seconds:
         if(is_nil(cron) and is_number(input["DurationSeconds"]), do: input["DurationSeconds"]),
       daemon?: input["IsDaemon"] == true
     }
     |> Map.reject(fn {_key, value} -> is_nil(value) end)}
  end

  def own_job(update, %{kind: :shell} = tool) do
    input = input(update)

    if is_map_key(input, "WaitMsBeforeAsync") do
      job = %{
        kind: "command",
        shows: :command,
        name: text(input["toolSummary"]),
        command: tool.gate.input["command"],
        daemon?: input["IsDaemon"] == true
      }

      {:left, Map.reject(job, fn {_key, value} -> is_nil(value) end)}
    end
  end

  def own_job(_update, _tool), do: nil

  @child ~r/\A([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}):./i

  @doc """
  The subagent conversation a `<conversation uuid>:<call id>` tool call id
  names, or nil for the parent's own call.
  """
  @impl Ontic.Harness.ACP
  def subagent_child(call_id) when is_binary(call_id) do
    case Regex.run(@child, call_id, capture: :all_but_first) do
      [conversation] -> conversation
      nil -> nil
    end
  end

  def subagent_child(_call_id), do: nil

  @doc "The `invoke_subagent` call that launched `conversation`, from the parent's store, or nil."
  @impl Ontic.Harness.ACP
  def subagent_launch(conversation, state),
    do: AgyStore.call_id_for_subagent(%{"home" => state.home, "id" => state.acp_id}, conversation)

  @doc "Whether agy's store says it stopped the reply `text` and tried again."
  @impl Ontic.Harness.ACP
  def stopped_reply?(text, state),
    do: AgyStore.stopped_reply?(%{"home" => state.home, "id" => state.acp_id}, text)

  @impl Ontic.Harness.ACP
  def store(id, state) when is_binary(id), do: AgyStore.path(state.home, id)
  def store(_id, _state), do: nil

  @doc """
  The config to set once a session opens: the definition's model, split
  into agy's model and thinking level when it names a level agy lists.
  """
  @impl Ontic.Harness.ACP
  def configure(result, %{model: model}) when is_binary(model) and model != "" do
    options = result["configOptions"] || []
    models = values(options, "model")

    wanted =
      if model in models,
        do: [{"model", model}],
        else: split(model, models, values(options, "thought_level")) || [{"model", model}]

    Enum.reject(wanted, fn {id, value} -> current(options, id) == value end)
  end

  def configure(_result, _state), do: []

  defp values(options, id) do
    for %{"id" => ^id, "options" => list} <- options, %{"value" => v} <- list, do: v
  end

  defp current(options, id), do: Enum.find_value(options, &(&1["id"] == id && &1["currentValue"]))

  defp split(model, models, levels) do
    Enum.find_value(levels, fn level ->
      base = String.replace_suffix(model, "-" <> level, "")
      if base != model and base in models, do: [{"model", base}, {"thought_level", level}]
    end)
  end

  @doc """
  An agy tool call as Ontic reads it. `run_command` is Bash to the gate and
  the thread; `mcp_<server>_<tool>` is `mcp__<server>__<tool>`, the server
  matched against the session's known servers first, and denied when two of them match; `call_mcp_tool` is
  `mcp__<ServerName>__<ToolName>` with its Arguments, and one that names no
  server reads as a server nobody mounts, so it is denied; `list_resources`
  and `read_resource` read as tools of the server they name; a delete reads as
  an `rm` of its path, so the gate's allowed roots apply; anything else
  keeps agy's name.
  """
  @impl Ontic.Harness.ACP
  def tool(call, state) do
    name = call["name"] || ""
    input = if is_map(call["rawInput"]), do: call["rawInput"], else: call["args"] || %{}
    path = path(call, input)

    base = %{
      call_id: call["toolCallId"] || "",
      name: name,
      kind: kind(call["kind"]),
      summary: ACP.clip(call["title"] || name),
      server: nil,
      gate: %{tool: name, input: input}
    }

    base = if path, do: Map.put(base, :path, path), else: base

    cond do
      name == "call_mcp_tool" ->
        server = text(input["ServerName"]) || @unnamed
        gate = "mcp__" <> Normalize.mcp_name(server) <> "__" <> (text(input["ToolName"]) || "")
        args = if is_map(input["Arguments"]), do: input["Arguments"], else: %{}
        base = Map.put(base, :nameless?, server == @unnamed)
        %{base | name: gate, kind: :mcp, server: server, gate: %{tool: gate, input: args}}

      name in ["list_resources", "read_resource"] ->
        server = text(input["ServerName"]) || @unnamed
        gate = "mcp__" <> Normalize.mcp_name(server) <> "__" <> name
        base = Map.put(base, :nameless?, server == @unnamed)
        %{base | name: gate, kind: :mcp, server: server, gate: %{tool: gate, input: input}}

      String.starts_with?(name, "mcp_") ->
        {server, tool} = mcp(name, state)
        gate = "mcp__" <> Normalize.mcp_name(server) <> "__" <> tool
        base = Map.merge(base, %{guessed?: true, nameless?: server == @unsure})
        %{base | name: gate, kind: :mcp, server: server, gate: %{tool: gate, input: input}}

      call["kind"] == "execute" or name == "run_command" ->
        command = input["CommandLine"] || input["command"] || call["title"] || ""

        %{
          base
          | name: "Bash",
            kind: :shell,
            summary: ACP.clip(command),
            gate: %{tool: "Bash", input: %{"command" => command}}
        }

      call["kind"] == "delete" and is_binary(path) ->
        %{base | gate: %{tool: "Bash", input: %{"command" => "rm -- " <> shell_quote(path)}}}

      true ->
        base
    end
  end

  defp mcp("mcp_" <> rest, state) do
    known = Enum.uniq(state.mounts ++ state.foreign ++ own(state))

    case Enum.filter(known, &String.starts_with?(rest, Normalize.mcp_name(&1) <> "_")) do
      [] ->
        case String.split(rest, "_", parts: 2) do
          [server, tool] -> {server, tool}
          [server] -> {server, ""}
        end

      [server] ->
        {server, String.replace_prefix(rest, Normalize.mcp_name(server) <> "_", "")}

      # `a_b_c` is `c` of `a_b` and `b_c` of `a`.
      _several ->
        {@unsure, rest}
    end
  end

  @doc "Whether `server` stands for a call that names none, or one that two could be."
  @spec nameless?(String.t() | nil) :: boolean()
  def nameless?(server), do: server in [@unnamed, @unsure]

  # The servers of agy's own a session or its gate row knows.
  defp own(%{own: [_ | _] = own}), do: Enum.map(own, & &1.name)
  defp own(%{own_reads: %{} = reads}), do: Map.keys(reads)
  defp own(_state), do: []

  defp path(call, input) do
    from_locations =
      case call["locations"] do
        [%{"path" => "/" <> _ = path} | _] -> path
        _ -> nil
      end

    from_locations ||
      Enum.find_value(~w(Path AbsolutePath TargetFile path file_path), fn key ->
        case input[key] do
          "/" <> _ = path -> path
          _ -> nil
        end
      end)
  end

  defp text(value) when is_binary(value) and value != "", do: value
  defp text(_value), do: nil

  defp shell_quote(path), do: "'" <> String.replace(path, "'", "'\\''") <> "'"

  defp kind("execute"), do: :shell
  defp kind(read) when read in ["read", "search"], do: :read
  defp kind(edit) when edit in ["edit", "delete", "move"], do: :edit
  defp kind("fetch"), do: :web
  defp kind(_other), do: :tool

  @doc """
  A prompt error that names a quota or rate limit: `{:quota, reset_at,
  detail}`, the reset from the error's text or else `Ontic.Usage`.
  """
  @impl Ontic.Harness.ACP
  def failure(error, _state) do
    said = Enum.join([error["message"], data(error["data"])], " ")

    if Regex.match?(@quota, said) do
      {:quota, reset_at(said), "Antigravity's quota ran out: " <> String.trim(said)}
    end
  end

  @doc """
  The error `agy acp` wrote to its own log in the turn that just ended, when
  it answered `end_turn` with nothing said since its last call. Only the log of the process that took
  this prompt counts, and in it only the lines after the prompt. An error that
  names a usage limit or a quota is one, and any other is told as it is.
  """
  @impl Ontic.Harness.ACP
  def silence(%{acp_id: id, prompted_at: since}) when is_binary(id) and is_integer(since) do
    with {:ok, files} <- Disk.files(Path.join(home(), "antigravity-cli/log"), timeout: @log_wait),
         said when is_binary(said) <- Enum.find_value(logs(files, since), &turn_error(&1, id)) do
      if Regex.match?(@limit, said),
        do: {:quota, reset_at(said), "Antigravity's quota ran out: " <> said},
        else: {:error, said}
    else
      _not_known -> nil
    end
  end

  def silence(_state), do: nil

  # The logs of the servers that wrote since the prompt, the newest first.
  defp logs(files, since) do
    for({path, %{mtime: at}} <- files, at >= since, server_log?(path), do: {at, path})
    |> Enum.sort(:desc)
    |> Enum.take(20)
    |> Enum.map(&elem(&1, 1))
  end

  defp server_log?(path), do: String.starts_with?(Path.basename(path), "acp-server-")

  defp turn_error(path, id) do
    with {:ok, text} <- Disk.tail(path, @log_tail, timeout: @log_wait),
         [_before, _prompt | _] = parts <- String.split(text, @log_prompt),
         turn = List.last(parts),
         true <- String.contains?(turn, "Sending user message to conversation #{id} ") do
      turn
      |> String.split("\n")
      |> Enum.reverse()
      |> Enum.find_value(&error_words/1)
    else
      _another_turn -> nil
    end
  end

  # The program's words, without its own code names and details after them.
  # Its call for a title fails with the same words and is not the turn.
  defp error_words(line) do
    with [_, words] <- Regex.run(@log_error, line),
         words = words |> String.replace(~r/:\s*[A-Z_]+ \(code \d+\).*\z/, "") |> String.trim(),
         true <- String.valid?(words) and words != "" do
      String.slice(words, 0, 300)
    else
      _other_line -> nil
    end
  end

  defp data(nil), do: ""
  defp data(text) when is_binary(text), do: text
  defp data(data), do: Jason.encode!(data)

  defp reset_at(said) do
    with [stamp] <- Regex.run(@timestamp, said),
         {:ok, at, _offset} <- DateTime.from_iso8601(stamp) do
      at
    else
      _ ->
        case usage().reset_at(:antigravity, "", []) do
          {:ok, at} -> at
          {:error, _why} -> nil
        end
    end
  end

  ## The canary

  @doc """
  The model-free protocol canary on the installed agy: `initialize` only,
  compared with the recording (`Ontic.Harness.ACP.Canary`). Options as
  `Ontic.Harness.ACP.Canary.run/2` takes them; the executable defaults to
  the agy agent shim.
  """
  @spec canary(keyword()) :: Canary.result()
  def canary(opts \\ []) do
    executable =
      Keyword.get_lazy(opts, :executable, fn ->
        case Launch.executable(:antigravity) do
          {:ok, path} -> path
          {:error, _} -> nil
        end
      end)

    Canary.run(
      :antigravity,
      Keyword.merge(opts, executable: executable, argv: ["acp"], recording: @recorded)
    )
  end

  ## Config

  defp mcpd_url do
    Ontic.Env.get(Ontic.Mcpd, [])
    |> Keyword.get(:base_url, "http://127.0.0.1:7425")
    |> String.trim_trailing("/")
  end

  defp usage, do: Keyword.get(config(), :usage, Ontic.Usage)
  defp config, do: Ontic.Env.get(__MODULE__, [])
end
