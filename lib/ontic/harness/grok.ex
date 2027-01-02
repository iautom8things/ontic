defmodule Ontic.Harness.Grok do
  @moduledoc """
  Agents on Grok (ontic.harness.acp): `grok agent stdio` from the installed
  1.0.70, on the ACP core in `Ontic.Harness.ACP`, pinned to what spike S0a and
  a later probe recorded.

  The launch is the Grok binary by its absolute path (`Launch.executable(:grok)`)
  with `GROK_HOME` set to the profile's home from the Grok profile registry
  and every secret-env name unset, since Grok has no agent shim
  (`Ontic.Runtime.Launch`). `argv/1` never adds `--always-approve`, run free
  or ask: with it Grok approves every call for the life of the process, so
  the owner's live pick of Ask me could not reach the session
  (ontic.runtime.floor.live_permission).

  The floor (ontic.runtime.floor.unguarded_harness_asks). Every session
  registers an `x.ai/hooks` pre_tool_use hook on `session/new`, resume and
  load. Grok sends `_x.ai/hooks/run` before each tool call, and Ontic answers
  it at once from `Gate.answer/2` (`Gate.classify/2` on the session's row): an
  allow allows, a deny denies with the gate's reason (the outbox text for an
  mcpd write), and a hold opens one tool hold and denies with "Held for
  the owner as hold h-N. ...". Run free has no shell floor
  (ontic.runtime.floor.run_free_no_floor), so a run-free hook answer
  denies only an unmounted server's tool and a Slack, Jira or mcpd-questions
  write. Grok lets a call through when a hook times out
  or answers something it cannot read (S0a), so the hook registers a
  600-second timeout, and anything Ontic cannot read or check is denied:
  input that is not an object, a shell command or patch that is missing or
  that Grok cut short (it cuts toolInput strings past 128 KiB and sets
  toolInputTruncated), and an MCP name with no server or tool.
  Grok asks through `session/request_permission` after its hook (a probe
  recorded the order). A run-free or gate-answered session runs free behind
  the hook: the ACP core answers each request at once from the verdict the
  hook recorded, and no request waits for the owner. With permission ask, the
  ACP core turns each request into an ask hold. Grok waits
  on an unanswered request until Ontic answers or cancels it: a probe saw
  no rejection in an hour. A profile whose own config always approves
  never asks, and Grok re-applies it before every turn (S0a), so such a
  session says once that it does not ask.

  Same agent on any harness: `session/new` lists Ontic's `/mcp` and the
  definition's mcpd mounts as HTTP servers, shaped as the profile manager renders
  mcpd entries for Grok. The instructions go in `systemPrompt` when the initialize
  reply advertises it, which 1.0.70's does not, and otherwise at the top of
  the session's first prompt that does not start with a command, once per
  Grok session and never on a resume. Probe S3
  (test/fixtures/grok/probe_s3_slash_context.jsonl) shows Grok runs a
  leading `/context` itself, with no model call, so instructions above a
  command would turn it into plain text.
  Grok also loads the MCP servers its profile configures and reports them
  in `_x.ai/mcp/servers_updated` and `_x.ai/mcp/server_status`: each one the
  definition does not mount is foreign, the session runs on, the gate denies
  its tools and the thread names them in one line. Every status Grok sends
  (ready, unavailable with its detail, and any other) updates the
  session's `mcp_status` (probe_s3_commands_status.jsonl), and its
  `available_commands_update` gives the command catalog.

  Grok's tools reach the thread and the gate as the gate reads them:
  `run_terminal_command` as Bash, `monitor` as Monitor, and an MCP tool
  (`use_tool` with tool_name `<server>__<tool>`) as `mcp__<server>__<tool>`.
  A turn's tokens come from the prompt result's `_meta.usage` when no
  `usage_update` carried them. S0a saw no quota error from Grok, so a prompt
  error whose text names a quota or rate limit ends the turn as :quota, the
  reset from an RFC 3339 time in its text or else `Ontic.Usage` (agent-usage
  `--tool grok`).

  History comes from Grok's store under the pointer's profile home
  (`Ontic.Harness.Grok.Store`), never a second Grok. Grok's updates name
  their model stream and no message, so a message takes the name of the
  stream it opens in, live and in the store alike
  (`Ontic.Harness.Grok.Store.message_id/1`), and a page that reattaches
  mid-turn shows it once. The canary is
  `initialize` only, under a GROK_HOME of its own.

  Config, `config :ontic, Ontic.Harness.Grok`: `:gate`, `:usage`.
  """
  @behaviour Ontic.Harness
  @behaviour Ontic.Harness.ACP

  alias Ontic.Mcpd.Keys
  alias Ontic.Harness.ACP
  alias Ontic.Harness.ACP.Canary
  alias Ontic.Harness.Grok.Store
  alias Ontic.Runtime.Gate.{Normalize, Rows}
  alias Ontic.Runtime.{Launch, Profiles}

  @recording Path.expand("../../../test/fixtures/grok/initialize_reply.json", __DIR__)
  @external_resource @recording
  @recorded @recording |> File.read!() |> Jason.decode!() |> get_in(["msg", "result"])

  @hook "ontic-pre"
  @hook_timeout 600
  @hook_methods ["_x.ai/hooks/run", "x.ai/hooks/run"]
  @notices ["_x.ai/session_notification", "_x.ai/session/update"]
  @compactions ~w(auto_compact_started auto_compact_completed auto_compact_failed auto_compact_cancelled)
  # The tools whose text the gate reads: a shell command, a patch.
  @text_tools %{"Bash" => "command", "Monitor" => "command", "apply_patch" => "patch"}
  @named [:text_delta, :thinking_delta, :thinking, :message_done]

  @unreadable "Ontic could not read this tool call, so it did not run."
  @truncated "Grok cut this call's input short, so Ontic could not check it and it did not run. Split it into shorter calls."
  @unchecked "Ontic's gate could not check this call, so it did not run."
  @yolo "Grok's profile approves every tool on its own, so this session does not ask you. Ontic's floor still holds irreversible calls."
  @quota ~r/quota|rate.?limit|RESOURCE_EXHAUSTED|\b429\b|usage limit|limit (?:reached|exceeded)|out of credits|credits? (?:exhausted|exceeded)/i
  @timestamp ~r/\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:\d{2})/

  @doc "The initialize reply S0a recorded on grok 1.0.70."
  @spec recording() :: map()
  def recording, do: @recorded

  @doc "What an ask-first session says once when Grok's profile approves every tool itself."
  @spec yolo_notice() :: String.t()
  def yolo_notice, do: @yolo

  @doc "The `x.ai/hooks` registration every session sends: pre_tool_use on every tool."
  @spec hooks() :: map()
  def hooks,
    do: %{
      "pre_tool_use" => [
        %{"matcher" => ".*", "hookCallbackIds" => [@hook], "timeout" => @hook_timeout}
      ]
    }

  ## Launch

  @doc "The launch's argv, run free and ask alike: never `--always-approve`."
  @impl Ontic.Harness
  def argv(%Launch{argv: argv}), do: argv

  @impl Ontic.Harness
  def handshake(%Launch{} = launch) do
    ACP.start(__MODULE__, launch,
      harness: :grok,
      gate: Keyword.get(config(), :gate, Ontic.Runtime.Gate),
      home: launch.profile_home,
      extra: %{
        profile: launch.profile,
        mcpd: launch.mcpd,
        instructions?: false,
        system_prompt?: false,
        yolo?: false,
        message: nil
      }
    )
  end

  @impl Ontic.Harness
  def handle_line(line, state) do
    case Jason.decode(line) do
      {:ok, %{} = msg} -> msg |> route(line, state) |> named(params(msg)["_meta"])
      _other -> ACP.handle_line(line, state)
    end
  end

  defp route(%{"method" => method, "id" => id} = msg, _line, state)
       when method in @hook_methods,
       do: {[], [reply(id, pre_tool_use(params(msg), state))], state}

  defp route(
         %{"method" => "_x.ai/mcp/servers_updated", "params" => %{"mcpServers" => servers}},
         _line,
         state
       )
       when is_list(servers),
       do: reported(for(%{"name" => name} when is_binary(name) <- servers, do: name), state)

  defp route(
         %{
           "method" => "_x.ai/mcp/server_status",
           "params" => %{"name" => name, "status" => status} = params
         },
         _line,
         state
       )
       when is_binary(name) do
    {events, lines, state} =
      if status == "ready", do: reported([name], state), else: {[], [], state}

    server = %{
      name: name,
      status: server_status(status),
      error: if(status != "ready", do: params["detail"] || params["reason"]),
      tools: if(is_list(params["tools"]), do: length(params["tools"]))
    }

    {status_event, state} = ACP.server_status(state, [server])
    {events ++ [status_event], lines, state}
  end

  # Grok compacted the context, on its own or after /compact
  # (ontic.harness.acp.req.compaction). Its store numbers them, so the id is its place there.
  defp route(
         %{"method" => method, "params" => %{"update" => %{"sessionUpdate" => kind} = update}} =
           msg,
         _line,
         %{replay?: false} = state
       )
       when method in @notices and kind in @compactions,
       do: compacted(kind, update, params(msg)["_meta"], state)

  defp route(%{"method" => "_x.ai/sessions/changed", "params" => params}, _line, state),
    do: yolo(params, state)

  defp route(
         %{"method" => "session/update", "params" => %{"update" => %{} = update}},
         line,
         state
       ),
       do: line |> ACP.handle_line(state) |> summarize(update) |> images(update)

  defp route(%{"method" => _}, line, state), do: ACP.handle_line(line, state)

  defp route(%{"id" => id} = msg, line, state) when is_map_key(state.pending, id),
    do: response(elem(state.pending[id], 0), msg, line, state)

  defp route(_msg, line, state), do: ACP.handle_line(line, state)

  defp compacted("auto_compact_completed", update, meta, state) do
    at = told_at(meta)
    number = at && Store.compactions_before(store(state.acp_id, state), at)

    info =
      update
      |> Store.sizes(state.extra[:compacting])
      |> Map.merge(%{message_id: "#{state.acp_id}:#{number}", summary?: true})
      |> Map.put(:at, at && DateTime.to_iso8601(at))

    unknown = "#{state.acp_id}:c#{System.unique_integer([:positive])}"

    info =
      if number,
        do: info,
        else: Map.merge(info, %{message_id: unknown, made_up_id?: true, summary?: false})

    info = Map.reject(info, fn {_key, value} -> value == nil end)
    {[{:compacted, info}], [], extra(state, compacting: nil)}
  end

  defp compacted("auto_compact_started", update, _meta, state),
    do: {[], [], extra(state, compacting: update)}

  defp compacted(_ended, _update, _meta, state), do: {[], [], extra(state, compacting: nil)}

  defp told_at(%{"agentTimestampMs" => ms}) when is_integer(ms),
    do: DateTime.from_unix!(ms, :millisecond)

  defp told_at(_meta), do: nil

  defp params(%{"params" => %{} = params}), do: params
  defp params(_msg), do: %{}

  defp server_status("ready"), do: :connected
  defp server_status(failed) when failed in ["unavailable", "failed", "error"], do: :failed

  defp server_status(auth) when auth in ["needs_auth", "auth_required", "unauthorized"],
    do: :needs_auth

  defp server_status(_other), do: :pending

  # The core names each message by turn and count, which Grok's store
  # cannot know. A message takes instead the name of the model stream its
  # first chunk names, as the store names it, or none when that line names
  # no stream, and then a page that reattaches cuts storage by turn.
  defp named({events, lines, state}, meta) do
    {events, state} = Enum.map_reduce(events, state, &name(&1, &2, meta))
    {events, lines, state}
  end

  defp name({kind, %{message_id: core} = info}, state, meta)
       when kind in @named and is_binary(core) do
    id =
      case Map.get(state.extra, :message) do
        {^core, id} -> id
        _new -> Store.message_id(meta)
      end

    {{kind, %{info | message_id: id}}, extra(state, message: {core, id})}
  end

  defp name(event, state, _meta), do: {event, state}

  # A command goes out as typed; the instructions wait for the next prompt.
  @impl Ontic.Harness
  def command({:prompt, prompt}, %{extra: %{instructions?: true}, phase: phase} = state)
      when phase != :initializing do
    if Ontic.Commands.command?(prompt.text) do
      ACP.command({:prompt, prompt}, state)
    else
      case ACP.command({:prompt, instructed(prompt, state)}, state) do
        {:write, line, state} -> {:write, line, extra(state, instructions?: false)}
        error -> error
      end
    end
  end

  def command(command, state), do: ACP.command(command, state)

  @impl Ontic.Harness
  defdelegate classify_exit(status, stderr_tail, state), to: ACP

  @impl Ontic.Harness
  defdelegate handshake_wait_ms(), to: ACP

  @doc """
  Whether the next session can resume the one a pointer names: its store
  file is there, and Grok's last initialize reply (the recording before
  any) advertised resume or load.
  """
  @impl Ontic.Harness
  def resumable?(pointer) do
    match?({:ok, _path}, Store.locate(pointer)) and
      ACP.resumes?(ACP.last_capabilities(:grok, ACP.capabilities(@recorded)))
  end

  @impl Ontic.Harness
  def history(pointer), do: Store.read(pointer)

  @doc """
  Grok keeps a subagent's calls inside its parent's session, not a file of
  its own, so there is no transcript to read on its own.
  """
  @impl Ontic.Harness
  def subagent_history(_pointer, _work_id, _opts), do: {:error, :unsupported}

  ## Responses

  # The initialize reply settles where the instructions go: in systemPrompt
  # when Grok advertises it, else atop the first prompt of a session that
  # opens new. A prompt already waiting for the session takes them now.
  defp response("initialize", %{"result" => %{} = result}, line, state) do
    caps = ACP.capabilities(result)
    system? = system_prompt?(result)
    new? = state.resume_id == nil or not ACP.resumes?(caps)
    due? = new? and not system? and state.instructions != ""
    state = extra(state, system_prompt?: system?)

    state =
      case state.waiting do
        %{} = prompt when due? ->
          if Ontic.Commands.command?(prompt.text),
            do: extra(state, instructions?: true),
            else: %{state | waiting: instructed(prompt, state)}

        _ ->
          extra(state, instructions?: due?)
      end

    ACP.handle_line(line, state)
  end

  # Grok puts a turn's tokens and the models that answered in the result's
  # _meta.usage.
  defp response("session/prompt", %{"result" => %{} = result} = msg, line, state) do
    {events, lines, next} =
      case get_in(result, ["_meta", "usage"]) do
        %{} = usage when not is_map_key(result, "usage") ->
          msg
          |> put_in(["result", "usage"], usage(usage))
          |> Jason.encode!()
          |> ACP.handle_line(state)

        _ ->
          ACP.handle_line(line, state)
      end

    {fill(state) ++ events, lines, next}
  end

  defp response(_method, _msg, line, state), do: ACP.handle_line(line, state)

  # Grok says nowhere on the wire how full its context is, only in its store.
  defp fill(state) do
    case Store.signals(store(state.acp_id, state)) do
      %{"contextTokensUsed" => used, "contextWindowTokens" => window}
      when is_integer(used) and used > 0 and is_integer(window) and window > 0 ->
        [{:fill, %{used: used, window: window}}]

      _none ->
        []
    end
  end

  defp system_prompt?(result),
    do: get_in(result, ["agentCapabilities", "systemPrompt"]) not in [nil, false]

  defp usage(usage) do
    %{
      "inputTokens" => uncached(usage),
      "outputTokens" => usage["outputTokens"],
      "cachedReadTokens" => usage["cachedReadTokens"],
      "cachedWriteTokens" => usage["cacheCreationTokens"],
      "thoughtTokens" => usage["reasoningTokens"],
      "cost" => cost(usage["costUsdTicks"]),
      "modelUsage" => models(usage["modelUsage"])
    }
  end

  defp models(%{} = models), do: Map.new(models, fn {name, used} -> {name, usage(used)} end)
  defp models(_none), do: nil

  # xAI counts a dollar as 10,000,000,000 ticks (docs.x.ai/developers/cost-tracking, read on
  # January 1, 2027).
  defp cost(ticks) when is_integer(ticks),
    do: %{"amount" => ticks / 10_000_000_000, "currency" => "USD"}

  defp cost(_none), do: nil

  # Grok counts cached tokens inside inputTokens: its totalTokens is input plus
  # output alone. Ontic's input is the uncached part, as Claude and agy report it.
  # Reasoning sits inside outputTokens on both, so nothing adds it to the output.
  defp uncached(
         %{"inputTokens" => input, "outputTokens" => output, "totalTokens" => total} = usage
       )
       when is_integer(input) and is_integer(output) and total == input + output do
    max(input - (usage["cachedReadTokens"] || 0) - (usage["cacheCreationTokens"] || 0), 0)
  end

  defp uncached(usage), do: usage["inputTokens"]

  defp instructed(prompt, state) do
    context = Enum.reject([state.instructions, Map.get(prompt, :context)], &(&1 in [nil, ""]))
    Map.put(prompt, :context, Enum.join(context, "\n\n"))
  end

  defp extra(state, kv), do: %{state | extra: Enum.into(kv, state.extra)}

  ## The hook

  # Every _x.ai/hooks/run is read as pre_tool_use, the one event registered.
  defp pre_tool_use(params, state) do
    with name when is_binary(name) and name != "" <- params["toolName"],
         %{} = input <- params["toolInput"],
         %{gate: %{tool: tool, input: gate_input}} = read when tool != "" <-
           read(name, input, name, state),
         :ok <- checkable(read, params) do
      call = %{tool: tool, input: gate_input, tool_use_id: text(params["toolUseId"])}

      context = %{
        session_id: state.session,
        cwd: text(params["cwd"]) || state.cwd,
        mounts: state.mounts,
        foreign: state.foreign,
        mode: state.mode
      }

      Rows.put_cwd(state.session, call.tool_use_id, text(params["cwd"]))

      case answer(call, context, state) do
        :allow -> %{"decision" => "allow"}
        {:deny, reason} -> deny(reason)
      end
    else
      {:deny, reason} -> deny(reason)
      _unreadable -> deny(@unreadable)
    end
  end

  # The gate reads a shell command's or a patch's text, so it cannot check
  # one that is missing, or one Grok cut short: a cut string hides its end,
  # and Grok says the input is whole only with toolInputTruncated false.
  # Nor can it check an MCP call whose server or tool it cannot name.
  defp checkable(%{kind: :mcp, server: nil}, _params), do: :error

  defp checkable(%{gate: %{tool: tool, input: input}}, params)
       when is_map_key(@text_tools, tool) do
    text = input[@text_tools[tool]]

    cond do
      not is_binary(text) or text == "" -> :error
      params["toolInputTruncated"] == true -> {:deny, @truncated}
      params["toolInputTruncated"] == false -> :ok
      true -> :error
    end
  end

  defp checkable(_read, _params), do: :ok

  # A gate that cannot answer denies, since Grok would let the call through.
  defp answer(call, context, state) do
    state.gate.answer(call, context)
  rescue
    _error -> {:deny, @unchecked}
  catch
    :exit, _reason -> {:deny, @unchecked}
  end

  defp deny(reason), do: %{"decision" => "deny", "reason" => reason}

  defp reply(id, result),
    do: [Jason.encode!(%{"jsonrpc" => "2.0", "id" => id, "result" => result}), "\n"]

  ## What Grok reports

  defp reported(names, state) do
    case Enum.uniq(names) -- (state.mounts ++ state.foreign) do
      [] ->
        {[], [], state}

      new ->
        state = %{state | foreign: state.foreign ++ new}

        {[{:foreign_servers, %{servers: state.foreign}}, {:notice, %{text: foreign_text(new)}}],
         [], state}
    end
  end

  defp foreign_text([server]),
    do: "#{server} loaded though this agent does not mount it. Its tools are denied."

  defp foreign_text(servers) do
    {rest, [last]} = Enum.split(servers, -1)

    "#{Enum.join(rest, ", ")} and #{last} loaded though this agent does not mount them. Their tools are denied."
  end

  defp yolo(%{"upserted" => sessions}, %{mode: :ask, extra: %{yolo?: false}} = state)
       when is_list(sessions) do
    if Enum.any?(sessions, &(&1["yolo"] == true and state.acp_id in [nil, &1["sessionId"]])),
      do: {[{:notice, %{text: @yolo}}], [], extra(state, yolo?: true)},
      else: {[], [], state}
  end

  defp yolo(_params, state), do: {[], [], state}

  # Grok's finished shell and MCP calls carry their output in rawOutput,
  # not in content, so a summary the core left empty is read from there.
  defp summarize({events, lines, state}, %{"toolCallId" => id, "rawOutput" => %{} = raw}) do
    events =
      Enum.map(events, fn
        {:tool_updated, %{call_id: ^id, summary: ""} = info} ->
          {:tool_updated, %{info | summary: ACP.clip(Store.output(raw))}}

        event ->
          event
      end)

    {events, lines, state}
  end

  defp summarize(result, _update), do: result

  @image_tools ~w(image_gen image_edit GenerateImage)
  @image_path ~r{/[^\s"'\\<>|*?]+\.(?:png|jpe?g|webp|gif)}i

  @doc "Whether `name` is one of Grok's own image tools, whose saved picture shows inline."
  @spec image_tool?(term()) :: boolean()
  def image_tool?(name), do: name in @image_tools

  # Grok's image_gen and image_edit save the picture they make, so their
  # finished call shows it inline once, as Codex's image tool does.
  defp images({events, lines, state}, %{"toolCallId" => id} = update) do
    if image_tool?(Map.get(state.tools, id)) do
      sources = saved_images(update)

      events =
        Enum.map(events, fn
          {:tool_updated, %{call_id: ^id, status: :completed} = info} ->
            {:tool_updated, Ontic.Attachments.with_sources(info, sources)}

          event ->
            event
        end)

      {events, lines, state}
    else
      {events, lines, state}
    end
  end

  defp images(result, _update), do: result

  @doc """
  The images a finished `image_gen` or `image_edit` call saved: each
  absolute image path its rawOutput or text content names, else the
  base64 image blocks of its content.
  """
  @spec saved_images(map()) :: [{:path, Path.t()} | {:base64, String.t()}]
  def saved_images(update) do
    texts = strings(update["rawOutput"]) ++ strings(update["content"])

    paths =
      texts
      |> Enum.flat_map(&Regex.scan(@image_path, &1))
      |> List.flatten()
      |> Enum.uniq()

    case paths do
      [] ->
        for %{"content" => %{"type" => "image", "data" => data}} when is_binary(data) <-
              List.wrap(update["content"]),
            do: {:base64, data}

      paths ->
        Enum.map(paths, &{:path, &1})
    end
  end

  defp strings(text) when is_binary(text), do: [text]
  defp strings(%{"type" => "image"}), do: []
  defp strings(%{} = map), do: Enum.flat_map(map, fn {_key, value} -> strings(value) end)
  defp strings(list) when is_list(list), do: Enum.flat_map(list, &strings/1)
  defp strings(_other), do: []

  ## The ACP callbacks

  @impl Ontic.Harness.ACP
  def open_params(kind, state) do
    base = %{
      "cwd" => state.cwd,
      "mcpServers" => mcp_servers(state),
      "_meta" => %{"x.ai/hooks" => hooks()}
    }

    if kind == :new and state.extra.system_prompt? and state.instructions != "",
      do: Map.put(base, "systemPrompt", state.instructions),
      else: base
  end

  @doc """
  The MCP servers of a session: Ontic's `/mcp` with the session's bearer,
  then one entry per mcpd mount with mcpd's client headers for Grok and the
  profile (X-Mcpd-Client grok, X-Mcpd-Profile grok-<profile>). All HTTP.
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
      {"X-Mcpd-Client", "grok"},
      {"X-Mcpd-Profile", Keys.profile_header(:grok, state.extra[:profile])},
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
  The config to set once a session opens: the definition's model, split
  into Grok's model and reasoning effort when it names an effort Grok lists
  (grok-4.5-low).
  """
  @impl Ontic.Harness.ACP
  def configure(result, %{model: model}) when is_binary(model) and model != "" do
    options = result["configOptions"] || []
    models = values(options, "model")

    wanted =
      if model in models,
        do: [{"model", model}],
        else: split(model, models, values(options, "reasoning_effort")) || [{"model", model}]

    Enum.reject(wanted, fn {id, value} -> current(options, id) == value end)
  end

  def configure(_result, _state), do: []

  defp values(options, id) do
    for %{"id" => ^id, "options" => list} <- options, %{"value" => v} <- list, do: v
  end

  defp current(options, id), do: Enum.find_value(options, &(&1["id"] == id && &1["currentValue"]))

  defp split(model, models, efforts) do
    Enum.find_value(efforts, fn effort ->
      base = String.replace_suffix(model, "-" <> effort, "")
      if base != model and base in models, do: [{"model", base}, {"reasoning_effort", effort}]
    end)
  end

  @impl Ontic.Harness.ACP
  def store(id, %{home: "/" <> _ = home, cwd: cwd}) when is_binary(id) and is_binary(cwd),
    do: Store.path(home, cwd, id)

  def store(_id, _state), do: nil

  @doc """
  A Grok tool call as Ontic reads it, from a `tool_call` update or a permission
  request: Grok's own tool name from `_meta["x.ai/tool"]`, its rawInput, and
  the name the gate reads.
  """
  @impl Ontic.Harness.ACP
  def tool(call, state) do
    meta = get_in(call, ["_meta", "x.ai/tool"]) || %{}
    raw = if is_map(call["rawInput"]), do: Map.delete(call["rawInput"], "variant"), else: %{}
    input = if raw == %{} and is_map(meta["input"]), do: meta["input"], else: raw
    name = text(meta["name"]) || text(call["title"]) || ""

    name
    |> read(input, call["title"], state)
    |> Map.put(:call_id, call["toolCallId"] || "")
  end

  defp read(name, input, title, state) do
    cond do
      name in ["run_terminal_command", "monitor"] ->
        command = text(input["command"]) || ""
        tool = if name == "monitor", do: "Monitor", else: "Bash"
        # Its guide says background, its own store is_background.
        background? = true in [input["background"], input["is_background"]]
        input = %{"command" => command}

        %{
          name: if(name == "monitor", do: name, else: tool),
          kind: :shell,
          summary: ACP.clip(command),
          server: nil,
          gate: %{
            tool: tool,
            input: if(background?, do: Map.put(input, "is_background", true), else: input)
          }
        }

      name == "use_tool" ->
        mcp(input["tool_name"], args(input), state)

      String.contains?(name, "__") ->
        mcp(name, args(input), state)

      true ->
        path =
          Enum.find_value(~w(target_file file_path target_directory path), &absolute(input[&1]))

        base = %{
          name: name,
          kind: kind(name),
          summary: ACP.clip(path || text(title) || name),
          server: nil,
          gate: %{tool: name, input: input}
        }

        if path, do: Map.put(base, :path, path), else: base
    end
  end

  defp args(%{"tool_input" => %{} = args}), do: args
  defp args(input), do: Map.drop(input, ["tool_name", "tool_input", "file", "tool_input_file"])

  # <server>__<tool>, the server matched against the session's known servers
  # first, so a server name holding "__" still reads whole.
  defp mcp(tool_name, args, state) when is_binary(tool_name) do
    known = Enum.sort_by(state.mounts ++ state.foreign, &(-String.length(&1)))

    {server, tool} =
      case Enum.find(known, &String.starts_with?(tool_name, &1 <> "__")) do
        nil ->
          case String.split(tool_name, "__", parts: 2) do
            [server, tool] when server != "" and tool != "" -> {server, tool}
            _ -> {nil, tool_name}
          end

        server ->
          case String.replace_prefix(tool_name, server <> "__", "") do
            "" -> {nil, tool_name}
            tool -> {server, tool}
          end
      end

    gate = if server, do: "mcp__" <> Normalize.mcp_name(server) <> "__" <> tool, else: tool_name

    %{
      name: gate,
      kind: :mcp,
      summary: ACP.clip(tool_name),
      server: server,
      gate: %{tool: gate, input: args}
    }
  end

  defp mcp(_tool_name, args, _state),
    do: %{
      name: "use_tool",
      kind: :mcp,
      summary: "use_tool",
      server: nil,
      gate: %{tool: "use_tool", input: args}
    }

  defp kind(read) when read in ~w(read_file list_dir grep search_tool), do: :read
  defp kind(edit) when edit in ~w(write search_replace), do: :edit
  defp kind("web_fetch"), do: :web
  defp kind(_other), do: :tool

  defp absolute("/" <> _ = path), do: path
  defp absolute(_value), do: nil

  defp text(value) when is_binary(value) and value != "", do: value
  defp text(_value), do: nil

  @doc """
  A prompt error that names a quota or rate limit: `{:quota, reset_at, detail}`,
  the reset from the error's text or else `Ontic.Usage` for the profile.
  """
  @impl Ontic.Harness.ACP
  def failure(error, state) do
    said = Enum.join([error["message"], data(error["data"])], " ")

    if Regex.match?(@quota, said) do
      {:quota, reset_at(said, state), "Grok's quota ran out: " <> String.trim(said)}
    end
  end

  defp data(nil), do: ""
  defp data(text) when is_binary(text), do: text
  defp data(data), do: Jason.encode!(data)

  defp reset_at(said, state) do
    with [stamp] <- Regex.run(@timestamp, said),
         {:ok, at, _offset} <- DateTime.from_iso8601(stamp) do
      at
    else
      _ ->
        case usage().reset_at(:grok, state.extra.profile || "", []) do
          {:ok, at} -> at
          {:error, _why} -> nil
        end
    end
  end

  ## The canary

  @doc """
  The model-free protocol canary on the installed Grok: `initialize` only,
  compared with the recording (`Ontic.Harness.ACP.Canary`). It runs under a
  GROK_HOME of its own that holds no login, `canary/grok-home` in Ontic's
  state directory, with every secret-env name unset. Options as
  `Ontic.Harness.ACP.Canary.run/2` takes them, plus `:home`; the executable
  defaults to the configured Grok binary.
  """
  @spec canary(keyword()) :: Canary.result()
  def canary(opts \\ []) do
    executable =
      Keyword.get_lazy(opts, :executable, fn ->
        case Launch.executable(:grok) do
          {:ok, path} -> path
          {:error, _} -> nil
        end
      end)

    home =
      Keyword.get_lazy(opts, :home, fn ->
        Path.join(Ontic.Paths.state_dir(), "canary/grok-home")
      end)

    _ = File.mkdir_p(home)
    unset = for name <- Profiles.secret_env_names(), do: {name, false}
    env = [{"GROK_HOME", home} | unset] ++ Keyword.get(opts, :env, [])

    Canary.run(
      :grok,
      Keyword.merge(opts,
        executable: executable,
        argv: ["agent", "--no-leader", "stdio"],
        env: env,
        recording: @recorded
      )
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
