defmodule Ontic.Harness.Claude do
  @moduledoc """
  Agents on Claude Code over stream-json (ontic.harness.claude), pinned to
  Claude Code 2.1.337. Claude has no ACP mode and its control messages have
  no published contract, so this module follows recordings, spike S0b's and
  C2's own, under test/fixtures/claude: turn_text_tool, turn_ontic_tool,
  turn_write_denied, drop_to_ask, interrupt_running_bash, session_history,
  canary_reply, login_not_logged_in and the synthetic quota_result. A Claude
  update that changes the protocol shows up first in `Ontic.Canary`.

  The launch (`argv/1`) is `claude -p` through the agent shim with
  stream-json both ways, partial messages, replayed user messages,
  `--strict-mcp-config` and the session's 0600 MCP config file, which names
  exactly `ontic` and the definition's mcpd mounts (`mcp_servers/3`). A new
  session passes `--session-id` with Ontic's session id; a resume passes
  `--resume`. Ask mode runs `--permission-mode default` with prompts sent to
  the host over stdio, and so does gate-answered, where Ontic answers the
  prompts from the gate; a session the floor narrowed relaunches in its
  narrowed mode. Run free runs `bypassPermissions` and keeps the stdio
  prompt tool, so `{:permission_mode, mode}` can drop the session to
  ask-first or gate-answered mid-session with a `set_permission_mode` request.
  Without `--permission-prompt-tool stdio` every prompt is denied on the
  spot (S0b; C2's drop_to_ask recording shows the drop).

  The handshake (ontic.harness.claude.req.handshake_reports) writes
  `initialize`, which also registers the gate's PreToolUse callback. Its
  reply lists Claude's commands and skills, which go out
  as one `commands` event, and Ontic then asks `mcp_status` at once:
  probe S3 (test/fixtures/claude/probe_s3_two_block_turn1.jsonl) shows
  Claude answers it before any prompt, with each server's status, tools
  and error. The reply gives `mcp_status`, and the session holds its
  first prompt for it up to `mcp_wait_ms/0` (3,000). When the reply says
  `ontic` failed, the session ends with a notice naming it before any
  prompt. Each `system/init` reconciles the statuses it lists and marks
  the handshake's moment past, so a late report never ends the session.
  `command(:mcp_status, state)` asks again for Session Info's refresh once
  `initialize` answered, under its own purpose: its reply replaces the
  server list and never ends the session.

  A prompt's text goes out as one string, so a leading `/name` dispatches.
  Probe S3 shows Claude reads a command only there: a first text block
  `/bruh` followed by an `<ontic-context>` block reached the model as
  plain text (probe_s3_two_block_turn1.jsonl), while the same command
  alone dispatched (probe_s3_slash_turn1.jsonl). So the session sends a
  command with no context block and keeps the block for the next prompt.

  `handle_line/2` turns Claude's lines into `Ontic.Harness.Event`s:

    * the first `system/init` gives `session_started` with Claude's session
      id, model, version, the JSONL store under the profile home and the MCP
      servers. A later `system/init` with no prompt of Ontic's waiting for
      it is a turn Claude started on its own, the wake after a background
      subagent stops or finishes (probe CL2), and gives `turn_started` by
      the agent. Any server that is neither Ontic's nor a mount of the
      definition, a claude.ai connector included, keeps the session running:
      it is recorded as foreign, its tools get the gate's deny, and the thread
      gets one notice per server. A foreign server that first shows in a later
      turn's `system/init` is recorded too (`foreign_servers`);
    * partial text gives `text_delta`, each finished assistant message
      `message_done`, a tool use `tool_started` and its result
      `tool_updated`, the message events with the message id Claude gave.
      In Code Mode Claude never writes the script's REPL call; each call the
      script makes comes as a synthetic message with its own tool use, so
      it reads as a direct call (probe_cm_floor.jsonl);
    * `hook_callback` for the gate's PreToolUse callback, which Claude sends
      before each Bash, Monitor, PowerShell, scheduler and MCP call but Ontic's own, a
      subagent's and a Code Mode script's included, whatever the permission mode
      (probe_hook_callback.jsonl, probe_hook_callback_cm.jsonl). It is
      answered at once from the gate's `answer/2`: `{}` when the call may
      go on to Claude's own permission flow, or a deny with the gate's
      reason. A gate that fails answers `{}` in Run free and denies in ask
      mode, so no call waits on it. With the program's own MCP servers on
      (`Ontic.OwnServers`), the callback comes for every MCP call and a failed
      gate denies one in Run free too;
    * `can_use_tool` for one of Ontic's own tools (`mcp__ontic__*`) is
      allowed at once. For the tool of any server outside the mounts, in
      gate-answered mode and in run free, it is answered at once from the
      gate, or from the verdict the PreToolUse callback already recorded
      for the same tool-use id, so an approved allowance is spent once and
      a held call opens no second hold. In ask
      mode the gate's `ask/2` answers a call a session allowance
      covers at once, and otherwise opens the ask hold, and the request
      becomes one `approval_requested`, which `command/2` answers with
      exactly one `control_response` and never a permission update;
    * `can_use_tool` for AskUserQuestion comes first, in every mode: the
      gate's `question/2` opens a question hold and the request becomes an
      `approval_requested` with `kind: :question` and the questions. Its
      answer (`{:answers, map}`) allows the call with `updatedInput.answers`
      keyed by each question's words; anything else denies it with "the owner
      dismissed the question.". Two questions with the same words are
      denied at once. No hook Ontic installs decides on AskUserQuestion;
    * `task_started` for a subagent or a workflow gives `work_started`
      with its task id, description, subagent type, the tool use that
      spawned it and whether it runs in the background; `task_progress`
      gives `work_updated` with its tokens, tool uses and last tool, and
      `task_notification` gives `work_done`. A subagent's own lines stay
      out of the thread. Its `can_use_tool` carries `agent_id` (probe CL5)
      and goes through the gate like any other; when it asks the owner, the
      `approval_requested` carries that id as `work_id` and stays
      answerable after the parent's `result`;
    * other background tasks give `job_started` and end with `job_done`
      on a notification or when they drop out of a background task snapshot;
    * the `result` line gives `usage` (this turn's tokens and cost), then
      `turn_done`, or `turn_failed` with `:quota` (the reset time from
      `Ontic.Usage`) or `:login_expired`. After an interrupt it ends the turn
      as cancelled. A `result` ends the turn, not the work: subagents and
      their requests go on after it;
    * any other line yields nothing.

  The gate is `Ontic.Runtime.Gate` (`answer/2`, and `ask/2` in ask mode),
  or `config :ontic, Ontic.Harness.Claude, gate: module`. A gate module with
  no `ask/2` leaves every ask to the owner. `answer/2` here is the floor this
  module knows on its own: a foreign server's tool is denied with "<server>
  is not mounted for this agent." and anything else is allowed.

  The callback lives in this protocol alone: no hook file, binary or HTTP
  call, and nothing in the profile's settings. Run free has no shell floor
  (ontic.runtime.floor.run_free_no_floor), so the gate allows every call
  but an unmounted server's tool and a Slack, Jira or mcpd-questions write.

  Config, `config :ontic, Ontic.Harness.Claude`: `:gate` and `:usage` (the
  `Ontic.Usage` implementation).
  """
  @behaviour Ontic.Harness

  require Logger

  alias Ontic.Mcpd.Keys
  alias Ontic.Harness.{Command, Event}
  alias Ontic.Harness.History.Claude, as: History
  alias Ontic.Harness.Workflow
  alias Ontic.Runtime.Gate.Rows
  alias Ontic.Runtime.Launch
  alias Ontic.Usage.Prices

  @pinned "2.1.337"
  @stream [
    "-p",
    "--input-format",
    "stream-json",
    "--output-format",
    "stream-json",
    "--verbose",
    "--include-partial-messages",
    "--replay-user-messages"
  ]
  @ask ["--permission-mode", "default", "--permission-prompts", "host"]
  @run_free ["--allow-dangerously-skip-permissions", "--permission-mode", "bypassPermissions"]
  @prompt_tool ["--permission-prompt-tool", "stdio"]
  @c3_gate Ontic.Runtime.Gate
  @gate_checks :ontic_gate
  @gate_hook "ontic_gate"
  @hooks %{
    "PreToolUse" => [
      %{
        "matcher" => "Bash|Monitor|PowerShell|CronCreate|ScheduleWakeup|mcp__(?!ontic__).*",
        "hookCallbackIds" => [@gate_hook]
      }
    ]
  }
  # With the program's own servers on, every MCP call meets the gate, Ontic's too:
  # a server the owner calls "ontic__x" shares the prefix of Ontic's tools.
  @own_hooks %{
    "PreToolUse" => [
      %{
        "matcher" =>
          "Bash|Monitor|PowerShell|CronCreate|ScheduleWakeup|ReadMcpResourceTool|mcp__.*",
        "hookCallbackIds" => [@gate_hook]
      }
    ]
  }
  @login ~r/Please run \/login|Login expired|Not logged in|authentication_failed/i
  @quota ~r/hit your (?:session |weekly |usage )?limit|rate[ _-]?limit|usage limit|quota exceeded|too many requests|(?:HTTP|status)[: ]+429/i
  @context_exhausted ~r/context[_ ]?(?:length|window|limit)s?[_ ]?(?:exceeded|reached|full|exhausted)|exceeds? (?:the )?(?:maximum )?context|maximum context length|prompt is too long|input is too long|too many tokens|contextWindowExceeded/i
  @summary_max 200
  @output_cap 64 * 1024
  @mcp_wait 10_000
  # Code Mode internal tool-discovery calls (Claude 2.1.x emits synthetic
  # assistant tool_use frames for these without matching stream-json results).
  @internal_tools ~w(searchTools describeTool)
  @tool_result_types ~w(tool_result tool_search_tool_result mcp_tool_result)

  @doc "How long a session holds its first prompt for the handshake's `mcp_status` reply."
  @impl Ontic.Harness
  @spec mcp_wait_ms() :: pos_integer()
  def mcp_wait_ms, do: @mcp_wait

  @doc "The Claude Code version the fixtures and this module are pinned to."
  @spec pinned_version() :: String.t()
  def pinned_version, do: @pinned

  ## Launch

  @impl Ontic.Harness
  def argv(%Launch{} = launch) do
    @stream ++
      launch.argv ++
      instructions(launch.instructions) ++ session(launch) ++ permission(launch.permission)
  end

  defp instructions(text) when is_binary(text) and text != "",
    do: ["--append-system-prompt", text]

  defp instructions(_text), do: []

  defp session(%Launch{resume_id: id}) when is_binary(id), do: ["--resume", id]
  defp session(%Launch{session_id: id}), do: ["--session-id", id]

  defp permission(:run_free), do: @run_free ++ @prompt_tool
  defp permission(_ask), do: @ask ++ @prompt_tool

  @doc """
  The MCP servers of a Claude session's config file: `ontic` on the agent
  endpoint's /mcp with `bearer` (the `${ONTIC_MCP_TOKEN}` reference, or the
  token itself when env expansion is off) and `alwaysLoad`, so Ontic's tools
  sit in the prompt from the first turn and never wait behind ToolSearch
  (probe test/fixtures/claude/probe_ow_hide.jsonl), and one entry per mcpd mount,
  shaped as the profile manager renders mcpd entries for a Claude profile.

  `mcpd` holds `:token` and `:session_token` as env references or,
  when env expansion is off, literal values. It reads no file.
  """
  @spec mcp_servers(String.t(), [String.t()], String.t() | nil, map()) :: map()
  def mcp_servers(bearer, mounts, profile, mcpd \\ %{}) do
    ontic = %{
      "type" => "http",
      "url" => Launch.agent_url() <> "/mcp",
      "headers" => %{"Authorization" => "Bearer " <> bearer},
      "alwaysLoad" => true
    }

    mounts
    |> Enum.uniq()
    |> Enum.reject(&(&1 == "ontic"))
    |> Map.new(&{&1, mount(&1, profile, mcpd)})
    |> Map.put("ontic", ontic)
  end

  defp mount(name, profile, mcpd) do
    headers =
      %{"X-Mcpd-Client" => "claude", "X-Mcpd-Profile" => Keys.profile_header(:claude, profile)}
      |> put_header("X-Mcpd-Token", mcpd[:token])
      |> put_header("X-Mcpd-Ontic-Session", mcpd[:session_token])

    %{"type" => "http", "url" => mcpd_url() <> "/mcp/" <> name, "headers" => headers}
  end

  defp put_header(headers, _name, nil), do: headers
  defp put_header(headers, name, value), do: Map.put(headers, name, value)

  defp mcpd_url do
    Ontic.Env.get(Ontic.Mcpd, [])
    |> Keyword.get(:base_url, "http://127.0.0.1:7425")
    |> String.trim_trailing("/")
  end

  @impl Ontic.Harness
  def handshake(%Launch{} = launch) do
    state = %{
      session: launch.session_id,
      profile: launch.profile,
      home: launch.profile_home,
      cwd: launch.cwd,
      mode: mode(launch.permission),
      mounts: Enum.uniq(["ontic" | launch.mcpd_mounts || []]),
      foreign: [],
      own?: match?(%{on?: true}, launch.own_servers),
      plan_tool?: launch.plan_tool?,
      notes: for("" <> note <- [launch.own_servers[:note], launch.notice], do: note),
      gate: gate(),
      claude_id: nil,
      pending: %{},
      cancelling: false,
      prompted: 0,
      steers: %{},
      in_turn?: false,
      replayed?: false,
      wake_pending?: false,
      work: MapSet.new(),
      subagents: %{},
      jobs: MapSet.new(),
      workflows: %{},
      starts: %{},
      quiet_jobs: %{},
      streamed: MapSet.new(),
      open: [],
      done: MapSet.new(),
      thinking: %{},
      tools: MapSet.new(),
      hidden_tools: MapSet.new(),
      error: nil,
      cost: 0.0,
      model: nil,
      # The model and the input tokens of the main conversation's request under way.
      asked: nil,
      window: nil,
      version: nil,
      next: 1,
      asks: %{},
      servers: %{},
      initialized?: false,
      checked?: false
    }

    {line, state} =
      request(
        %{"subtype" => "initialize", "hooks" => if(state.own?, do: @own_hooks, else: @hooks)},
        :initialize,
        state
      )

    {[line], state}
  end

  defp mode(:run_free), do: :run_free
  defp mode(:gate_answered), do: :gate_answered
  defp mode(_ask), do: :ask

  defp gate do
    case Keyword.get(config(), :gate) do
      nil ->
        if Code.ensure_loaded?(@c3_gate) and function_exported?(@c3_gate, :answer, 2),
          do: @c3_gate,
          else: __MODULE__

      module ->
        module
    end
  end

  ## Lines

  @impl Ontic.Harness
  def handle_line(line, state) do
    case Jason.decode(line) do
      {:ok, %{"type" => type} = msg} -> handle(type, msg, state)
      _ -> {[], [], state}
    end
  end

  defp handle("system", %{"subtype" => "init"} = msg, state), do: init(msg, state)

  defp handle("system", %{"subtype" => "task_" <> _} = msg, state), do: task(msg, state)

  # Claude compacted the context, on its own or after /compact
  # (ontic.harness.claude.req.compaction). The stream names the tokens
  # before it; the reload adds the tokens after it and its summary.
  defp handle("system", %{"subtype" => "compact_boundary"} = msg, state) do
    meta = msg["compact_metadata"] || msg["compactMetadata"] || %{}

    info =
      present(%{
        message_id: msg["uuid"] || "compact-#{state.next}-#{System.unique_integer([:positive])}",
        made_up_id?: if(msg["uuid"] == nil, do: true),
        trigger: compact_trigger(meta["trigger"]),
        pre_tokens: count(meta["pre_tokens"] || meta["preTokens"]),
        post_tokens: count(meta["post_tokens"] || meta["postTokens"])
      })

    {[{:compacted, info}], [], state}
  end

  defp handle("system", %{"subtype" => "background_tasks_changed", "tasks" => tasks}, state)
       when is_list(tasks) do
    listed = for %{"task_id" => id} <- tasks, into: MapSet.new(), do: id
    jobs = MapSet.intersection(state.jobs, listed)

    done =
      for id <- MapSet.difference(state.jobs, jobs),
          do: {:job_done, %{job_id: id, status: :stopped}}

    {done, [], %{state | jobs: jobs}}
  end

  # A subagent's first reply names the model it runs on
  # (ontic.harness.claude.req.subagent_model); its messages stay inside its
  # Task tool call.
  defp handle("assistant", %{"parent_tool_use_id" => parent, "message" => message}, state)
       when is_binary(parent) do
    case message["model"] do
      "<" <> _synthetic -> {[], [], state}
      model when is_binary(model) -> subagent_model(state, parent, model, true)
      _none -> {[], [], state}
    end
  end

  defp handle(type, %{"parent_tool_use_id" => parent}, state)
       when parent != nil and type in ~w(stream_event assistant user),
       do: {[], [], state}

  defp handle("stream_event", %{"event" => event} = msg, state),
    do: stream_event(event, msg["api_message_id"], state)

  defp handle("assistant", %{"message" => message} = msg, state),
    do: assistant(message, msg, state)

  # Claude echoes a message it was handed mid-turn once it reads it.
  defp handle("user", %{"isReplay" => true, "uuid" => uuid}, %{steers: steers} = state)
       when is_map_key(steers, uuid) do
    {mid, steers} = Map.pop!(steers, uuid)
    {[{:steer_result, %{message_id: mid, accepted: true}}], [], %{state | steers: steers}}
  end

  defp handle("user", %{"isReplay" => true}, state),
    do: {[], [], %{state | replayed?: true, wake_pending?: false}}

  defp handle("user", %{"message" => %{"content" => content}} = msg, state)
       when is_list(content) do
    {scheduled, state} =
      Enum.flat_map_reduce(content, state, &schedule(&1, msg["tool_use_result"], &2))

    {Enum.flat_map(content, &tool_result(&1, state)) ++ scheduled, [], state}
  end

  defp handle("control_request", %{"request_id" => id, "request" => request}, state),
    do: control_request(request["subtype"], id, request, state)

  defp handle("control_response", %{"response" => %{"request_id" => id} = response}, state) do
    case Map.pop(state.asks, id) do
      {nil, _asks} -> {[], [], state}
      {purpose, asks} -> control_response(purpose, response, %{state | asks: asks})
    end
  end

  defp handle("control_cancel_request", %{"request_id" => id}, state) do
    case Map.pop(state.pending, id) do
      {nil, _pending} ->
        {[], [], state}

      {_call, pending} ->
        event = {:approval_resolved, %{request_id: id, decision: :deny, by: :harness}}
        {[event], [], %{state | pending: pending}}
    end
  end

  # A message the turn ended without reading comes back to Ontic's queue. One
  # Claude already took starts a turn of its own, and its echo says so.
  defp handle("result", msg, state) do
    {events, replies, state} = result(msg, state)
    {back, state} = unsteer_all(state)
    {events, replies ++ back, state}
  end

  defp handle(_type, _msg, state), do: {[], [], state}

  defp compact_trigger("manual"), do: :manual
  defp compact_trigger("auto"), do: :auto
  defp compact_trigger(_other), do: nil

  defp count(n) when is_integer(n) and n >= 0, do: n
  defp count(_n), do: nil

  ## system/init

  # Whether the plan tool that the launch asked for is there
  # (ontic.runtime.session.req.plan_nudge), nil when it asked for none.
  defp plan_tool(%{"tools" => [_ | _] = tools} = msg, %{plan_tool?: true}) do
    there? = "TodoWrite" in tools

    if not there?,
      do:
        Logger.warning(
          "Claude Code #{msg["claude_code_version"]} has no TodoWrite on #{msg["model"]}, so its plans do not show"
        )

    there?
  end

  defp plan_tool(_msg, _state), do: nil

  defp init(msg, state) do
    id = msg["session_id"]

    listed =
      for %{"name" => name} = server <- msg["mcp_servers"] || [], is_binary(name), do: server

    servers = Enum.map(listed, & &1["name"])

    # A server the program has set up itself is no stranger with the switch on.
    new_foreign =
      if state.own?,
        do: [],
        else: Enum.reject(servers, &(&1 in state.mounts or &1 in state.foreign))

    {status, state} = reconcile(listed, state)
    {ask, state} = ask_own_tools(state)

    notices =
      for server <- new_foreign do
        {:notice,
         %{text: "#{server} loaded though this agent does not mount it. Its tools are denied."}}
      end

    # A turn under way means the handshake's moment has passed, so a late
    # report never ends the session.
    state = %{
      state
      | foreign: state.foreign ++ new_foreign,
        checked?: true,
        in_turn?: true,
        replayed?: false,
        model: msg["model"],
        version: msg["claude_code_version"]
    }

    # Claude sends system/init at the start of every turn; the session
    # starts once per Claude session id. A server new in a later turn is
    # recorded as foreign then. A later turn no prompt of Ontic's asked for
    # is Claude's own. Do not consume `prompted` here: an autonomous wake
    # turn can race a newly written prompt, so `prompted` is only retired
    # when a prompted turn completes.
    if id == state.claude_id do
      wake = if state.prompted > 0, do: [], else: [{:turn_started, %{by: :agent}}]
      later = if new_foreign == [], do: [], else: [{:foreign_servers, %{servers: state.foreign}}]
      {wake ++ later ++ notices ++ status, ask, state}
    else
      started =
        {:session_started,
         %{
           harness_session_id: id,
           model: msg["model"],
           version: msg["claude_code_version"],
           store: store(state.home, msg["cwd"], id),
           plan_tool: plan_tool(msg, state),
           mcp: %{servers: servers, foreign: state.foreign}
         }}

      notes = for text <- state.notes, do: {:notice, %{text: text, severity: :info}}
      {[started | notes ++ notices] ++ status, ask, %{state | claude_id: id, notes: []}}
    end
  end

  # Only mcp_status says which tools read, and a server can change them while it
  # runs. So every turn asks again. Until a server reported, each of its calls asks.
  defp ask_own_tools(%{own?: true, initialized?: true} = state) do
    {line, state} = request(%{"subtype" => "mcp_status"}, :mcp_refresh, state)
    {[line], state}
  end

  defp ask_own_tools(state), do: {[], state}

  @doc """
  The catalog entries of the models an `initialize` reply lists
  (ontic.harness.claude.req.models_catalog): the `default` alias dropped,
  each model's `value` as its id, `displayName` as its label, its
  `supportedEffortLevels` (none when it takes no effort), `supportsFastMode`
  as `fast?` and as the one tier "Fast", and `overflow` as an older version.
  `Ontic.Runtime.Launch` turns the tier into the `fastMode` settings key
  Claude's fast mode needs (test/fixtures/claude/probe_fast_optin.jsonl).
  """
  @spec model_entries(list() | nil) :: [Ontic.Harness.Models.entry()]
  def model_entries(models) when is_list(models) do
    for %{"value" => id} = model <- models,
        is_binary(id) and id != "default" do
      fast? = model["supportsFastMode"] == true

      Ontic.Harness.Models.Catalog.entry(%{
        id: id,
        label: model["displayName"],
        efforts: List.wrap(model["supportedEffortLevels"]),
        fast?: fast?,
        tiers: if(fast?, do: [%{id: "fast", name: "Fast"}], else: []),
        older?: model["overflow"] == true
      })
    end
  end

  def model_entries(_models), do: []

  @doc """
  The effort level Claude runs at on `profile` when a session names none:
  the `effortLevel` its home's settings.json sets, or nil when the file,
  the key or the profile is missing (ontic.helpers.models_catalog).
  `initialize` reports no default, so the catalog fills it from here.
  """
  @spec profile_effort(String.t() | nil) :: String.t() | nil
  def profile_effort(profile) when is_binary(profile) do
    case Ontic.Runtime.Profiles.fetch(:claude, profile) do
      {:ok, %{home: home}} when is_binary(home) -> settings_effort(home)
      _none -> nil
    end
  end

  def profile_effort(_profile), do: nil

  @doc "The `effortLevel` in `home`'s settings.json, when it names a level Ontic knows."
  @spec settings_effort(Path.t()) :: String.t() | nil
  def settings_effort(home) do
    with {:ok, body} <- File.read(Path.join(home, "settings.json")),
         {:ok, %{"effortLevel" => level}} when is_binary(level) <- Jason.decode(body),
         true <- level in Ontic.Harness.Models.levels() do
      level
    else
      _none -> nil
    end
  end

  ## Replies to Ontic's requests

  defp control_response(:initialize, response, state) do
    commands =
      case response do
        %{"response" => %{"commands" => [_ | _] = commands}} ->
          [{:commands, %{entries: commands}}]

        _ ->
          []
      end

    models =
      case response do
        %{"response" => %{"models" => [_ | _] = models}} ->
          [{:models, %{entries: model_entries(models)}}]

        _ ->
          []
      end

    {line, state} = request(%{"subtype" => "mcp_status"}, :mcp_status, state)

    {context, state} = ask_context(state)
    {commands ++ models, [line, context], %{state | initialized?: true}}
  end

  # When Claude compacts on its own. Nothing else of the reply is read: it estimates what is
  # used, and its window is the one that the owner's settings allow.
  defp control_response(
         :context_usage,
         %{"response" => %{"autoCompactThreshold" => at} = said},
         state
       )
       when is_integer(at) and at > 0 do
    at = if said["isAutoCompactEnabled"] != false, do: at
    {[{:fill, %{auto_compact_at: at}}], [], state}
  end

  # An older Claude does not know the question.
  defp control_response(:context_usage, _response, state), do: {[], [], state}

  # A full report replaces what Ontic knew: a server it no longer lists is
  # gone. Only the handshake's report can end the session; a refresh's
  # reply (:mcp_refresh) just reports.
  defp control_response(
         purpose,
         %{"subtype" => "success", "response" => %{"mcpServers" => servers}},
         state
       )
       when purpose in [:mcp_status, :mcp_refresh] and is_list(servers) do
    known =
      for %{"name" => name} = server <- servers,
          is_binary(name),
          into: %{},
          do: {name, server(server, state)}

    state = %{state | servers: known}
    status = {:mcp_status, %{servers: servers(state)}}

    if purpose == :mcp_status,
      do: handshake_status(status, known["ontic"], state),
      else: {[status], [], state}
  end

  defp control_response(purpose, response, state) when purpose in [:mcp_status, :mcp_refresh] do
    error = response["error"] || "Claude did not report its MCP servers."
    state = if purpose == :mcp_status, do: %{state | checked?: true}, else: state
    {[{:mcp_status, %{servers: servers(state), error: error}}], [], state}
  end

  defp control_response({:unsteer, uuid}, %{"response" => %{"cancelled" => true}}, state) do
    case Map.pop(state.steers, uuid) do
      {nil, _steers} ->
        {[], [], state}

      {mid, steers} ->
        {[{:steer_result, %{message_id: mid, accepted: false}}], [], %{state | steers: steers}}
    end
  end

  defp control_response(_purpose, _response, state), do: {[], [], state}

  defp handshake_status(status, ontic, state) do
    case {state.checked?, ontic} do
      {false, %{status: :failed}} ->
        text =
          "Claude could not connect to Ontic's MCP server (ontic: #{ontic.error || "failed"}), so the session ended before its first prompt."

        {[
           {:notice, %{text: text}},
           {:turn_failed, %{reason: :error, reset_at: nil, detail: text}}
         ], [], %{state | checked?: true}}

      _ ->
        {[status], [], %{state | checked?: true}}
    end
  end

  defp server(server, state) do
    tools = server["tools"]

    %{
      name: server["name"],
      status: server_status(server["status"]),
      tools: if(is_list(tools), do: length(tools)),
      error: server["error"],
      foreign?: not state.own? and server["name"] not in state.mounts
    }
    |> Map.merge(own_server(server, state))
  end

  defp own_server(server, %{own?: true} = state) do
    if ours?(server, state),
      do: %{},
      else: %{own?: true, reads: reads(server["tools"]), source: server["source"]}
  end

  defp own_server(_server, _state), do: %{}

  # Ontic gave Claude this server in its own config, which Claude calls "dynamic".
  defp ours?(server, state),
    do: server["name"] in state.mounts and server["source"] in [nil, "dynamic"]

  # The tools their server marks as reading and not as destructive, by the name a
  # call has. Two tools can share one, and then both must read.
  defp reads(tools) when is_list(tools) do
    tools
    |> Enum.group_by(&normalize(to_string(&1["name"])), & &1["annotations"])
    |> Enum.filter(fn {_name, all} -> Enum.all?(all, &reads?/1) end)
    |> Enum.map(&elem(&1, 0))
  end

  defp reads(_none), do: []

  defp reads?(%{"readOnly" => true} = hint), do: Map.get(hint, "destructive", false) == false
  defp reads?(_unmarked), do: false

  defp server_status("connected"), do: :connected
  defp server_status("failed"), do: :failed
  defp server_status("needs-auth"), do: :needs_auth
  defp server_status("disabled"), do: :disabled
  defp server_status(_pending), do: :pending

  defp servers(state) do
    state.servers |> Map.values() |> Enum.sort_by(&{&1.name != "ontic", &1.name})
  end

  # system/init lists each server's status, and any change from the last
  # report goes out, even when the handshake's report never came. The tool
  # counts stay from mcp_status, and a server that connects drops its error.
  defp reconcile(listed, state) do
    before = state.servers

    servers =
      Enum.reduce(listed, state.servers, fn %{"name" => name} = server, acc ->
        status = server_status(server["status"])

        case acc do
          %{^name => %{status: ^status}} ->
            acc

          %{^name => known} ->
            error = if status == :connected, do: nil, else: known.error
            known = if known[:own?], do: %{known | reads: [], tools: nil}, else: known
            Map.put(acc, name, %{known | status: status, error: error})

          _ ->
            Map.put(acc, name, server(server, state))
        end
      end)

    state = %{state | servers: servers}

    if servers == before,
      do: {[], state},
      else: {[{:mcp_status, %{servers: servers(state)}}], state}
  end

  defp store("/" <> _ = home, "/" <> _ = cwd, id) when is_binary(id),
    do: Path.join([home, "projects", History.project_dir(cwd), id <> ".jsonl"])

  defp store(_home, _cwd, _id), do: nil

  ## Work beside the turn

  # Subagents and workflows report work. Other background tasks report jobs.
  defp task(%{"subtype" => "task_started", "task_id" => id, "task_type" => type} = msg, state)
       when is_binary(id) and type in ["local_agent", "local_workflow"] do
    call = msg["tool_use_id"]
    known = is_binary(call) && Map.get(state.subagents, call)

    info =
      present(%{
        work_id: id,
        name: msg["description"] || msg["workflow_name"],
        agent_type: msg["subagent_type"] || msg["workflow_name"],
        call_id: call,
        # A workflow always outlives the call that started it, and Claude does
        # not say so.
        background?: type == "local_workflow" or msg["is_backgrounded"] == true,
        model: known && known.model,
        workflow: if(type == "local_workflow", do: %{phases: [], agents: []})
      })

    subagents =
      if is_binary(call),
        do:
          Map.put(state.subagents, call, %{
            work_id: id,
            model: known && known.model,
            actual?: (known && known.actual?) == true
          }),
        else: state.subagents

    {[{:work_started, info}], [],
     %{state | work: MapSet.put(state.work, id), subagents: subagents}}
  end

  defp task(%{"subtype" => "task_started", "task_id" => id, "task_type" => type} = msg, state)
       when is_binary(id) and is_binary(type) do
    call = msg["tool_use_id"]

    job =
      %{job_id: id, kind: type, shows: :command, name: msg["description"], call_id: call}
      |> Map.merge(state.starts[call] || %{})
      |> present()

    cond do
      # A watcher Claude runs for itself is no work of the session's.
      msg["ambient"] == true -> {[], [], state}
      msg["is_backgrounded"] == false -> {[], [], put_in(state.quiet_jobs[id], job)}
      true -> start_job(job, state)
    end
  end

  # A command that ran in the foreground goes on in the background once its
  # time is up.
  defp task(
         %{"subtype" => "task_updated", "task_id" => id, "patch" => %{"is_backgrounded" => true}},
         state
       )
       when is_map_key(state.quiet_jobs, id) do
    {job, quiet} = Map.pop!(state.quiet_jobs, id)
    start_job(job, %{state | quiet_jobs: quiet})
  end

  defp task(%{"subtype" => "task_progress", "task_id" => id} = msg, state) do
    if MapSet.member?(state.work, id) do
      usage = msg["usage"] || %{}
      {workflow, state} = workflow(id, msg, state)

      info =
        present(%{
          work_id: id,
          tokens: usage["total_tokens"],
          tool_uses: usage["tool_uses"],
          last_action: msg["last_tool_name"],
          workflow: workflow
        })

      {[{:work_updated, info}], [], state}
    else
      {[], [], state}
    end
  end

  defp task(%{"subtype" => "task_notification", "task_id" => id} = msg, state) do
    wake? = state.wake_pending? or not state.in_turn?
    state = %{state | quiet_jobs: Map.delete(state.quiet_jobs, id)}

    cond do
      MapSet.member?(state.work, id) ->
        {workflow, state} = workflow(id, msg, state)

        {[{:work_done, id |> work_done(msg) |> put_workflow(workflow)}], [],
         %{
           state
           | work: MapSet.delete(state.work, id),
             workflows: Map.delete(state.workflows, id),
             wake_pending?: wake?
         }}

      MapSet.member?(state.jobs, id) ->
        {[{:job_done, job_done(id, msg)}], [],
         %{state | jobs: MapSet.delete(state.jobs, id), wake_pending?: wake?}}

      true ->
        {[], [], state}
    end
  end

  defp task(_msg, state), do: {[], [], state}

  defp start_job(%{job_id: id} = job, state),
    do: {[{:job_started, job}], [], %{state | jobs: MapSet.put(state.jobs, id)}}

  defp job_done(id, msg) do
    present(%{
      job_id: id,
      status: work_status(msg["status"]),
      summary: if(is_binary(msg["summary"]), do: clip(msg["summary"])),
      duration_ms: count(msg["duration_ms"])
    })
  end

  # What this message adds to what is known of a workflow's agents.
  defp workflow(id, msg, state) do
    known = state.workflows[id]

    case Workflow.changes(known, Workflow.report(msg)) do
      nil -> {nil, state}
      new -> {new, put_in(state.workflows[id], Workflow.merge(known, new))}
    end
  end

  defp put_workflow(info, nil), do: info
  defp put_workflow(info, workflow), do: Map.put(info, :workflow, workflow)

  ## Timers and loops

  # Claude reports a timer only as the answer to the call that set it.
  @schedule_tools ~w(CronCreate CronDelete ScheduleWakeup)

  defp remember_start(state, call, "Bash", %{"command" => command}),
    do: put_in(state.starts[call], %{command: command})

  defp remember_start(state, call, "Monitor", input),
    do: put_in(state.starts[call], %{shows: :monitor, command: input["command"]})

  defp remember_start(state, call, name, input) when name in @schedule_tools,
    do: put_in(state.starts[call], {name, input})

  defp remember_start(state, _call, _name, _input), do: state

  defp schedule(%{"type" => type, "tool_use_id" => call} = block, result, state)
       when type in @tool_result_types and is_map_key(state.starts, call) do
    {start, starts} = Map.pop!(state.starts, call)
    state = %{state | starts: starts}

    case start do
      {name, input} ->
        result = if is_map(result), do: result, else: %{}
        text = content_text(block["content"])
        failed? = block["is_error"] == true
        {if(failed?, do: [], else: schedule(name, input, call, result, text)), state}

      _command ->
        {[], state}
    end
  end

  defp schedule(_block, _result, state), do: {[], state}

  defp schedule("CronCreate", input, call, result, text) do
    case result["id"] || first_match(~r/(?:task|job) ([0-9a-f]{6,})/, text) do
      nil ->
        []

      id ->
        loop? = input["recurring"] != false

        job = %{
          job_id: "cron-" <> id,
          kind: "cron",
          shows: if(loop?, do: :loop, else: :timer),
          name: input["prompt"],
          call_id: call,
          cron: if(loop?, do: input["cron"]),
          every: if(loop?, do: result["humanSchedule"] || first_match(~r/\(([^)]+)\)/, text)),
          next_at: at(result["nextFireAt"])
        }

        [{:job_started, present(job)}]
    end
  end

  defp schedule("CronDelete", %{"id" => id}, _call, _result, _text) when is_binary(id),
    do: [{:job_done, %{job_id: "cron-" <> id, status: :stopped}}]

  defp schedule("ScheduleWakeup", %{"stop" => true}, _call, _result, _text),
    do: [{:job_done, %{job_id: "wakeup", status: :completed}}]

  defp schedule("ScheduleWakeup", input, call, result, _text) do
    job = %{
      job_id: "wakeup",
      kind: "wakeup",
      shows: :loop,
      name: input["prompt"] || input["reason"],
      call_id: call,
      next_at: at(result["scheduledFor"]) || in_seconds(input["delaySeconds"])
    }

    [{:job_started, present(job)}]
  end

  defp schedule(_name, _input, _call, _result, _text), do: []

  defp first_match(regex, text) when is_binary(text) do
    case Regex.run(regex, text, capture: :all_but_first) do
      [found] -> found
      nil -> nil
    end
  end

  defp at(ms) when is_integer(ms) do
    case DateTime.from_unix(ms, :millisecond) do
      {:ok, at} -> at
      _error -> nil
    end
  end

  defp at(_ms), do: nil

  defp in_seconds(n) when is_number(n), do: DateTime.add(DateTime.utc_now(), round(n))
  defp in_seconds(_n), do: nil

  # What a finished subagent reports: its status, and its summary and usage
  # when it sent them.
  defp work_done(id, msg) do
    usage = if is_map(msg["usage"]), do: msg["usage"], else: %{}

    present(%{
      work_id: id,
      status: work_status(msg["status"]),
      summary: if(is_binary(msg["summary"]), do: clip(msg["summary"])),
      tokens: usage["total_tokens"],
      tool_uses: usage["tool_uses"],
      duration_ms: usage["duration_ms"] || msg["duration_ms"]
    })
  end

  defp work_status("completed"), do: :completed
  defp work_status(status) when status in ["failed", "error"], do: :failed
  defp work_status(_stopped_or_killed), do: :stopped

  defp present(map), do: Map.reject(map, fn {_key, value} -> is_nil(value) end)

  defp with_work(info, nil), do: info
  defp with_work(info, work_id), do: Map.put(info, :work_id, work_id)

  ## Partial messages

  defp stream_event(
         %{"type" => "message_start", "message" => %{"id" => id} = message},
         _api,
         state
       ) do
    asked = %{model: message["model"], usage: message["usage"] || %{}}
    {[{:next_step, %{open: false}}], [], open(%{state | asked: asked}, id)}
  end

  # A reply that ends for a tool is followed by another step. In Code Mode this
  # is the only sign of one: the stream hides the script that runs the tools.
  defp stream_event(%{"type" => "message_delta", "delta" => delta} = event, _api, state) do
    step = if delta["stop_reason"] == "tool_use", do: [{:next_step, %{open: true}}], else: []
    {fill(event["usage"], state) ++ step, [], state}
  end

  defp stream_event(%{"type" => "content_block_start"} = event, api, state) do
    case event["content_block"] do
      %{"type" => "thinking"} when is_binary(api) ->
        thinking = Map.put(state.thinking, {api, event["index"]}, true)
        {[{:thinking, %{message_id: api, on: true}}], [], %{state | thinking: thinking}}

      _block ->
        {[], [], state}
    end
  end

  defp stream_event(
         %{
           "type" => "content_block_delta",
           "index" => index,
           "delta" => %{"type" => "thinking_delta", "thinking" => text}
         },
         api,
         state
       )
       when is_map_key(state.thinking, {api, index}) and is_binary(text) and text != "" do
    {[{:thinking_delta, %{message_id: api, text: text}}], [], state}
  end

  defp stream_event(
         %{"type" => "content_block_delta", "delta" => %{"type" => "text_delta", "text" => text}},
         api,
         state
       )
       when is_binary(api) do
    state = open(state, api)
    state = %{state | streamed: MapSet.put(state.streamed, api)}
    {[{:text_delta, %{message_id: api, text: text}}], [], state}
  end

  defp stream_event(%{"type" => "content_block_stop", "index" => index}, api, state) do
    case Map.pop(state.thinking, {api, index}) do
      {true, thinking} ->
        {[{:thinking, %{message_id: api, on: false}}], [], %{state | thinking: thinking}}

      {nil, _thinking} ->
        {[], [], state}
    end
  end

  defp stream_event(%{"type" => "message_stop"}, api, state) when is_binary(api),
    do: finish_messages(state, [api])

  defp stream_event(_event, _api, state), do: {[], [], state}

  # How full the context is after a reply. Its end names the output, and its start the input where
  # the end leaves that out. What was written to the cache is input that was not cached.
  defp fill(%{"output_tokens" => output} = ended, state) when is_integer(output) do
    usage = Map.merge((state.asked && state.asked.usage) || %{}, present(ended))

    if is_integer(usage["input_tokens"]) do
      input = usage["input_tokens"] + (usage["cache_creation_input_tokens"] || 0)
      cached = usage["cache_read_input_tokens"] || 0

      [{:fill, %{used: input + cached + output, input: input, cached: cached, output: output}}]
    else
      []
    end
  end

  defp fill(_none, _state), do: []

  # Only a result names the window, for each model that ran, a subagent's too.
  defp window(%{"modelUsage" => %{} = models}, %{asked: %{model: model}} = state) do
    used =
      models[state.model] || models[model] ||
        Enum.find_value(models, fn {_name, used} -> used["canonicalModel"] == model && used end)

    case used do
      %{"contextWindow" => window} when is_integer(window) and window > 0 ->
        {if(window != state.window, do: [{:fill, %{window: window}}], else: []),
         %{state | window: window}}

      _none ->
        {[], state}
    end
  end

  defp window(_msg, state), do: {[], state}

  ## Whole assistant messages

  defp assistant(%{"id" => id} = message, msg, state) do
    {requested, state} = requested_models(message["content"], state)
    {events, lines, state} = assistant_blocks(message, id, msg, state)
    {events ++ requested, lines, state}
  end

  defp assistant(_message, _msg, state), do: {[], [], state}

  defp assistant_blocks(message, id, msg, state) do
    state = open(state, id)
    state = if msg["error"], do: %{state | error: {msg["error"], text_of(message)}}, else: state
    host_hidden = MapSet.new(List.wrap(msg["hostHiddenToolUseIds"]))

    {events, state} =
      Enum.flat_map_reduce(message["content"] || [], state, &block(&1, id, host_hidden, &2))

    {events, [], state}
  end

  # The model an Agent call asks for (sonnet, opus, haiku, fable) stands
  # for its subagent's until the subagent's first reply names the one it
  # runs. Claude's Agent tool takes no effort, so a subagent shows none.
  defp requested_models(content, state) when is_list(content) do
    Enum.reduce(content, {[], state}, fn
      %{"type" => "tool_use", "id" => call, "name" => name, "input" => %{"model" => model}},
      {events, state}
      when name in ["Agent", "Task"] and is_binary(model) and model != "" ->
        {more, [], state} = subagent_model(state, call, model, false)
        {events ++ more, state}

      _block, acc ->
        acc
    end)
  end

  defp requested_models(_content, state), do: {[], state}

  # What Ontic knows of the subagent an Agent call started, by the call's
  # id: its work id once task_started names it, and its model. The model
  # its reply names replaces the one the call asked for, once.
  defp subagent_model(state, call, model, actual?) do
    known = Map.get(state.subagents, call, %{work_id: nil, model: nil, actual?: false})

    if known.actual? or (known.model != nil and not actual?) do
      {[], [], state}
    else
      known = %{known | model: model, actual?: actual?}
      state = %{state | subagents: Map.put(state.subagents, call, known)}

      events =
        if known.work_id, do: [{:work_updated, %{work_id: known.work_id, model: model}}], else: []

      {events, [], state}
    end
  end

  defp block(
         %{"type" => "tool_use", "id" => call_id, "name" => name} = block,
         _id,
         host_hidden,
         state
       ) do
    state = remember_start(state, call_id, name, block["input"] || %{})

    cond do
      name in @internal_tools or MapSet.member?(host_hidden, call_id) ->
        {[], %{state | hidden_tools: MapSet.put(state.hidden_tools, call_id)}}

      MapSet.member?(state.tools, call_id) ->
        {[], state}

      true ->
        input = block["input"] || %{}

        started =
          %{call_id: call_id, name: name, kind: kind(name), summary: summary(name, input)}
          |> put_path(input)
          |> put_action(input)
          |> Map.put(:input, input)

        {[{:tool_started, started}], %{state | tools: MapSet.put(state.tools, call_id)}}
    end
  end

  # Text that came whole, with no partial events before it: a synthetic error
  # message, or a stream recorded without --include-partial-messages.
  defp block(%{"type" => "text", "text" => text}, id, _host_hidden, state)
       when is_binary(text) and text != "" do
    if MapSet.member?(state.streamed, id),
      do: {[], state},
      else: {[{:text_delta, %{message_id: id, text: text}}], state}
  end

  defp block(_block, _id, _host_hidden, state), do: {[], state}

  # The file a tool call names, whole, for the turn's artifact check.
  defp put_path(started, input) do
    case Enum.find_value(~w(file_path notebook_path path), &input[&1]) do
      "/" <> _ = path -> Map.put(started, :path, path)
      _ -> started
    end
  end

  # What a tool with actions does (the Artifact tool's publish, list, read),
  # so the artifact check counts only a publish.
  defp put_action(started, %{"action" => action}) when is_binary(action),
    do: Map.put(started, :action, action)

  defp put_action(started, _input), do: started

  defp open(state, id) do
    if id in state.open or MapSet.member?(state.done, id),
      do: state,
      else: %{state | open: state.open ++ [id]}
  end

  defp finish_messages(state, ids) do
    ids = Enum.reject(ids, &MapSet.member?(state.done, &1))
    events = for id <- ids, do: {:message_done, %{message_id: id, role: :assistant}}
    done = Enum.reduce(ids, state.done, &MapSet.put(&2, &1))
    {events, [], %{state | open: state.open -- ids, done: done}}
  end

  defp tool_result(%{"type" => type, "tool_use_id" => id} = block, state)
       when type in @tool_result_types do
    if MapSet.member?(state.hidden_tools, id) do
      []
    else
      status = if block["is_error"] == true, do: :failed, else: :completed
      {output, truncated?} = raw_text(block["content"])

      info = %{
        call_id: id,
        status: status,
        summary: clip(content_text(block["content"])),
        output: output,
        truncated?: truncated?
      }

      [
        {:tool_updated,
         Ontic.Attachments.with_sources(info, Ontic.Attachments.image_sources(block["content"]))}
      ]
    end
  end

  defp tool_result(_block, _state), do: []

  ## Permission requests

  defp control_request("can_use_tool", id, request, state) do
    tool = request["tool_name"] || ""
    input = request["input"] || %{}

    call =
      %{
        request_id: id,
        tool: tool,
        input: input,
        tool_use_id: request["tool_use_id"],
        server: server_of(request, tool, state),
        work_id: request["agent_id"]
      }
      |> name_server(request, state)

    cond do
      tool == "AskUserQuestion" ->
        question(call, state)

      call.server == "ontic" and not own_call?(call, state) ->
        {[], [response(call, :allow)], state}

      own_call?(call, state) or foreign?(call.server, state) or
          state.mode in [:gate_answered, :run_free] ->
        {[], [response(call, ask_gate(call, state))], state}

      true ->
        case ask(call, state) do
          :ask ->
            event =
              {:approval_requested,
               with_work(
                 %{
                   request_id: id,
                   call_id: call.tool_use_id,
                   tool: tool,
                   input_summary: summary(tool, input)
                 },
                 call.work_id
               )}

            {[event], [], %{state | pending: Map.put(state.pending, id, call)}}

          verdict ->
            {[], [response(call, verdict)], state}
        end
    end
  end

  defp control_request("hook_callback", id, %{"callback_id" => @gate_hook} = request, state),
    do:
      {[], [control_response(id, hook_output(hook_gate(request["input"], state), request))],
       state}

  # A host with no SDK MCP servers gets no other request; an unknown one is
  # answered with an error, so Claude never waits on it.
  defp control_request(subtype, id, _request, state) do
    reply =
      line(%{
        "type" => "control_response",
        "response" => %{
          "subtype" => "error",
          "request_id" => id,
          "error" => "Ontic does not handle #{subtype}"
        }
      })

    {[], [reply], state}
  end

  # An agent's question waits for the owner's own answers in every mode, ahead
  # of every allow path: allowed with no answers, the tool would run empty.
  # Its questions are keyed by their words, so two with the same words are
  # refused before any card opens.
  defp question(call, state) do
    questions = questions(call.input)
    texts = Enum.map(questions, & &1["question"])

    cond do
      questions == [] ->
        {[], [response(call, {:deny, "Ask at least one question."})], state}

      length(Enum.uniq(texts)) != length(texts) ->
        deny = {:deny, "Two of your questions have the same words. Ask each one once."}
        {[], [response(call, deny)], state}

      true ->
        call = Map.merge(call, %{kind: :question, questions: questions})

        case open_question(call, state) do
          {:deny, _reason} = deny ->
            {[], [response(call, deny)], state}

          _ask ->
            event =
              {:approval_requested,
               with_work(
                 %{
                   request_id: call.request_id,
                   call_id: call.tool_use_id,
                   tool: call.tool,
                   input_summary: hd(texts),
                   kind: :question,
                   questions: questions
                 },
                 call.work_id
               )}

            {[event], [], %{state | pending: Map.put(state.pending, call.request_id, call)}}
        end
    end
  end

  defp open_question(call, state) do
    if Code.ensure_loaded?(state.gate) and function_exported?(state.gate, :question, 2),
      do: state.gate.question(call, gate_context(state)),
      else: :ask
  end

  # AskUserQuestion's questions as a question hold keeps them. Claude always
  # takes a typed answer, and none is secret.
  defp questions(%{"questions" => questions}) when is_list(questions) do
    for %{"question" => text} = q <- questions, is_binary(text) and text != "" do
      %{
        "id" => text,
        "header" => if(is_binary(q["header"]), do: q["header"], else: ""),
        "question" => text,
        "options" =>
          for(
            %{"label" => label} = option <- List.wrap(q["options"]),
            is_binary(label),
            do: %{"label" => label, "description" => option["description"]}
          ),
        "multiple" => q["multiSelect"] == true,
        "other" => true,
        "secret" => false
      }
    end
  end

  defp questions(_input), do: []

  # Any server outside Ontic's and the definition's mounts is foreign, known
  # from system/init or not.
  defp foreign?(server, state), do: is_binary(server) and server not in state.mounts

  # Ask mode: a session allowance answers at once, and an ask hold the gate
  # could not open denies; otherwise the gate opens the ask hold and the owner
  # decides.
  defp ask(call, state) do
    if function_exported?(state.gate, :ask, 2) do
      # The request does not name the folder the shell stands in. The callback did.
      cwd = Rows.cwd(state.session, call.tool_use_id)

      case state.gate.ask(call, %{gate_context(state) | cwd: cwd}) do
        :allow -> :allow
        {:deny, _reason} = deny -> deny
        _ask -> :ask
      end
    else
      :ask
    end
  end

  defp server_of(%{"mcp_server" => %{"name" => name}}, _tool, _state) when is_binary(name),
    do: name

  defp server_of(_request, "mcp__" <> rest, state) do
    known = Enum.sort_by(state.mounts ++ state.foreign, &byte_size(normalize(&1)), :desc)

    Enum.find(known, &String.starts_with?(rest, normalize(&1) <> "__")) ||
      hd(String.split(rest, "__", parts: 2))
  end

  defp server_of(_request, _tool, _state), do: nil

  # Claude names a server's tools mcp__<name>__<tool>, with each character of
  # the name outside [A-Za-z0-9_-] made an underscore.
  defp normalize(name), do: String.replace(name, ~r/[^A-Za-z0-9_-]/, "_")

  # What the callback recorded stands for the id alone. A call to one of the program's
  # own servers goes back to the gate, which knows it by its server, tool and input.
  defp ask_gate(call, state) do
    recorded = if own_call?(call, state), do: nil, else: hooked(call, state)
    recorded || state.gate.answer(call, gate_context(state))
  end

  # The gate's answer to the PreToolUse callback, at the directory Claude's
  # shell stands in. A gate that fails never keeps a call waiting: Run free
  # goes on, and ask mode denies.
  defp hook_gate(input, state) do
    call =
      %{
        tool: input["tool_name"],
        input: input["tool_input"],
        tool_use_id: input["tool_use_id"],
        server: server_of(input, input["tool_name"], state)
      }
      |> name_server(input, state)

    Rows.put_cwd(state.session, call.tool_use_id, input["cwd"])
    state.gate.answer(call, %{gate_context(state) | cwd: input["cwd"] || state.cwd})
  rescue
    error -> gate_failed(error.__struct__, input, state)
  catch
    kind, _reason -> gate_failed(kind, input, state)
  end

  # What Claude says about the call's server, for the gate, which goes by it alone.
  defp name_server(call, request, %{own?: true}),
    do: Map.put(call, :mcp_server, request["mcp_server"])

  defp name_server(call, _request, _state), do: call

  # Whether the call may go to a server the program has set up itself.
  defp own_call?(%{tool: "mcp__" <> _ = tool, mcp_server: given} = call, state) do
    case given do
      %{"name" => "" <> _} -> not ours?(given, state)
      _unsaid -> call.server not in state.mounts or tool =~ ~r/\Amcp__ontic__.*__/
    end
  end

  defp own_call?(_call, _state), do: false

  defp gate_failed(why, input, state) do
    Logger.error("Ontic's gate failed for Claude session #{state.session}: #{inspect(why)}")

    if state.mode == :ask or (state.own? and match?("mcp__" <> _, input["tool_name"])),
      do: {:deny, "Ontic's gate could not check this call, so it did not run."},
      else: :allow
  end

  # With no decision the call goes on to Claude's own permission flow.
  defp hook_output(:allow, request) do
    case @c3_gate.schedule_hint(request["input"]["tool_name"]) do
      nil ->
        %{}

      hint ->
        %{"hookSpecificOutput" => %{"hookEventName" => "PreToolUse", "additionalContext" => hint}}
    end
  end

  defp hook_output({:deny, reason}, _request) do
    %{
      "hookSpecificOutput" => %{
        "hookEventName" => "PreToolUse",
        "permissionDecision" => "deny",
        "permissionDecisionReason" => reason
      }
    }
  end

  # The verdict the PreToolUse callback recorded for this call before Claude
  # asked about the same tool-use id. Asking the gate again would spend an
  # allowance the owner approved and open a second hold, so a recorded allow
  # allows and a recorded hold or deny denies. nil when the gate has not seen
  # the call, which it then checks itself.
  defp hooked(%{tool_use_id: id}, %{session: session})
       when is_binary(id) and id != "" and is_binary(session) do
    case :ets.lookup(@gate_checks, {:check, session, id}) do
      [{_key, :allow}] ->
        :allow

      [{_key, verdict}] when verdict in [:hold, :deny] ->
        {:deny,
         "Ontic's gate held or denied this call when the hook checked it, so it did not run."}

      [] ->
        nil
    end
  end

  defp hooked(_call, _state), do: nil

  defp gate_context(state) do
    %{
      session_id: state.session,
      cwd: state.cwd,
      mounts: state.mounts,
      foreign: state.foreign,
      mode: state.mode
    }
  end

  defp response(call, :allow),
    do: control_response(call.request_id, %{"behavior" => "allow", "updatedInput" => call.input})

  defp response(call, {:allow, input}),
    do: control_response(call.request_id, %{"behavior" => "allow", "updatedInput" => input})

  defp response(call, {:deny, text}),
    do: control_response(call.request_id, %{"behavior" => "deny", "message" => text})

  defp control_response(id, body) do
    line(%{
      "type" => "control_response",
      "response" => %{"subtype" => "success", "request_id" => id, "response" => body}
    })
  end

  @doc """
  The floor this module knows, the gate until stage C3's: a tool of a server
  the session does not mount is denied, and anything else is allowed.
  """
  @spec answer(map(), map()) :: :allow | {:deny, String.t()}
  def answer(%{server: server}, %{mounts: mounts}) when is_binary(server) do
    if server in mounts, do: :allow, else: {:deny, "#{server} is not mounted for this agent."}
  end

  def answer(%{server: server}, %{foreign: foreign}) when is_binary(server) do
    if server in foreign, do: {:deny, "#{server} is not mounted for this agent."}, else: :allow
  end

  def answer(_call, _context), do: :allow

  ## result

  defp result(msg, state) do
    {done, [], state} = finish_messages(state, state.open)
    {usage, state} = usage(msg, state)
    {window, state} = window(msg, state)

    {ending, state} =
      cond do
        state.cancelling ->
          {[{:turn_done, %{stop: :cancelled}}],
           %{state | cancelling: false, prompted: max(state.prompted - 1, 0)}}

        failure = failure(msg, state) ->
          {[failed(failure, msg, state)], %{state | prompted: 0}}

        state.prompted > 0 and autonomous_result?(msg, state) ->
          # An autonomous background-task wake turn completed before Claude read
          # our pending user prompt from stdin. Leave `prompted` intact and do
          # not prematurely end the user's turn.
          {[], state}

        msg["subtype"] == "error_max_turns" ->
          Logger.warning(
            "claude turn reached max turns: session=#{state.session} terminal_reason=#{inspect(msg["terminal_reason"])}"
          )

          {[{:turn_done, %{stop: :max_turn_requests}}],
           %{state | prompted: max(state.prompted - 1, 0)}}

        msg["is_error"] == true ->
          stop = error_stop(msg, state)

          text =
            "Claude ended the turn with an error (#{msg["subtype"]}, #{msg["terminal_reason"]})."

          Logger.warning(
            "claude turn error: session=#{state.session} stop=#{stop} subtype=#{inspect(msg["subtype"])} terminal_reason=#{inspect(msg["terminal_reason"])} detail=#{inspect(error_detail(msg, state))}"
          )

          {[{:notice, %{text: text}}, {:turn_done, %{stop: stop}}],
           %{state | prompted: max(state.prompted - 1, 0)}}

        true ->
          {[{:turn_done, %{stop: stop(msg)}}], %{state | prompted: max(state.prompted - 1, 0)}}
      end

    # A subagent's request outlives the parent's turn.
    pending = Map.filter(state.pending, fn {_id, call} -> call.work_id != nil end)

    {done ++ window ++ [usage | ending], [],
     %{
       state
       | error: nil,
         pending: pending,
         thinking: %{},
         in_turn?: false,
         replayed?: false,
         wake_pending?: false,
         streamed: MapSet.new(),
         done: MapSet.new(),
         tools: MapSet.new(),
         hidden_tools: MapSet.new()
     }}
  end

  defp autonomous_result?(msg, state) do
    autonomous_origin?(msg) or (state.wake_pending? and not state.replayed?)
  end

  defp autonomous_origin?(%{"origin" => %{"kind" => kind}})
       when is_binary(kind) and kind != "user",
       do: true

  defp autonomous_origin?(_msg), do: false

  defp error_stop(msg, state) do
    if Regex.match?(@context_exhausted, error_detail(msg, state)),
      do: :context_exhausted,
      else: :turn_error
  end

  defp error_detail(msg, state) do
    {error, text} = state.error || {nil, nil}

    [error, text, msg["result"], msg["api_error"], msg["subtype"], msg["terminal_reason"]]
    |> Enum.filter(&is_binary/1)
    |> Enum.join(" ")
  end

  defp usage(msg, state) do
    u = msg["usage"] || %{}
    total = msg["total_cost_usd"]

    # total_cost_usd grows over the whole Claude session, resumes included;
    # model_usage_since_last_result holds this turn's share.
    cost =
      case msg["model_usage_since_last_result"] do
        %{} = models when map_size(models) > 0 ->
          models |> Map.values() |> Enum.map(&(&1["costUSD"] || 0)) |> Enum.sum()

        _none ->
          if is_number(total), do: max(total - state.cost, 0.0)
      end

    parts = parts(msg["model_usage_since_last_result"], u["speed"])

    # `usage` leaves subagents out while the cost has them, so the tokens come from the
    # models' own counts where Claude gives them.
    counts =
      if parts == [],
        do: tokens(u),
        else: parts |> Enum.reduce(%{}, &add(&2, &1)) |> Map.delete(:cost_usd)

    usage =
      counts
      |> Map.merge(%{cost_usd: cost, binary_version: state.version, parts: parts})
      |> Map.merge(Event.answered_by(msg["model_usage_since_last_result"], state.model))

    {{:usage, usage}, %{state | cost: if(is_number(total), do: total, else: state.cost)}}
  end

  defp parts(%{} = models, speed) do
    for {name, used} <- Enum.sort(models) do
      %{
        model: used["canonicalModel"] || name,
        model_confirmed: true,
        service_tier: speed,
        input: used["inputTokens"],
        output: used["outputTokens"],
        cache_read: used["cacheReadInputTokens"],
        cache_write: used["cacheCreationInputTokens"],
        cache_write_5m: used["cacheCreationEphemeral5mInputTokens"],
        cache_write_1h: used["cacheCreationEphemeral1hInputTokens"],
        thinking: used["thinkingTokens"],
        cost_usd: used["costUSD"]
      }
    end
  end

  defp parts(_none, _speed), do: []

  # `cache_write` is the whole. The other two are its parts by how long the cache
  # lasts, since Claude prices them apart, so no total adds them.
  defp tokens(usage) do
    kept = usage["cache_creation"] || %{}

    %{
      input: usage["input_tokens"],
      output: usage["output_tokens"],
      cache_read: usage["cache_read_input_tokens"],
      cache_write: usage["cache_creation_input_tokens"],
      cache_write_5m: kept["ephemeral_5m_input_tokens"],
      cache_write_1h: kept["ephemeral_1h_input_tokens"],
      thinking: get_in(usage, ["output_tokens_details", "thinking_tokens"])
    }
  end

  @doc """
  What a turn that began at `from` used, read from the transcript, for one that
  was cut before its result. It is the turn's `usage` map without a cost, which
  only a result gives, and empty when nothing can be read.
  """
  @spec cut_usage(Ontic.Sessions.Session.t(), DateTime.t()) :: map()
  def cut_usage(session, from) do
    case History.calls_since(session, from) do
      {:ok, [_ | _] = calls} ->
        sums = Enum.reduce(calls, %{}, fn {_model, usage}, sums -> add(sums, tokens(usage)) end)
        parts = cut_parts(calls)

        by_model =
          Enum.reduce(calls, %{}, fn {model, usage}, by_model ->
            said = %{"outputTokens" => usage["output_tokens"] || 0}
            Map.update(by_model, model, said, &add(&1, said))
          end)

        answered = Event.answered_by(by_model, session.model)

        answered =
          if match?([_], answered.models), do: Map.delete(answered, :models), else: answered

        sums
        |> Map.merge(answered)
        |> Map.put(:parts, parts)
        |> Map.new(fn {key, value} -> {to_string(key), value} end)

      _nothing ->
        %{}
    end
  end

  # Each call is one request, so its own length says what it cost.
  defp cut_parts(calls) do
    calls
    |> Enum.group_by(fn {model, usage} -> {model, usage["speed"], band(model, usage)} end)
    |> Enum.sort()
    |> Enum.map(fn {{model, speed, band}, calls} ->
      calls
      |> Enum.reduce(%{}, fn {_model, usage}, sums -> add(sums, tokens(usage)) end)
      |> Map.merge(%{model: model, model_confirmed: true, service_tier: speed, band: band})
      |> Map.reject(fn {_key, value} -> is_nil(value) end)
      |> Map.new(fn {key, value} -> {to_string(key), value} end)
    end)
  end

  defp band(model, usage) do
    %{input: input, cache_read: read, cache_write: write} = tokens(usage)
    Prices.band(model, (input || 0) + (read || 0) + (write || 0))
  end

  defp add(sums, counts) do
    for {key, n} when is_number(n) <- counts, reduce: sums do
      sums -> Map.update(sums, key, n, &(&1 + n))
    end
  end

  defp failure(%{"is_error" => true} = msg, state) do
    {error, text} = state.error || {nil, nil}

    said =
      [error, text, msg["result"], msg["api_error"]]
      |> Enum.filter(&is_binary/1)
      |> Enum.join(" ")

    cond do
      error == "rate_limit" or msg["api_error_status"] == 429 or Regex.match?(@quota, said) ->
        :quota

      error == "authentication_failed" or Regex.match?(@login, said) ->
        :login_expired

      true ->
        nil
    end
  end

  defp failure(_msg, _state), do: nil

  defp failed(:quota, msg, state) do
    reset_at =
      case usage_impl().reset_at(:claude, state.profile, []) do
        {:ok, at} -> at
        {:error, _reason} -> nil
      end

    {:turn_failed,
     %{reason: :quota, reset_at: reset_at, detail: msg["result"] || "Claude's quota ran out."}}
  end

  defp failed(:login_expired, msg, _state) do
    {:turn_failed,
     %{reason: :login_expired, reset_at: nil, detail: msg["result"] || "Claude's login expired."}}
  end

  defp stop(%{"subtype" => "error_max_turns"}), do: :max_turn_requests
  defp stop(%{"stop_reason" => "max_tokens"}), do: :max_tokens
  defp stop(%{"stop_reason" => "refusal"}), do: :refusal
  defp stop(_msg), do: :end_turn

  ## Commands

  # Claude reads a second user line before its next step. Handed over while it
  # writes its last reply, the line could start a turn of its own instead.
  @impl Ontic.Harness
  def steers, do: :step

  @impl Ontic.Harness
  def command({:steer, prompt}, state) do
    uuid = Ecto.UUID.generate()
    line = prompt |> prompt_message(state) |> Map.put("uuid", uuid) |> line()
    {:write, line, %{state | steers: Map.put(state.steers, uuid, prompt.message_id)}}
  end

  def command({:unsteer, mid}, state) do
    case Enum.find(state.steers, &(elem(&1, 1) == mid)) do
      {uuid, ^mid} ->
        {line, state} = unsteer(uuid, state)
        {:write, line, state}

      nil ->
        {:error, :not_pending}
    end
  end

  def command({:prompt, prompt}, state) do
    {line, state} = write_prompt(prompt, state)
    {:write, line, state}
  end

  def command({:approval, id, decision, note}, state) do
    case Map.pop(state.pending, id) do
      {nil, _pending} ->
        {:error, :not_pending}

      {call, pending} ->
        {:write, response(call, answer(call, decision, note)), %{state | pending: pending}}
    end
  end

  # Stop denies the turn's own waiting permission/question requests so Claude
  # does not block forever in :waiting; subagent requests stay open.
  def command(:cancel, state) do
    {kept, turn_pending} =
      Map.split_with(state.pending, fn {_id, call} -> call[:work_id] != nil end)

    denies =
      turn_pending
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map(fn {_id, call} -> response(call, {:deny, "Turn cancelled."}) end)

    {interrupt, state} = request(%{"subtype" => "interrupt"}, nil, %{state | pending: kept})
    # Claude answers what still waits right after an interrupt, so take it back first.
    {back, state} = unsteer_all(state)
    {:write, back ++ denies ++ [interrupt], %{state | cancelling: true}}
  end

  def command({:permission_mode, mode}, state) when mode in [:ask, :gate_answered] do
    {line, state} =
      request(%{"subtype" => "set_permission_mode", "mode" => "default"}, nil, state)

    {:write, line, %{state | mode: mode}}
  end

  # A refresh asks once initialize answered, under its own purpose, so its
  # reply never stands in for the handshake's report.
  def command(:mcp_status, %{initialized?: false}), do: {:error, :not_ready}

  def command(:mcp_status, state) do
    {line, state} = request(%{"subtype" => "mcp_status"}, :mcp_refresh, state)
    {:write, line, state}
  end

  def command(:close, _state), do: {:error, :no_close}

  # A question's answers go back keyed by each question's words, a pick-any
  # question's labels joined with ", ", as AskUserQuestion reads them (probe
  # Q1). Anything but answers dismisses it, so it never runs empty.
  defp answer(%{kind: :question} = call, {:answers, answers}, _note) do
    given =
      Map.new(call.questions, fn q ->
        {q["question"], answers |> Map.get(q["id"], []) |> List.wrap() |> Enum.join(", ")}
      end)

    {:allow, Map.put(call.input, "answers", given)}
  end

  defp answer(%{kind: :question}, _decision, note),
    do: {:deny, note || "#{Ontic.Identity.display_name()} dismissed the question."}

  defp answer(_call, :allow, _note), do: :allow

  defp answer(_call, _decision, note),
    do: {:deny, note || "#{Ontic.Identity.display_name()} denied it."}

  defp write_prompt(prompt, state),
    do: {prompt |> prompt_message(state) |> line(), %{state | prompted: state.prompted + 1}}

  defp prompt_message(prompt, state) do
    %{
      "type" => "user",
      "message" => %{"role" => "user", "content" => prompt_content(prompt)},
      "parent_tool_use_id" => nil,
      "session_id" => state.claude_id || ""
    }
  end

  defp unsteer_all(state),
    do: state.steers |> Map.keys() |> Enum.map_reduce(state, &unsteer/2)

  defp unsteer(uuid, state) do
    request(
      %{"subtype" => "cancel_async_message", "message_uuid" => uuid},
      {:unsteer, uuid},
      state
    )
  end

  defp prompt_content(prompt) do
    text = Command.text(prompt)

    case Command.encoded_images(prompt) do
      [] ->
        text

      images ->
        Command.text_blocks(text) ++
          Enum.map(images, fn {mime, data} ->
            %{
              "type" => "image",
              "source" => %{"type" => "base64", "media_type" => mime, "data" => data}
            }
          end)
    end
  end

  # A request whose reply this module reads keeps its purpose by id.
  defp request(body, purpose, state) do
    id = "ontic-#{state.next}"
    line = line(%{"type" => "control_request", "request_id" => id, "request" => body})
    asks = if purpose, do: Map.put(state.asks, id, purpose), else: state.asks
    {line, %{state | next: state.next + 1, asks: asks}}
  end

  # It is asked once, so it has an id of its own and takes none of the numbered ones.
  defp ask_context(state) do
    id = "ontic-context"
    body = %{"subtype" => "get_context_usage", "detail" => "summary"}
    line = line(%{"type" => "control_request", "request_id" => id, "request" => body})
    {line, %{state | asks: Map.put(state.asks, id, :context_usage)}}
  end

  defp line(map), do: [Jason.encode!(map), "\n"]

  ## Exits and resume

  @impl Ontic.Harness
  def classify_exit(_status, stderr_tail, state) do
    said = Enum.join([stderr_tail | error_text(state)], " ")

    cond do
      Regex.match?(@login, said) -> :login_expired
      Regex.match?(@quota, said) -> :quota
      true -> :crashed
    end
  end

  defp error_text(%{error: {error, text}}), do: Enum.filter([error, text], &is_binary/1)
  defp error_text(_state), do: []

  @impl Ontic.Harness
  def resumable?(pointer), do: match?({:ok, _path}, History.locate(pointer))

  @impl Ontic.Harness
  def history(pointer), do: History.read(pointer)

  @impl Ontic.Harness
  def subagent_history(pointer, work_id, opts), do: History.subagent(pointer, work_id, opts)

  @impl Ontic.Harness
  def job_output(pointer, job_id, opts), do: History.job_output(pointer, job_id, opts)

  ## Summaries

  @doc "What kind of tool a Claude tool name is."
  @spec kind(String.t()) :: atom()
  def kind("Bash"), do: :shell
  def kind(name) when name in ~w(Read Grep Glob LS NotebookRead), do: :read
  def kind(name) when name in ~w(Write Edit MultiEdit NotebookEdit), do: :edit
  def kind(name) when name in ~w(WebFetch WebSearch), do: :web
  def kind(name) when name in ~w(Task Agent), do: :agent
  def kind("mcp__" <> _rest), do: :mcp
  def kind(_name), do: :tool

  @doc "A one-line summary of a tool call's input, at most 200 characters."
  @spec summary(String.t(), map()) :: String.t()
  def summary("Bash", %{"command" => command}) when is_binary(command), do: clip(command)
  def summary(_tool, %{"file_path" => path}) when is_binary(path), do: clip(path)
  def summary(_tool, %{"pattern" => pattern}) when is_binary(pattern), do: clip(pattern)
  def summary(_tool, %{"url" => url}) when is_binary(url), do: clip(url)
  def summary(_tool, input) when is_map(input) and map_size(input) == 0, do: ""
  def summary(_tool, input), do: input |> Jason.encode!() |> clip()

  defp clip(text) do
    text = text |> String.replace(~r/\s+/, " ") |> String.trim()

    if String.length(text) > @summary_max,
      do: String.slice(text, 0, @summary_max - 1) <> "…",
      else: text
  end

  # A result's text as it came, lines kept, capped at 64 KB, for the session
  # to read words from and keep in its call cache: {text, whether it was cut}.
  defp raw_text(content) do
    text =
      case content do
        text when is_binary(text) -> text
        blocks when is_list(blocks) -> Enum.map_join(blocks, "\n", &block_text/1)
        _ -> ""
      end

    if byte_size(text) > @output_cap,
      do: {String.replace_invalid(binary_part(text, 0, @output_cap), ""), true},
      else: {text, false}
  end

  defp block_text(%{"type" => "text", "text" => text}) when is_binary(text), do: text
  defp block_text(%{"type" => "tool_reference", "tool_name" => name}), do: name
  defp block_text(_block), do: ""

  defp content_text(text) when is_binary(text), do: text

  defp content_text(blocks) when is_list(blocks) do
    Enum.map_join(blocks, " ", fn
      %{"type" => "text", "text" => text} -> text
      %{"type" => "tool_reference", "tool_name" => name} -> name
      _block -> ""
    end)
  end

  defp content_text(_content), do: ""

  defp text_of(%{"content" => blocks}) when is_list(blocks), do: content_text(blocks)
  defp text_of(_message), do: nil

  defp usage_impl, do: Keyword.get(config(), :usage, Ontic.Usage)
  defp config, do: Ontic.Env.get(__MODULE__, [])
end
