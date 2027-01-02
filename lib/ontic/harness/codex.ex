defmodule Ontic.Harness.Codex do
  @moduledoc """
  Agents on Codex over `codex app-server` (ontic.harness.codex), pinned to
  codex-cli 0.174.0: stdio JSON-RPC, one message per line, without the
  `jsonrpc` key. Built from the schema that version generates
  (priv/codex_schema, `Ontic.Harness.Codex.Schema`) and spike S0c's
  recordings under test/fixtures/codex; Brain v1's adapter targeted 0.101 and
  nothing is ported from it. `Ontic.Harness.Codex.Canary` catches a binary
  that drops or changes what this module sends or reads.

  Starter sessions disable inherited MCP servers before starting Codex.
  They verify the live account, trusted hook, workspace sandbox and complete
  MCP inventory before the first prompt. An external server ends the session.

  The legacy launch (`argv/1`) is the codex agent shim by absolute path with
  `app-server`, `CODEX_HOME` set to the profile's home by
  `Ontic.Runtime.Launch`. Ontic's MCP server comes in through
  `-c mcp_servers.ontic.url` with `bearer_token_env_var`, so the bearer
  reaches Codex only as `ONTIC_MCP_TOKEN`. Every other server in the
  profile's config.toml gets `enabled=false`, except those that carry the
  definition's mcpd mounts. HTTP mounts are pointed at Ontic's mcpd URL.
  A stdio mount keeps its transport and the session reports how to switch
  it. ChatGPT's connectors are turned off with
  `features.apps=false`. Legacy turns run without an OS write fence:
  threads start with sandbox `danger-full-access` (ontic.decision.friction_floor),
  and the floor is the answer to each approval request below.

  The legacy handshake is `initialize`, `initialized`, then `thread/start` (cwd,
  the definition's instructions as developer instructions, the approval
  policy) for a new session or `thread/resume` with the stored thread id for
  a returning one. Before any prompt it asks `mcpServerStatus/list` for the
  thread: a loaded server outside Ontic's and the definition's is recorded as
  foreign, which the gate denies, with one notice line naming it, and the
  session goes on; no ontic server ends the session before its first prompt.
  Beside it goes `skills/list` for the session's cwd
  (ontic.harness.codex.req.skills_and_status, probe
  test/fixtures/codex/probes/probe_s3_skills_status.jsonl). The reply's
  enabled skills go out as a `commands` event, and the status reply as an
  `mcp_status` event with each mounted or loaded server's runtime status,
  tool count and tools error. `mcpServer/startupStatus/updated` moves a
  server's status once the thread is ready, `skills/changed` asks
  `skills/list` again, and `command(:mcp_status, state)` asks
  `mcpServerStatus/list` again for Session Info's refresh. A prompt that
  starts with `/name` or `$name` for a listed skill goes out as the
  `$name` text with a skill input item naming the skill's path
  (`Ontic.Commands.route/3`), and so does each listed skill named
  mid-sentence (`Ontic.Commands.mentions/2`); any other command goes out
  as typed.
  The thread id, rollout path and the version Codex reports become the
  session's pointer (`session_started`).

  A prompt goes out as `turn/start` only once the thread is ready and no
  turn runs; one that arrives earlier waits in this module's queue
  (ontic.harness.codex.one_turn_at_a_time). Explicit steering uses the
  active turn ID as a precondition and checks the ID in the reply. Notifications become
  `Ontic.Harness.Event`s with Codex's item ids as message and call ids:
  agent message deltas and completions, reasoning as thinking, command
  execution as Bash, file changes as `apply_patch` and MCP calls as
  `mcp__<server>__<tool>`, the names `Ontic.Runtime.Gate.gated?/1` reads.
  `thread/tokenUsage/updated` gives usage, `turn/completed` the turn's end.
  A method this module does not know is ignored.

  Subagents run on threads of their own, on the same connection (probe
  CX1), so every notification is routed by `threadId`. Only the session's
  own thread writes into its turn; a subagent's thread never ends, extends
  or writes into it, and keeps running after it ends (probe CX2b). A
  `subAgentActivity` that starts or re-tasks a subagent, or the subagent's
  own `turn/started`, gives `work_started` with its thread id and the name
  in its agent path; its token updates give `work_updated` with its own
  total, and its `turn/completed` gives `work_done`, failed when its turn
  failed, so a subagent's failure, a quota hit included, ends no turn and
  no session. A usage event is the change since a thread's previous total, so
  none is negative. What a subagent spent goes along with the session's next
  one, or with its turn's end, so the turn counts it too. A
  subagent's approval request carries its thread as `work_id` and stays
  answerable after the session's turn ends.

  Approvals: every legacy thread runs `approvalPolicy: untrusted`, whatever the
  permission. Under sandbox `danger-full-access`, 0.173 sends no approval
  request at all with `on-request`; with `untrusted` it asks before every
  command outside its known-safe read-only list, every `apply_patch` and
  every MCP tool call (S0c, and a live probe on 0.173.0).
  `item/commandExecution/requestApproval`, `item/fileChange/requestApproval`
  and the MCP tool-call elicitation (`mcpServer/elicitation/request` with
  `codex_approval_kind: mcp_tool_call`, S0c) are answered at once for Ontic's
  own tools, for a call a session allowance covers, and from the gate for a
  foreign server's tool or in run-free and gate-answered mode. Otherwise the
  gate opens one ask hold, the request stays unanswered and becomes one
  `approval_requested`, and `command/2` answers it with `accept` or
  `decline` only, never a for-session or policy-changing decision. Stop
  writes `turn/interrupt` and answers each open request `cancel`.

  Questions: `item/tool/requestUserInput` waits for the owner in every mode.
  The gate's `question/2` opens a question hold and the request becomes one
  `approval_requested` with `kind: :question` and its questions, each keyed
  by its id, with `options: null` read as a typed answer only and
  `isOther` and `isSecret` kept per question. `command/2` answers it with
  `{"answers": {<id>: {"answers": [...]}}}`; a dismissal, Stop and any
  other answer send `{"answers": {}}`, never a `decision`.

  A failed turn ends as `quota` on `usageLimitExceeded`, with the reset
  time from the error's text, else from `Ontic.Usage` (`agent-usage --tool
  codex`), else none, and as `login_expired` on a 401 or `unauthorized`.

  A session that loads the owner's own MCP servers (`Ontic.OwnServers.Codex`) has
  Ontic's hook, and starts no thread before `hooks/list` says that Codex runs it. Each
  of those servers is reported with the tools that only read, asked again when a server
  gets ready.

  Any other legacy thread has no hook of Ontic's, so the gate checks each call when
  Codex asks about it. A PreToolUse hook that posts to `POST /gate` runs
  before Codex starts the item and asks, under the same item id, so a
  request for a call a hook already took through the gate is answered from
  that check. A decline carries no reason, so the agent reads only that the
  call was declined. The pointer to the desktop driver follows as `turn/steer`. Run free has no shell
  floor (ontic.runtime.floor.run_free_no_floor): the gate allows every
  command and patch, and denies only an unmounted server's tool and a Slack,
  Jira or mcpd-questions write. The
  approval policy stays `untrusted` so the owner's live pick of Ask me still
  reaches the thread.

  Config, `config :ontic, Ontic.Harness.Codex`: `:gate` (default
  `Ontic.Runtime.Gate`), `:usage` (the `Ontic.Usage` implementation) and
  `:utc_offset` (seconds; by default the error's local clock text converts
  through the host's time zone, as Codex printed it).
  """
  @behaviour Ontic.Harness

  require Logger

  alias Ontic.Activity
  alias Ontic.Desktop
  alias Ontic.Mcpd.Keys
  alias Ontic.Harness.Command
  alias Ontic.Harness.History.Codex, as: History
  alias Ontic.Ops.Disk
  alias Ontic.Runtime.{Launch, Profiles, HookPlan}
  alias Ontic.Usage.Prices

  @pinned "0.174.0"

  # Codex offers its plan tool only when asked. Here an unknown setting is passed over, while
  # Codex does not start at all on one after `-c`.
  @plan_tool %{"tools.update_plan.enabled" => true}
  @summary_max 200
  @output_cap 64 * 1024
  @handshake_wait 30_000
  @skills_wait 5_000
  @skill_mention ~r/(?<=\A|\s)(?:\/[A-Za-z0-9_-]+(?::[A-Za-z0-9_-]+)*|\$[A-Za-z_][A-Za-z0-9_:-]*)(?=\s|[.,;:!?)]|\z)/u
  @max_model_pages 20
  @max_inventory_pages 20
  @completed_turns_cap 64
  @login ~r/unauthori[sz]ed|\b401\b|not logged in|authentication required|sign in again/i
  @quota ~r/usage limit|usageLimitExceeded|rate[ _-]?limit|rateLimitExceeded|quota exceeded|too many requests/i
  @context_exhausted ~r/context[_ ]?(?:length|window|limit)s?[_ ]?(?:exceeded|reached|full|exhausted)|exceeds? (?:the )?(?:maximum )?context|maximum context length|prompt is too long|input is too long|too many tokens|contextWindowExceeded/i
  @reset ~r/try again at (?:([A-Z][a-z]{2}) (\d{1,2})(?:st|nd|rd|th)?, (\d{4}) )?(\d{1,2}):(\d{2}) ?([AP]M)/i
  @months ~w(jan feb mar apr may jun jul aug sep oct nov dec)

  # Every mode asks: the gate or the owner answers each request (moduledoc).
  # Codex 0.180.0 reviews its own requests unless the thread names the user.
  @policy %{
    "approvalPolicy" => "untrusted",
    "approvalsReviewer" => "user",
    "sandbox" => "danger-full-access"
  }

  # Where Ontic.Runtime.Gate.Rows keeps the gate's verdict for each tool-use
  # id, under {:check, session_id, tool_use_id}.
  @gate_checks :ontic_gate

  @doc "How long a session waits for Codex's handshake to report `session_started`."
  @impl Ontic.Harness
  @spec handshake_wait_ms() :: pos_integer()
  def handshake_wait_ms, do: @handshake_wait

  @doc "The codex-cli version of the pinned app-server schema."
  @spec pinned_version() :: String.t()
  def pinned_version, do: @pinned

  ## Launch

  @impl Ontic.Harness
  def argv(%Launch{} = launch) do
    plan = launch.codex_mcp_plan || empty_mcp_plan()

    launch.argv ++
      if(launch.native?,
        do: [],
        else: ["-c", "check_for_update_on_startup=false", "-c", "features.apps=false"]
      ) ++
      Enum.flat_map(plan.disabled, &["-c", "mcp_servers.#{toml_key(&1)}.enabled=false"]) ++
      Enum.flat_map(plan.http, &mcpd_overrides(&1, launch.profile))
  end

  defp mcpd_overrides(name, profile) do
    prefix = "mcp_servers.#{toml_key(name)}"
    profile = Keys.profile_header(:codex, profile)

    Enum.flat_map(
      [
        ~s(#{prefix}.url="#{mcpd_url()}/mcp/#{name}"),
        ~s(#{prefix}.http_headers.X-Mcpd-Profile=#{inspect(profile)}),
        ~s(#{prefix}.env_http_headers.X-Mcpd-Ontic-Session="ONTIC_MCPD_SESSION_TOKEN"),
        ~s(#{prefix}.http_headers_helper="echo {}")
      ],
      &["-c", &1]
    )
  end

  @type mcp_plan :: %{disabled: [String.t()], http: [String.t()], notices: [String.t()]}

  @doc "Reads the profile MCP tables once so argv and the handshake use the same settings."
  @spec mcp_plan(Path.t() | nil, [String.t()]) :: mcp_plan()
  def mcp_plan(nil, _mounts), do: empty_mcp_plan()

  def mcp_plan(home, mounts) do
    case Disk.read(Path.join(home, "config.toml"), timeout: 2_000) do
      {:ok, toml} -> plan_from_toml(toml, mounts)
      {:error, _} -> empty_mcp_plan()
    end
  end

  defp empty_mcp_plan, do: %{disabled: [], http: [], notices: []}

  @mcp_table ~r/^\[[ \t]*mcp_servers[ \t]*\.[ \t]*(?:"([^"]+)"|'([^']+)'|([A-Za-z0-9_-]+))[ \t]*([.]|\])/

  defp plan_from_toml(toml, mounts) do
    sections = Regex.split(~r/^[ \t]*(?=\[)/m, toml)
    [root | tables] = sections

    servers =
      Enum.reduce(tables, %{}, fn section, servers ->
        case Regex.run(@mcp_table, section, capture: :all_but_first) do
          [double, single, bare, suffix] ->
            name = Enum.find([double, single, bare], &(&1 != ""))

            stdio? =
              suffix == "]" and
                Regex.match?(~r/^[ \t]*(?:command|"command"|'command')[ \t]*=/m, section)

            Map.update(servers, name, stdio?, &(&1 or stdio?))

          nil ->
            servers
        end
      end)
      |> Map.delete("ontic")
      |> Enum.sort()

    {kept, disabled} = Enum.split_with(servers, fn {name, _stdio?} -> name in mounts end)
    {stdio, http} = Enum.split_with(kept, &elem(&1, 1))
    notices = Enum.map(stdio, fn {name, _} -> stdio_notice(name) end)

    notices =
      if Regex.match?(
           ~r/^[ \t]*(?:mcp_servers|"mcp_servers"|'mcp_servers')[ \t]*=[ \t]*\{/m,
           root
         ) do
        [
          "Codex has MCP servers defined together in its settings. Give each server its own section so Ontic can turn off unmounted servers."
          | notices
        ]
      else
        notices
      end

    %{
      disabled: Enum.map(disabled, &elem(&1, 0)),
      http: Enum.map(http, &elem(&1, 0)),
      notices: notices
    }
  end

  defp stdio_notice(name) do
    command =
      if Profiles.profileless?(), do: "mcp-cutover #{name}", else: "codex-profile sync"

    "#{name} uses a local command. Run #{command} to switch it to mcpd."
  end

  defp toml_key(name) do
    if name =~ ~r/\A[A-Za-z0-9_-]+\z/, do: name, else: inspect(name)
  end

  ## Handshake

  @impl Ontic.Harness
  def handshake(%Launch{} = launch) do
    mounts = launch.mcpd_mounts || []
    plan = launch.codex_mcp_plan || empty_mcp_plan()
    own = launch.own_servers || %{}
    names = Map.get(own, :names, [])
    notices = plan.notices ++ List.wrap(own[:note])

    state = %{
      native?: launch.native?,
      session: launch.session_id,
      profile: launch.profile,
      home: launch.profile_home,
      cwd: launch.cwd,
      model: launch.model,
      effort: launch.effort && to_string(launch.effort),
      service_tier: launch.service_tier,
      access_program: launch.access_program,
      instructions: launch.instructions,
      resume_id: launch.resume_id,
      mode: mode(launch.permission),
      mounts: Enum.uniq(["ontic" | mounts]),
      expected: Enum.uniq(["ontic" | mounts] ++ names),
      own: names,
      local: Map.get(own, :local, []),
      calls: own[:calls],
      launch_notices: Enum.map(notices, &{:notice, %{text: &1, severity: :info}}),
      foreign: [],
      gate: gate(),
      phase: :initializing,
      version: nil,
      thread: nil,
      store: nil,
      next: 1,
      requests: %{},
      steers: MapSet.new(),
      queue: [],
      turn: nil,
      pending: %{},
      items: %{},
      outputs: %{},
      background: %{},
      goal: nil,
      children: %{},
      child_items: %{},
      child_models: %{},
      streamed: MapSet.new(),
      thinking: %{},
      error: nil,
      total: nil,
      child_totals: %{},
      owed: [],
      context: 0,
      # The tokens of the last request, and of a compaction under way before and after.
      used: nil,
      compacted: %{},
      answers: nil,
      tier: nil,
      untold_tier: nil,
      rerouted: nil,
      servers: %{},
      skills: [],
      skills_ready?: false,
      skills_requested_at: nil,
      completed_turns: []
    }

    {line, state} =
      request("initialize", initialize_params(), :initialize, state)

    {[line], state}
  end

  @doc "The params of the `initialize` Ontic sends."
  @spec initialize_params() :: map()
  def initialize_params do
    version = :ontic |> Application.spec(:vsn) |> to_string()

    %{
      "clientInfo" => %{"name" => "ontic", "title" => "Ontic", "version" => version},
      "capabilities" => %{"experimentalApi" => true}
    }
  end

  defp policy(%{native?: true, mode: :ask}) do
    %{
      "approvalPolicy" => "on-request",
      "approvalsReviewer" => "user",
      "sandbox" => "workspace-write"
    }
  end

  defp policy(_), do: @policy

  @doc """
  The params of the `thread/start` a new session sends, or of the
  `thread/resume` a returning one sends (`resume_id`), from the handshake
  state: the cwd, the service tier the thread picked (`serviceTier`, as
  `turn_params/2` sends it too), `approvalPolicy: untrusted`,
  `approvalsReviewer: user` and sandbox `danger-full-access`, with the
  instructions only on a new thread. `daybreakEnabled` saves the thread's
  Daybreak choice at Codex. What a turn runs with is `turn_params/2`'s.
  """
  @spec thread_params(map()) :: map()
  def thread_params(%{resume_id: id} = state) when is_binary(id) do
    %{"threadId" => id, "cwd" => state.cwd, "config" => @plan_tool}
    |> Map.merge(policy(state))
    |> put_present("model", state.model)
    |> put_present("serviceTier", Map.get(state, :service_tier))
  end

  def thread_params(state) do
    %{"cwd" => state.cwd, "config" => @plan_tool}
    |> Map.merge(policy(state))
    |> put_present("model", state.model)
    |> put_present("serviceTier", Map.get(state, :service_tier))
    |> put_present("daybreakEnabled", if(Map.get(state, :access_program), do: true))
    |> put_present("developerInstructions", state.instructions)
  end

  defp put_present(map, _key, value) when value in [nil, ""], do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  defp mode(:run_free), do: :run_free
  defp mode(:gate_answered), do: :gate_answered
  defp mode(_ask), do: :ask

  defp gate do
    Keyword.get(config(), :gate, Ontic.Runtime.Gate)
  end

  ## Lines

  @impl Ontic.Harness
  def handle_line(_, %{native?: true, phase: :failed} = state), do: {[], [], state}

  def handle_line(line, state) do
    {events, replies, state} =
      case Jason.decode(line) do
        {:ok, %{"method" => method, "id" => id} = msg} when is_binary(method) ->
          server_request(method, id, msg["params"] || %{}, state)

        {:ok, %{"method" => method} = msg} when is_binary(method) ->
          notification(method, msg["params"] || %{}, state)

        {:ok, %{"id" => id} = msg} ->
          response(Map.pop(state.requests, id), msg, state)

        _other ->
          {[], [], state}
      end

    maybe_flush_skills_timeout({events, replies, state})
  end

  defp maybe_flush_skills_timeout(
         {events, replies,
          %{phase: :ready, skills_ready?: false, turn: nil, queue: [_ | _]} = state}
       ) do
    if skills_timed_out?(state) do
      {flushed_events, flushed_replies, state} = flush(state)
      {events ++ flushed_events, replies ++ flushed_replies, state}
    else
      {events, replies, state}
    end
  end

  defp maybe_flush_skills_timeout(result), do: result

  ## Responses

  defp response({nil, _requests}, _msg, state), do: {[], [], state}

  defp response({purpose, requests}, msg, state) do
    state = %{state | requests: requests}

    case msg do
      %{"error" => error} -> failed_request(purpose, error, state)
      %{"result" => result} -> answered(purpose, result, state)
      _ when purpose == :skills -> failed_request(:skills, msg, state)
      _ -> {[], [], state}
    end
  end

  defp answered(:initialize, result, %{native?: true} = state) do
    {check, state} = request("account/read", %{"refreshToken" => false}, :account, state)

    {[], [line(%{"method" => "initialized"}), check],
     %{state | version: version(result["userAgent"])}}
  end

  defp answered(:account, result, state) do
    if HookPlan.account(result) == "Signed in" do
      {check, state} = request("hooks/list", %{"cwds" => [state.cwd]}, :hooks, state)
      {[], [check], state}
    else
      failed_request(:account, %{}, state)
    end
  end

  defp answered(:hooks, result, state) do
    trusted? =
      if state.calls,
        do: HookPlan.trusted?(result, state.calls),
        else: HookPlan.trusted?(result)

    if trusted? do
      method = if state.resume_id, do: "thread/resume", else: "thread/start"
      {thread, state} = request(method, thread_params(state), :thread, state)
      {[], [thread], %{state | phase: :thread}}
    else
      failed_request(:hooks, %{}, state)
    end
  end

  defp answered(:initialize, result, %{calls: :mcp} = state) do
    {check, state} = request("hooks/list", %{"cwds" => [state.cwd]}, :hooks, state)

    {[], [line(%{"method" => "initialized"}), check],
     %{state | version: version(result["userAgent"])}}
  end

  defp answered(:initialize, result, state) do
    state = %{state | version: version(result["userAgent"])}
    method = if state.resume_id, do: "thread/resume", else: "thread/start"
    {thread, state} = request(method, thread_params(state), :thread, state)
    {[], [line(%{"method" => "initialized"}), thread], %{state | phase: :thread}}
  end

  defp answered(:thread, result, state) do
    if state.native? and not HookPlan.sandbox?(result, state.cwd, state.mode) do
      failed_request(:hooks, %{}, state)
    else
      thread_started(result, state)
    end
  end

  defp answered(purpose, result, state) when purpose in [:mcp_status, :mcp_refresh, :own_tools],
    do: answered({:inventory, purpose, [], MapSet.new()}, result, state)

  defp answered({:inventory, purpose, pages, seen}, %{"data" => entries} = result, state)
       when is_list(entries) do
    cursor = result["nextCursor"]

    cond do
      state.native? and Enum.any?(entries, &unexpected_server?(&1, state.expected)) ->
        native_failure(state, "Codex reported an external MCP server.")

      is_nil(cursor) ->
        all = Enum.concat(Enum.reverse([entries | pages]))
        answered({:complete, purpose}, all, state)

      is_binary(cursor) and cursor != "" and not MapSet.member?(seen, cursor) and
          length(pages) + 1 < @max_inventory_pages ->
        params = Map.put(mcp_status_params(state), "cursor", cursor)
        next = {:inventory, purpose, [entries | pages], MapSet.put(seen, cursor)}
        {line, state} = request("mcpServerStatus/list", params, next, state)
        {[], [line], state}

      true ->
        failed_request(purpose, %{}, state)
    end
  end

  defp answered({:inventory, purpose, _, _}, _, state), do: failed_request(purpose, %{}, state)

  defp answered({:complete, :mcp_status}, entries, state) do
    loaded = for entry <- entries, loaded?(entry), do: entry["name"]
    foreign = Enum.reject(loaded, &(&1 in state.expected))
    state = %{state | foreign: Enum.uniq(state.foreign ++ foreign)}
    {status, state} = statuses(entries, state)

    started =
      {:session_started,
       %{
         harness_session_id: state.thread,
         model: state.model,
         version: state.version,
         store: state.store,
         mcp: %{servers: loaded, foreign: state.foreign}
       }}

    events = [started, status | state.launch_notices]
    state = %{state | launch_notices: []}

    if "ontic" in loaded and (not state.native? or foreign == []) do
      {flushed_events, replies, state} = flush(%{state | phase: :ready})

      {events ++ Enum.map(foreign, &foreign_notice(&1, state)) ++ flushed_events, replies, state}
    else
      text =
        if state.native? and foreign != [],
          do: "Codex loaded external MCP servers. Ontic stopped before the first prompt.",
          else:
            "Codex did not load Ontic's MCP server (ontic), so the session ended before its first prompt."

      {events ++ [{:notice, %{text: text, severity: :error}}, failure(:error, text)], [],
       %{state | phase: :failed, queue: []}}
    end
  end

  defp answered({:complete, purpose}, entries, state)
       when purpose in [:mcp_refresh, :own_tools] do
    {status, state} = statuses(entries, state)
    {[status], [], state}
  end

  defp answered(:skills, result, state) do
    raw =
      for %{"skills" => skills} <- List.wrap(result["data"]),
          %{"name" => name} = skill <- skills,
          is_binary(name),
          uniq: true,
          do: skill

    state = %{state | skills: Ontic.Commands.catalog(raw).commands, skills_ready?: true}
    {flushed_events, replies, state} = flush(state)
    {[{:commands, %{entries: raw}} | flushed_events], replies, state}
  end

  # model/list pages until no nextCursor (bounded by seen cursors and page cap),
  # then reports the models at once.
  defp answered({:models, acc, seen, page}, result, state) do
    acc = acc ++ List.wrap(result["data"])
    next = result["nextCursor"]

    if is_binary(next) and next != "" and not MapSet.member?(seen, next) and
         page + 1 < @max_model_pages do
      {line, state} = models_request(next, acc, MapSet.put(seen, next), page + 1, state)
      {[], [line], state}
    else
      if is_binary(next) and next != "" do
        Logger.warning(
          "codex model/list pagination stopped early: session=#{state.session} page=#{page + 1} cursor=#{inspect(next)}"
        )
      end

      {[{:models, %{entries: model_entries(acc)}}], [], state}
    end
  end

  # Codex takes the message now and records it when the agent reads it.
  defp answered({:steer, _mid, turn}, %{"turnId" => turn}, state), do: {[], [], state}

  defp answered({:steer, mid, _turn}, _result, state) do
    {events, state} = steered(mid, false, state)
    {events, [], state}
  end

  defp answered(:turn_start, %{"turn" => %{"id" => id}}, %{turn: %{} = turn} = state) do
    turn = %{turn | id: id}

    if turn.cancel do
      {line, state} = interrupt(%{state | turn: turn})
      {[], [line], state}
    else
      {[], [], %{state | turn: turn}}
    end
  end

  defp answered(_purpose, _result, state), do: {[], [], state}

  defp thread_started(result, state) do
    thread = result["thread"] || %{}

    state = %{
      state
      | thread: thread["id"],
        store: thread["path"],
        model: result["model"] || state.model,
        answers: result["model"],
        tier: result["serviceTier"],
        # Codex that answers null runs at the normal tier. One that does not say stays untold.
        untold_tier: if(is_map_key(result, "serviceTier"), do: "standard"),
        phase: :mcp
    }

    {status, state} = first_status(state)
    {skills, state} = skills_request(state)
    {models, state} = models_request(nil, [], MapSet.new(), 0, state)
    {saved, state} = save_daybreak(thread, state)
    {[], status ++ [skills, models] ++ saved, state}
  end

  # A thread Daybreak was turned on or off for since keeps the choice at Codex too.
  defp save_daybreak(thread, state) do
    on? = state.access_program != nil

    if state.resume_id && thread["daybreakEnabled"] == true != on? do
      {line, state} =
        request("thread/metadata/update", daybreak_params(state), :daybreak, state)

      {[line], state}
    else
      {[], state}
    end
  end

  @doc "The params of the `thread/metadata/update` that saves the thread's Daybreak choice."
  @spec daybreak_params(map()) :: map()
  def daybreak_params(state),
    do: %{"threadId" => state.thread, "daybreakEnabled" => state.access_program != nil}

  defp first_status(%{calls: nil} = state) do
    {line, state} =
      request("mcpServerStatus/list", mcp_status_params(state), :mcp_status, state)

    {[line], state}
  end

  # One question for all is answered when the last server is up, and a server of the
  # owner's can hang. So each gets its own, and the session waits for Ontic's alone.
  defp first_status(state) do
    waiting =
      for name <- state.own, into: %{} do
        server = %{name: name, status: :pending, tools: nil, error: nil, foreign?: false}
        {name, Map.merge(server, own_server(name, [], state))}
      end

    {line, state} = status_request("ontic", :mcp_status, %{state | servers: waiting})
    {lines, state} = status_requests(state.expected -- ["ontic"], state)
    {[line | lines], state}
  end

  defp status_requests(names, state),
    do: Enum.map_reduce(names, state, &status_request(&1, :own_tools, &2))

  defp status_request(name, purpose, state) do
    params = Map.put(mcp_status_params(state), "serverName", name)
    request("mcpServerStatus/list", params, purpose, state)
  end

  defp unexpected_server?(%{"runtimeStatus" => "disabled"} = entry, _expected),
    do: loaded?(entry)

  defp unexpected_server?(%{"name" => name}, expected) when is_binary(name),
    do: name not in expected

  defp unexpected_server?(_, _expected), do: true

  # Every text here is Ontic's own, so the log holds nothing Codex sent.
  defp native_failure(state, text) do
    Logger.warning("codex session refused: session=#{state.session} reason=#{inspect(text)}")

    {[{:notice, %{text: text, severity: :error}}, failure(:error, text)], [],
     %{state | phase: :failed, queue: []}}
  end

  defp failed_request({:inventory, purpose, _, _}, error, state),
    do: failed_request(purpose, error, state)

  defp failed_request(:account, _, state),
    do: native_failure(state, "Codex could not confirm the sign-in.")

  defp failed_request(:mcp_refresh, _, %{native?: true} = state),
    do: native_failure(state, "Codex could not verify the MCP servers.")

  # The tools stay unknown, so the gate asks about each.
  defp failed_request(:own_tools, _, state), do: {[], [], state}

  defp failed_request(:hooks, _, state) do
    text =
      if state.calls == :mcp,
        do:
          "Codex did not confirm Ontic's hook, which asks you before one of your MCP servers acts, so the session ended before its first prompt. Switch your MCP servers off for it, or try again.",
        else: "Codex did not verify the Ontic hook and workspace sandbox."

    native_failure(state, text)
  end

  defp failed_request({:steer, mid, _turn}, _error, state) do
    {events, state} = steered(mid, false, state)
    {events, [], state}
  end

  defp failed_request(:turn_start, error, state) do
    {steers, state} = unread_steers(state)
    base = %{state | turn: nil}

    case failure_kind(error) do
      :quota ->
        Logger.warning(
          "codex turn/start failed with quota: session=#{state.session} model=#{inspect(state.model)} error=#{inspect(error)}"
        )

        {steers ++ [quota(error, state)], [], %{base | queue: []}}

      :login_expired ->
        Logger.warning(
          "codex turn/start failed with login_expired: session=#{state.session} error=#{inspect(error)}"
        )

        {steers ++
           [{:turn_failed, %{reason: :login_expired, reset_at: nil, detail: error_text(error)}}],
         [], %{base | queue: []}}

      nil when state.turn != nil and state.turn.cancel != nil ->
        {flushed_events, replies, next} = flush(base)
        {steers ++ [{:turn_done, %{stop: :cancelled}} | flushed_events], replies, next}

      nil ->
        stop = error_stop(error)
        text = "Codex refused the prompt: #{error_text(error)}."

        Logger.warning(
          "codex turn/start refused: session=#{state.session} model=#{inspect(state.model)} stop=#{stop} error=#{inspect(error)}"
        )

        {flushed_events, replies, next} = flush(base)

        {steers ++
           [
             {:notice, %{text: text, severity: :error}},
             {:turn_done, %{stop: stop}} | flushed_events
           ], replies, next}
    end
  end

  defp failed_request(purpose, error, state)
       when purpose in [:initialize, :thread, :mcp_status] do
    what =
      case purpose do
        :initialize ->
          "Codex did not initialize"

        :thread when is_binary(state.resume_id) ->
          "Codex could not resume thread #{state.resume_id}"

        :thread ->
          "Codex could not start a thread"

        :mcp_status ->
          "Codex did not report its MCP servers, so Ontic cannot prove ontic loaded"
      end

    text = "#{what}: #{error_text(error)}."

    {[{:notice, %{text: text, severity: :error}}, failure(:error, text)], [],
     %{state | phase: :failed, queue: []}}
  end

  defp failed_request(:mcp_refresh, error, state) do
    {[{:mcp_status, %{servers: servers(state), error: error_text(error)}}], [], state}
  end

  defp failed_request(:skills, error, state) do
    Logger.warning(
      "codex skills/list failed; proceeding without skills catalog: session=#{state.session} error=#{inspect(error)}"
    )

    {flushed_events, replies, state} = flush(%{state | skills_ready?: true})
    {flushed_events, replies, state}
  end

  defp failed_request(_purpose, _error, state), do: {[], [], state}

  defp skills_request(state) do
    state =
      if state.skills_ready? or state.skills_requested_at != nil,
        do: state,
        else: %{state | skills_requested_at: System.monotonic_time(:millisecond)}

    request("skills/list", skills_params(state), :skills, state)
  end

  # model/list goes under a string id of its own, so the catalog's pages
  # never shift the numbered requests a turn sends.
  defp models_request(cursor, acc, seen, page, state) do
    id = "models-" <> Integer.to_string(page)
    line = line(%{"id" => id, "method" => "model/list", "params" => models_params(cursor)})
    {line, %{state | requests: Map.put(state.requests, id, {:models, acc, seen, page})}}
  end

  @doc "The params of the `model/list` Ontic sends: visible models, from `cursor` on."
  @spec models_params(String.t() | nil) :: map()
  def models_params(nil), do: %{"includeHidden" => false}
  def models_params(cursor), do: %{"includeHidden" => false, "cursor" => cursor}

  @doc """
  The catalog entries of `model/list`'s data (ontic.harness.codex.req.models_catalog):
  each model's `model` as its id (not `id`), labeled by
  `Ontic.Harness.Models.label/1` as every surface reads it ("GPT-6.2 Sol"),
  the `reasoningEffort` of each `supportedReasoningEfforts` entry, its
  `defaultReasoningEffort`, its `serviceTiers` as `%{id, name}` tiers and
  its `defaultServiceTier`, and the program Daybreak asks for where
  `availableAccessPrograms` says it is available. The catalog lists the default model first
  and folds versioned models strictly older than that default.
  """
  @spec model_entries(list()) :: [Ontic.Harness.Models.entry()]
  def model_entries(data) do
    models =
      data
      |> Enum.filter(&(is_map(&1) and is_binary(&1["model"])))
      |> Enum.sort_by(&(&1["isDefault"] != true))

    default_version =
      case models do
        [%{"isDefault" => true, "model" => id} | _] -> model_version(id)
        _ -> Enum.find_value(models, &model_version(&1["model"]))
      end

    Enum.map(models, fn model ->
      version = model_version(model["model"])

      Ontic.Harness.Models.Catalog.entry(%{
        id: model["model"],
        # One labeler for every surface: "GPT-6.2 Sol", never the display
        # name's "GPT-6.2-Sol" beside it.
        label: Ontic.Harness.Models.label(model["model"]),
        efforts:
          for(%{"reasoningEffort" => e} <- List.wrap(model["supportedReasoningEfforts"]), do: e),
        default_effort: model["defaultReasoningEffort"],
        tiers:
          for(
            %{"id" => id, "name" => name} <- List.wrap(model["serviceTiers"]),
            id != model["defaultServiceTier"],
            do: %{id: id, name: name}
          ),
        default_tier: model["defaultServiceTier"],
        daybreak: daybreak(model["availableAccessPrograms"]),
        older?:
          model["isDefault"] != true and version != nil and default_version != nil and
            version < default_version,
        hidden?: model["hidden"] == true
      })
    end)
  end

  # A login granted daybreakRed has daybreakBlue too, and takes the wider one.
  defp daybreak(%{"daybreakAvailability" => "available", "cyber" => programs})
       when is_list(programs),
       do: Enum.find(~w(daybreakRed daybreakBlue), &(&1 in programs))

  defp daybreak(_none), do: nil

  @doc ~s(The version in a model's id, which orders models by age: {6, 3} for "gpt-6.3-astra", nil without one.)
  @spec model_version(String.t()) :: {non_neg_integer(), non_neg_integer()} | nil
  def model_version(id) do
    case Regex.run(~r/\Agpt-(\d+)(?:\.(\d+))?(?:-|\z)/, id, capture: :all_but_first) do
      [major, minor] -> {String.to_integer(major), String.to_integer(minor)}
      [major] -> {String.to_integer(major), 0}
      nil -> nil
    end
  end

  @doc "The params of the `mcpServerStatus/list` Ontic sends for the session's thread."
  @spec mcp_status_params(map()) :: map()
  def mcp_status_params(state), do: %{"threadId" => state.thread}

  @doc "The params of the `skills/list` Ontic sends for the session's cwd."
  @spec skills_params(map()) :: map()
  def skills_params(state), do: %{"cwds" => [state.cwd]}

  # Every server the definition mounts or Codex loaded, as Codex reports it.
  # Servers Ontic turned off for the session stay out.
  defp statuses(entries, state) do
    known =
      for %{"name" => name} = entry <- entries,
          is_binary(name),
          name in state.expected or loaded?(entry),
          into: %{},
          do: {name, server(entry, state)}

    # An own session is told about one server at a time.
    known = if state.calls, do: Map.merge(state.servers, known), else: known
    state = %{state | servers: known}
    {{:mcp_status, %{servers: servers(state)}}, state}
  end

  defp server(entry, state) do
    %{
      name: entry["name"],
      status: runtime_status(entry["runtimeStatus"], entry["toolsError"]),
      tools: map_size(entry["tools"] || %{}),
      error: entry["toolsError"],
      foreign?: entry["name"] not in state.expected
    }
    |> Map.merge(own_server(entry["name"], reads(entry["tools"]), state))
  end

  defp own_server(name, reads, state),
    do:
      if(name in state.own,
        do: %{own?: true, reads: reads, source: source(name, state)},
        else: %{}
      )

  # Codex names no origin in its reports. `Ontic.OwnServers.Codex` read it at the start.
  defp source(name, state), do: if(name in state.local, do: "user")

  # The tools their server marks as reading and not as destructive, by the name Codex
  # gives a call. Two tools can share one, and then both must read.
  defp reads(tools) when is_map(tools) do
    tools
    |> Enum.group_by(fn {name, _tool} -> Ontic.OwnServers.Codex.called(name) end, &elem(&1, 1))
    |> Enum.filter(fn {_name, all} -> Enum.all?(all, &reads?/1) end)
    |> Enum.map(&elem(&1, 0))
  end

  defp reads(_none), do: []

  defp reads?(%{"annotations" => %{"readOnlyHint" => true} = hint}),
    do: Map.get(hint, "destructiveHint") in [nil, false]

  defp reads?(_unmarked), do: false

  defp runtime_status("connected", _error), do: :connected
  defp runtime_status("authenticationRequired", _error), do: :needs_auth
  defp runtime_status(failed, _error) when failed in ["failed", "cancelled"], do: :failed
  defp runtime_status("disabled", _error), do: :disabled
  defp runtime_status(_starting, error) when is_binary(error), do: :failed
  defp runtime_status(_starting, _error), do: :pending

  defp startup_status("ready", _reason), do: :connected
  defp startup_status("starting", _reason), do: :pending
  defp startup_status(_failed, "reauthenticationRequired"), do: :needs_auth
  defp startup_status(_failed_or_cancelled, _reason), do: :failed

  defp servers(state),
    do: state.servers |> Map.values() |> Enum.sort_by(&{&1.name != "ontic", &1.name})

  defp failure(reason, detail),
    do: {:turn_failed, %{reason: reason, reset_at: nil, detail: detail}}

  # "ontic/0.173.0 (Mac OS 27.3.0; arm64) ...": the originator, then Codex's version.
  defp version(agent) when is_binary(agent) do
    case Regex.run(~r{\A[^/\s]+/(\d+\.\d+\.\d+[^\s]*)}, agent) do
      [_, version] -> version
      _ -> nil
    end
  end

  defp version(_agent), do: nil

  # A server Codex started for the thread: connected or starting, or one that
  # reported itself or its tools. A disabled server lists with none of these.
  defp loaded?(entry) do
    entry["runtimeStatus"] in ["connected", "starting", "authenticationRequired"] or
      entry["serverInfo"] != nil or map_size(entry["tools"] || %{}) > 0
  end

  # With the owner's own servers on, the gate holds what it does not know.
  defp foreign_notice(server, state) do
    what =
      if state.calls,
        do: "Ontic asks you before each of its tools.",
        else: "Its tools are denied."

    {:notice,
     %{
       text: "#{server} loaded though this agent does not mount it. #{what}",
       severity: :info
     }}
  end

  defp error_text(%{"message" => message}) when is_binary(message), do: message
  defp error_text(error), do: Ontic.Reason.wordless(error, "Codex")

  ## Notifications

  defp notification(
         method,
         %{"item" => %{"type" => "mcpToolCall"} = item},
         %{native?: true, expected: expected} = state
       )
       when method in ["item/started", "item/completed"] do
    server = Map.get(item, "server")

    if is_binary(server) and server in expected do
      result =
        if method == "item/started",
          do: item_started(item, state),
          else: item_completed(item, state)

      spawned(result, item)
    else
      native_failure(state, "Codex reported an external MCP tool call.")
    end
  end

  defp notification(
         "mcpServer/startupStatus/updated",
         %{"name" => name} = params,
         %{native?: true, expected: expected} = state
       ) do
    if is_binary(name) and name in expected do
      if state.phase == :ready or state.calls != nil,
        do: mcp_server_status_updated(name, params, state),
        else: {[], [], state}
    else
      native_failure(state, "Codex started an external MCP server.")
    end
  end

  defp notification(method, %{"threadId" => thread} = params, %{thread: own} = state)
       when is_binary(own) and is_binary(thread) and thread != own and
              method != "serverRequest/resolved",
       do: child(method, thread, params, state)

  defp notification(
         "turn/started",
         %{"turn" => %{"id" => id}},
         %{turn: %{id: nil} = turn} = state
       ),
       do: {[], [], %{state | turn: %{turn | id: id}}}

  # Codex goes on with its goal in turns that no prompt of Ontic's asked for
  # (probe own_goal).
  defp notification(
         "turn/started",
         %{"turn" => %{"id" => id}},
         %{turn: nil, phase: :ready} = state
       )
       when is_binary(id) do
    if id in state.completed_turns do
      {[], [], state}
    else
      state = %{state | turn: %{id: id, seq: nil, cancel: nil}}
      {goal, state} = goal_round(state)
      {[{:turn_started, %{by: :agent}} | goal], [], state}
    end
  end

  defp notification("thread/goal/updated", %{"goal" => %{} = goal}, state),
    do: goal(goal, state)

  defp notification("thread/goal/cleared", _params, state), do: goal(%{}, state)

  defp notification(
         "item/commandExecution/outputDelta",
         %{"itemId" => id, "delta" => text},
         state
       )
       when is_binary(id) and is_binary(text) do
    cond do
      Map.has_key?(state.background, id) ->
        {[{:job_output, %{job_id: id, text: text}}], [], state}

      Map.has_key?(state.items, id) ->
        # Kept while the command may still outlive its turn.
        tail = tail(Map.get(state.outputs, id, "") <> text)
        {[], [], put_in(state.outputs[id], tail)}

      true ->
        {[], [], state}
    end
  end

  defp notification("item/reasoning/summaryTextDelta", %{"turnId" => id}, state)
       when state.turn == nil or state.turn.id != id,
       do: {[], [], state}

  defp notification(method, %{"turnId" => id, "item" => %{"type" => "reasoning"}}, state)
       when method in ["item/started", "item/completed"] and
              (state.turn == nil or state.turn.id != id),
       do: {[], [], state}

  defp notification("item/reasoning/summaryTextDelta", %{"itemId" => id, "delta" => text}, state)
       when is_binary(id) and is_binary(text) and text != "" do
    state = %{state | thinking: Map.put(state.thinking, id, :streamed)}
    {[{:thinking_delta, %{message_id: id, text: text}}], [], state}
  end

  defp notification("item/agentMessage/delta", %{"itemId" => id, "delta" => text}, state) do
    state = %{state | streamed: MapSet.put(state.streamed, id)}
    {[{:text_delta, %{message_id: id, text: text}}], [], state}
  end

  defp notification("item/started", %{"item" => item}, state),
    do: item |> item_started(state) |> spawned(item)

  defp notification("item/completed", %{"item" => item}, state),
    do: item |> item_completed(state) |> spawned(item)

  defp notification(
         "thread/settings/updated",
         %{"threadSettings" => %{"model" => model} = settings},
         state
       )
       when is_binary(model) do
    {[], [], %{state | answers: model, tier: Map.get(settings, "serviceTier", state.tier)}}
  end

  # The plan tool runs inside Codex's code mode, so this is its only trace. One of a turn
  # that is over changes nothing.
  defp notification(
         "turn/plan/updated",
         %{"threadId" => thread, "turnId" => id} = params,
         %{thread: thread, turn: %{id: id}} = state
       )
       when is_binary(id) do
    case Activity.plan_steps(params) do
      nil -> {[], [], state}
      steps -> {[{:plan, %{steps: steps}}], [], state}
    end
  end

  # Codex hands one turn to another model.
  defp notification("model/rerouted", %{"turnId" => id, "toModel" => model}, state),
    do: {[], [], %{state | rerouted: {id, model}}}

  defp notification("thread/tokenUsage/updated", %{"tokenUsage" => usage}, state),
    do: usage(usage, state)

  defp notification("error", %{"error" => error, "willRetry" => false}, state),
    do: {[], [], %{state | error: error}}

  defp notification("turn/completed", %{"turn" => turn}, %{turn: %{id: current}} = state) do
    incoming = turn["id"]

    cond do
      is_binary(current) and incoming != current ->
        {[], [], state}

      is_nil(current) and is_binary(incoming) and
          (incoming in state.completed_turns or pending_turn_start?(state.requests)) ->
        {[], [], state}

      true ->
        turn_completed(turn, state)
    end
  end

  defp notification(
         "mcpServer/startupStatus/updated",
         %{"name" => name} = params,
         %{phase: :ready} = state
       )
       when is_binary(name),
       do: mcp_server_status_updated(name, params, state)

  defp notification("skills/changed", _params, %{phase: :ready} = state) do
    {line, state} = skills_request(state)
    {[], [line], state}
  end

  # Codex resolved a request the owner had not answered (its turn ended).
  defp notification("serverRequest/resolved", %{"requestId" => id}, state) do
    case Map.pop(state.pending, id) do
      {nil, _pending} ->
        {[], [], state}

      {_call, pending} ->
        event = {:approval_resolved, %{request_id: id, decision: :deny, by: :harness}}
        {[event], [], %{state | pending: pending}}
    end
  end

  defp notification(_method, _params, state), do: {[], [], state}

  defp mcp_server_status_updated(name, %{"status" => status} = params, state) do
    {foreign, state} =
      if status in ["starting", "ready"] and name not in state.expected and
           name not in state.foreign do
        foreign = state.foreign ++ [name]

        {[{:foreign_servers, %{servers: foreign}}, foreign_notice(name, state)],
         %{state | foreign: foreign}}
      else
        {[], state}
      end

    server =
      state.servers
      |> Map.get_lazy(name, fn ->
        Map.merge(
          %{name: name, tools: nil, foreign?: name not in state.expected},
          own_server(name, [], state)
        )
      end)
      |> Map.merge(%{
        status: startup_status(status, params["failureReason"]),
        error: params["error"]
      })
      |> forget_reads(status)

    state = %{state | servers: Map.put(state.servers, name, server)}
    {ask, state} = own_tools(name, status, state)
    {foreign ++ [{:mcp_status, %{servers: servers(state)}}], ask, state}
  end

  defp mcp_server_status_updated(_name, _params, state), do: {[], [], state}

  # What a server said about its tools counts while it is connected.
  defp forget_reads(%{own?: true} = server, status) when status != "ready",
    do: %{server | reads: [], tools: nil}

  defp forget_reads(server, _status), do: server

  # Only its tool list says which tools of an own server read.
  defp own_tools(name, "ready", %{phase: :ready} = state) do
    if name in state.own, do: status_requests([name], state), else: {[], state}
  end

  defp own_tools(_name, _status, state), do: {[], state}

  ## Subagent threads

  defp child("turn/started", thread, _params, state), do: work_live(thread, %{}, state)

  defp child("turn/completed", thread, %{"turn" => turn}, state) do
    duration = if is_integer(turn["durationMs"]), do: turn["durationMs"]
    work_over(thread, work_status(turn["status"]), duration, state)
  end

  defp child(
         "thread/tokenUsage/updated",
         thread,
         %{"tokenUsage" => %{"total" => total} = usage},
         state
       ) do
    state = child_spent(thread, usage, state)

    case state.children[thread] do
      %{live?: true} = known ->
        tokens = tokens(total, "totalTokens")
        state = put_child(state, thread, %{known | tokens: tokens})
        {[{:work_updated, %{work_id: thread, tokens: tokens}}], [], state}

      _ ->
        {[], [], state}
    end
  end

  # A subagent's items stay out of the thread; they are kept, by thread, only
  # for its own approval requests. A tool call counts toward its work.
  defp child("item/started", thread, %{"item" => %{"id" => id} = item}, state) do
    items = state.child_items |> Map.get(thread, %{}) |> Map.put(id, item)
    state = %{state | child_items: Map.put(state.child_items, thread, items)}

    with %{live?: true} = known <- state.children[thread],
         type when type != "collabAgentToolCall" <- item["type"],
         %{name: action} <- tool(type, item) do
      known = %{known | tool_uses: known.tool_uses + 1}
      update = %{work_id: thread, tool_uses: known.tool_uses, last_action: action}
      {[{:work_updated, update}], [], put_child(state, thread, known)}
    else
      _ -> {[], [], state}
    end
  end

  defp child("item/completed", thread, %{"item" => %{"id" => id} = item}, state) do
    items = state.child_items |> Map.get(thread, %{}) |> Map.delete(id)
    state = %{state | child_items: Map.put(state.child_items, thread, items)}
    {[], [], child_summary(thread, item, state)}
  end

  defp child(_method, _thread, _params, state), do: {[], [], state}

  # The session's thread starts or re-tasks a subagent. Its own turn's end
  # ends the work, with that turn's status.
  defp activity(%{"agentThreadId" => thread, "kind" => kind} = item, state)
       when is_binary(thread) and kind in ["started", "interacted"] do
    name = if is_binary(item["agentPath"]), do: Path.basename(item["agentPath"])
    work_live(thread, %{name: name, call_id: item["id"]}, state)
  end

  defp activity(_item, state), do: {[], [], state}

  # A spawn call names the model and effort its subagent runs on
  # (ontic.harness.codex.req.subagent_model), keyed by the child thread it
  # started: a live subagent takes them now, one not started yet at its
  # start.
  defp spawned({events, lines, state}, %{"type" => "collabAgentToolCall"} = item) do
    picked = present(%{model: text(item["model"]), effort: text(item["reasoningEffort"])})

    threads =
      for thread <- List.wrap(item["receiverThreadIds"]),
          is_binary(thread),
          picked != %{},
          Map.get(state.child_models, thread) != picked,
          do: thread

    state = %{
      state
      | child_models: Enum.reduce(threads, state.child_models, &Map.put(&2, &1, picked))
    }

    updates =
      for thread <- threads,
          match?(%{live?: true}, state.children[thread]),
          do: {:work_updated, Map.put(picked, :work_id, thread)}

    {events ++ updates, lines, state}
  end

  defp spawned(result, _item), do: result

  defp text(value) when is_binary(value) and value != "", do: value
  defp text(_value), do: nil

  defp work_live(thread, info, state) do
    case state.children[thread] do
      %{live?: true} ->
        {[], [], state}

      known ->
        name = info[:name] || (known && known.name)

        event =
          {:work_started,
           %{work_id: thread, name: name, call_id: info[:call_id]}
           |> Map.merge(Map.get(state.child_models, thread, %{}))
           |> present()}

        child = %{live?: true, name: name, tool_uses: 0, tokens: nil, summary: nil, final?: false}
        {[event], [], put_child(state, thread, child)}
    end
  end

  # The subagent's last message is its summary; a final answer beats the
  # commentary before or after it.
  defp child_summary(thread, %{"type" => "agentMessage", "text" => text} = item, state)
       when is_binary(text) and text != "" do
    final? = item["phase"] == "final_answer"

    case state.children[thread] do
      %{live?: true, final?: false} = known ->
        put_child(state, thread, %{known | summary: clip(text), final?: final?})

      %{live?: true} = known when final? ->
        put_child(state, thread, %{known | summary: clip(text)})

      _ ->
        state
    end
  end

  defp child_summary(_thread, _item, state), do: state

  # An interrupted turn leaves its open items with no item/completed (probe
  # cx2), so the subagent's turn end forgets them all.
  defp work_over(thread, status, duration, state) do
    state = %{state | child_items: Map.delete(state.child_items, thread)}

    case state.children[thread] do
      %{live?: true} = known ->
        done =
          present(%{
            work_id: thread,
            status: status,
            summary: known.summary,
            tokens: known.tokens,
            tool_uses: if(known.tool_uses > 0, do: known.tool_uses),
            duration_ms: duration
          })

        {[{:work_done, done}], [], put_child(state, thread, %{known | live?: false})}

      _ ->
        {[], [], state}
    end
  end

  defp put_child(state, thread, child),
    do: %{state | children: Map.put(state.children, thread, child)}

  defp work_status("failed"), do: :failed
  defp work_status("interrupted"), do: :stopped
  defp work_status(_completed), do: :completed

  # The thread a request came from, when it is a subagent's.
  defp work_id(%{"threadId" => thread}, %{thread: own}) when is_binary(thread) and thread != own,
    do: thread

  defp work_id(_params, _state), do: nil

  defp present(map), do: Map.reject(map, fn {_key, value} -> is_nil(value) end)

  defp with_work(info, nil), do: info
  defp with_work(info, work_id), do: Map.put(info, :work_id, work_id)

  ## Items

  defp item_started(%{"type" => "subAgentActivity"} = item, state), do: activity(item, state)

  defp item_started(%{"type" => "userMessage", "clientId" => mid}, state) do
    {events, state} = steered(mid, true, state)
    {events, [], state}
  end

  defp item_started(%{"id" => id, "type" => "reasoning"}, state) do
    state = %{state | thinking: Map.put(state.thinking, id, :started)}
    {[{:thinking, %{message_id: id, on: true}}], [], state}
  end

  defp item_started(%{"id" => id, "type" => type} = item, state) do
    case tool(type, item) do
      nil ->
        {[], [], state}

      started ->
        started = Map.put(started, :input, raw_input(type, item))
        {[{:tool_started, started}], [], %{state | items: Map.put(state.items, id, item)}}
    end
  end

  defp item_started(_item, state), do: {[], [], state}

  defp item_completed(%{"type" => "subAgentActivity"} = item, state), do: activity(item, state)

  # Codex compacted the thread's context; it keeps no summary to read, and its sizes came in the
  # usage before
  # (ontic.harness.codex.req.compaction).
  defp item_completed(%{"id" => id, "type" => "contextCompaction"}, state),
    do:
      {[
         {:compacted, Map.merge(state.compacted, %{message_id: id, conversation: state.thread})}
       ], [], %{state | compacted: %{}}}

  defp item_completed(%{"id" => id, "type" => "agentMessage"} = item, state) do
    text =
      if MapSet.member?(state.streamed, id) or item["text"] in [nil, ""],
        do: [],
        else: [{:text_delta, %{message_id: id, text: item["text"]}}]

    state = %{state | streamed: MapSet.delete(state.streamed, id)}
    {text ++ [{:message_done, %{message_id: id, role: :assistant}}], [], state}
  end

  defp item_completed(%{"id" => id, "type" => "reasoning"} = item, state) do
    {stage, thinking} = Map.pop(state.thinking, id)

    # Only summaries are displayable. Never read raw reasoning content.
    summary =
      for text <- List.wrap(item["summary"]),
          stage != :streamed,
          is_binary(text),
          text != "",
          do: text

    delta =
      if summary == [],
        do: [],
        else: [{:thinking_delta, %{message_id: id, text: Enum.join(summary, "\n\n")}}]

    stop =
      if stage != nil or delta != [], do: [{:thinking, %{message_id: id, on: false}}], else: []

    {delta ++ stop, [], %{state | thinking: thinking}}
  end

  # A command that outlived its turn ends: its call was told then.
  defp item_completed(%{"id" => id} = item, state) when is_map_key(state.background, id) do
    done =
      present(%{
        job_id: id,
        status: item_status(item),
        summary: exit_words(item["exitCode"]),
        duration_ms: item["durationMs"],
        output: item["aggregatedOutput"]
      })

    {[{:job_done, done}], [], %{state | background: Map.delete(state.background, id)}}
  end

  defp item_completed(%{"id" => id, "type" => type} = item, state) do
    state = %{state | outputs: Map.delete(state.outputs, id)}

    case tool(type, item) do
      nil ->
        {[], [], state}

      started ->
        # An item that completes with no start (a declined call) starts here.
        started = Map.put(started, :input, raw_input(type, item))
        start = if Map.has_key?(state.items, id), do: [], else: [{:tool_started, started}]
        {output, truncated?} = raw_output(type, item)

        info = %{
          call_id: id,
          status: item_status(item),
          summary: result(type, item),
          output: output,
          truncated?: truncated?,
          declined: item["status"] == "declined"
        }

        updated = {:tool_updated, Ontic.Attachments.with_sources(info, image_sources(type, item))}
        {start ++ [updated], [], %{state | items: Map.delete(state.items, id)}}
    end
  end

  defp item_completed(_item, state), do: {[], [], state}

  # The tool_started of an item that is a tool call, or nil.
  defp tool("commandExecution", item) do
    %{call_id: item["id"], name: "Bash", kind: :shell, summary: clip(command_text(item))}
  end

  defp tool("fileChange", item) do
    paths = for %{"path" => path} <- List.wrap(item["changes"]), do: path

    started = %{
      call_id: item["id"],
      name: "apply_patch",
      kind: :edit,
      summary: clip(Enum.join(paths, " "))
    }

    case paths do
      ["/" <> _ = path | _] -> Map.put(started, :path, path)
      _ -> started
    end
  end

  defp tool("mcpToolCall", item) do
    %{
      call_id: item["id"],
      name: "mcp__#{item["server"]}__#{item["tool"]}",
      kind: :mcp,
      summary: summary(item["arguments"])
    }
  end

  defp tool("webSearch", item),
    do: %{call_id: item["id"], name: "web_search", kind: :web, summary: clip(item["query"] || "")}

  defp tool("dynamicToolCall", item),
    do: %{
      call_id: item["id"],
      name: item["tool"] || "tool",
      kind: :tool,
      summary: summary(item["arguments"])
    }

  defp tool("imageView", item),
    do: %{call_id: item["id"], name: "view_image", kind: :read, summary: clip(item["path"] || "")}

  # Codex's own image tool: the image it saved shows inline once.
  defp tool("imageGeneration", item),
    do: %{
      call_id: item["id"],
      name: "image_generation",
      kind: :tool,
      summary: clip(item["revisedPrompt"] || "")
    }

  # Codex's own timer: it pauses inside the turn.
  defp tool("sleep", item),
    do: %{call_id: item["id"], name: "sleep", kind: :tool, summary: ""}

  defp tool("collabAgentToolCall", item),
    do: %{call_id: item["id"], name: item["tool"] || "agent", kind: :agent, summary: ""}

  defp tool(_type, _item), do: nil

  # What the session reads a call's words from and keeps for its detail:
  # the input as Codex gave it, and the output whole, up to 64 KB.
  defp raw_input("commandExecution", item),
    do: %{"command" => command_text(item), "commandActions" => item["commandActions"]}

  defp raw_input("fileChange", item), do: %{"changes" => item["changes"]}
  defp raw_input("sleep", item), do: %{"duration_ms" => item["durationMs"]}
  defp raw_input("webSearch", item), do: %{"query" => item["query"]}
  defp raw_input("imageView", item), do: %{"path" => item["path"]}
  defp raw_input("imageGeneration", item), do: %{"prompt" => item["revisedPrompt"]}
  defp raw_input(_type, %{"arguments" => %{} = args}), do: args
  defp raw_input(_type, _item), do: %{}

  defp image_sources("imageView", %{"path" => path}) when is_binary(path), do: [{:path, path}]

  defp image_sources("mcpToolCall", %{"result" => %{"content" => blocks}} = item) do
    if Ontic.Attachments.inline_images?(item["tool"]),
      do: Ontic.Attachments.image_sources(blocks),
      else: []
  end

  defp image_sources("imageGeneration", item), do: generated_image(item)

  defp image_sources(_type, _item), do: []

  @doc """
  The image a finished `imageGeneration` item made: its `savedPath`, else
  its inline base64 `result`, else none. The rollout's snake_case keys read
  the same.
  """
  @spec generated_image(map()) :: [{:path, Path.t()} | {:base64, String.t()}]
  def generated_image(item) do
    case {item["savedPath"] || item["saved_path"], item["result"]} do
      {"/" <> _ = path, _result} -> [{:path, path}]
      {_none, result} when is_binary(result) and result != "" -> [{:base64, result}]
      _ -> []
    end
  end

  defp raw_output("commandExecution", item), do: cap_output(item["aggregatedOutput"])

  defp raw_output("mcpToolCall", %{"error" => %{"message" => message}}) when is_binary(message),
    do: cap_output(message)

  defp raw_output("mcpToolCall", %{"result" => %{"content" => content}}) when is_list(content),
    do: content |> Enum.map_join("\n", &(&1["text"] || "")) |> cap_output()

  defp raw_output(_type, _item), do: {"", false}

  # {text, whether it was cut}.
  defp cap_output(text) when is_binary(text) and byte_size(text) > @output_cap,
    do: {String.replace_invalid(binary_part(text, 0, @output_cap), ""), true}

  defp cap_output(text) when is_binary(text), do: {text, false}
  defp cap_output(_text), do: {"", false}

  defp item_status(item) do
    cond do
      item["status"] in ["failed", "declined"] -> :failed
      is_integer(item["exitCode"]) and item["exitCode"] != 0 -> :failed
      item["error"] not in [nil, ""] -> :failed
      true -> :completed
    end
  end

  defp result("commandExecution", item) do
    case {item["aggregatedOutput"], item["exitCode"]} do
      {out, _code} when is_binary(out) and out != "" -> clip(out)
      {_out, code} when is_integer(code) -> "exit #{code}"
      _ -> item["status"] || ""
    end
  end

  defp result("mcpToolCall", %{"error" => %{"message" => message}}) when is_binary(message),
    do: clip(message)

  defp result("mcpToolCall", %{"result" => %{"content" => content}}) when is_list(content),
    do: content |> Enum.map_join(" ", &(&1["text"] || "")) |> clip()

  defp result(_type, item), do: item["status"] || ""

  # The shell command a commandExecution runs, out of Codex's login-shell
  # wrapper (/bin/zsh -lc '...') when it carries one.
  defp command_text(%{"commandActions" => [%{"command" => command}]}) when is_binary(command),
    do: command

  defp command_text(%{"command" => command}) when is_binary(command), do: unwrap(command)
  defp command_text(%{"command" => [_ | _] = argv}), do: unwrap(Enum.join(argv, " "))
  defp command_text(_item), do: ""

  defp unwrap(command) do
    case Regex.run(~r/\A(?:\S*\/)?(?:ba|z)?sh -l?c '(.*)'\z/s, command) do
      [_, inner] -> String.replace(inner, "'\\''", "'")
      _ -> command
    end
  end

  ## Usage

  # Codex reports thread totals and the last model call's share. The core
  # adds a turn's usage events, so each carries what changed since the
  # previous update: their sum is the turn's tokens, never an earlier turn's,
  # and the turn's last context size. The first update a process sees starts
  # from the total before its last call, which a resumed thread needs.
  defp usage(%{"total" => total} = usage, state) do
    last = usage["last"] || %{}
    context = tokens(last, "inputTokens") + tokens(last, "outputTokens")
    {owed, state} = owed(state)
    model = answered_by(state) || state.model

    own =
      usage
      |> spent(state.total)
      |> Map.merge(%{
        model: model,
        model_confirmed: answered_by(state) != nil,
        service_tier: state.tier || state.untold_tier,
        band: band(model, last)
      })

    event =
      {:usage,
       [own | owed]
       |> in_all()
       |> Map.merge(%{
         context_used: context - state.context,
         cost_usd: nil,
         model: model,
         model_confirmed: answered_by(state) != nil,
         service_tier: state.tier,
         binary_version: state.version
       })}

    {fill, state} = fill(usage, state)
    {[event, {:fill, fill}], [], %{state | total: total, context: context}}
  end

  defp usage(_usage, state), do: {[], [], state}

  # How full the context is after the last request. A compaction tells its new size before it is
  # done: the update names a total and no request.
  defp fill(%{"last" => %{} = last} = usage, state) do
    input = tokens(last, "inputTokens")
    cached = tokens(last, "cachedInputTokens")
    output = tokens(last, "outputTokens")
    left = tokens(last, "totalTokens")

    {fill, state} =
      cond do
        input + output > 0 ->
          used = input + output
          fill = %{used: used, input: input - cached, cached: cached, output: output}
          {fill, %{state | used: used, compacted: %{}}}

        left > 0 ->
          sizes = Map.reject(%{pre_tokens: state.used, post_tokens: left}, &(elem(&1, 1) == nil))
          {%{used: left, input: nil, cached: nil, output: nil}, %{state | compacted: sizes}}

        true ->
          {%{}, state}
      end

    {Map.merge(fill, window(usage)), state}
  end

  defp fill(usage, state), do: {window(usage), state}

  defp window(%{"modelContextWindow" => window}) when is_integer(window) and window > 0,
    do: %{window: window}

  defp window(_usage), do: %{}

  defp spent(%{"total" => total} = usage, before) do
    before = before || subtract(total, usage["last"] || %{})

    %{
      input: uncached(total) - uncached(before),
      cache_read: tokens(total, "cachedInputTokens") - tokens(before, "cachedInputTokens"),
      cache_write:
        tokens(total, "cacheWriteInputTokens") - tokens(before, "cacheWriteInputTokens"),
      output: tokens(total, "outputTokens") - tokens(before, "outputTokens"),
      thinking: tokens(total, "reasoningOutputTokens") - tokens(before, "reasoningOutputTokens")
    }
  end

  @counts [:input, :cache_read, :cache_write, :output, :thinking]

  defp in_all(parts) do
    sums = Map.new(@counts, fn key -> {key, parts |> Enum.map(& &1[key]) |> Enum.sum()} end)
    Map.put(sums, :parts, parts)
  end

  # The last call was one request. Its length says at which rate all its tokens count.
  defp band(model, last), do: Prices.band(model, tokens(last, "inputTokens"))

  # A subagent's tokens wait here for the session's own next usage, so they never
  # count as a sign of life of its turn. A thread first seen between turns is an
  # earlier one that Codex repeats, counted when it ran.
  defp child_spent(thread, %{"total" => total} = usage, state) do
    before = state.child_totals[thread]
    state = %{state | child_totals: Map.put(state.child_totals, thread, total)}

    if before == nil and state.turn == nil,
      do: state,
      else: %{state | owed: state.owed ++ [child_part(thread, usage, before, state)]}
  end

  # A spawn says which model its subagent runs on. Codex names no tier for it, so the part
  # names none either.
  defp child_part(thread, usage, before, state) do
    model = get_in(state.child_models, [thread, :model])

    usage
    |> spent(before)
    |> Map.merge(%{
      model: model,
      model_confirmed: model != nil,
      band: band(model, usage["last"] || %{})
    })
  end

  # Only a running turn can take them. One that outlived its turn counts in the next.
  defp owed(%{turn: nil} = state), do: {[], state}
  defp owed(state), do: {state.owed, %{state | owed: []}}

  defp owed_usage([]), do: []
  defp owed_usage(owed), do: [{:usage, in_all(owed)}]

  # The model Codex itself named for the running turn, or nil.
  defp answered_by(%{turn: %{id: id}, rerouted: {id, model}}), do: model
  defp answered_by(state), do: state.answers

  # Codex counts cached input inside inputTokens; Ontic's input key is the
  # uncached part, as Claude reports it, so input plus cache_read is the
  # whole input for every harness.
  #
  # OpenAI bills each input token as uncached, cached or written to the cache, so what was
  # written is no part of the uncached input either.
  defp uncached(usage) do
    tokens(usage, "inputTokens") - tokens(usage, "cachedInputTokens") -
      tokens(usage, "cacheWriteInputTokens")
  end

  defp subtract(total, last) do
    keys =
      ~w(inputTokens cachedInputTokens cacheWriteInputTokens outputTokens reasoningOutputTokens)

    Map.new(keys, fn key ->
      {key, tokens(total, key) - tokens(last, key)}
    end)
  end

  defp tokens(map, key) do
    case map[key] do
      n when is_integer(n) -> n
      _ -> 0
    end
  end

  ## The turn's end

  defp turn_completed(turn, state) do
    open = MapSet.to_list(state.streamed)
    done = for id <- open, do: {:message_done, %{message_id: id, role: :assistant}}
    {steers, state} = unread_steers(state)
    {owed, state} = owed(state)
    ending = owed_usage(owed) ++ ending(turn, state)
    {left, background} = left_running(turn, state)
    goal = goal_progress(state)
    completed_turns = remember_completed_turn(state.completed_turns, turn["id"])

    state = %{
      state
      | turn: nil,
        pending: subagent_requests(state.pending),
        items: %{},
        outputs: %{},
        background: Map.merge(state.background, background),
        streamed: MapSet.new(),
        thinking: %{},
        error: nil,
        context: 0,
        completed_turns: completed_turns
    }

    {flushed_events, replies, state} = flush(state)
    {done ++ steers ++ left ++ goal ++ ending ++ flushed_events, replies, state}
  end

  # A command still open when its turn ends well goes on in the background:
  # Codex says so by saying nothing until it exits (probe own_background). A
  # turn that was stopped takes its commands with it.
  defp left_running(%{"status" => "completed"}, state) do
    open = for {id, %{"type" => "commandExecution"} = item} <- state.items, do: {id, item}

    events =
      Enum.flat_map(open, fn {id, item} ->
        job = %{
          job_id: id,
          kind: "command",
          shows: :command,
          command: command_text(item),
          call_id: id
        }

        printed = Map.get(state.outputs, id, "")
        output = if printed == "", do: [], else: [{:job_output, %{job_id: id, text: printed}}]
        [{:job_started, job} | output]
      end)

    {events, Map.new(open, fn {id, _item} -> {id, true} end)}
  end

  defp left_running(_turn, _state), do: {[], %{}}

  defp exit_words(code) when is_integer(code), do: "Exit code #{code}"
  defp exit_words(_none), do: nil

  @tail 64 * 1024
  defp tail(text) when byte_size(text) > @tail,
    do: binary_part(text, byte_size(text) - @tail, @tail)

  defp tail(text), do: text

  ## The goal

  # Codex's loop: it starts a turn by itself until the goal is met. It tells
  # the goal after every step, so its use goes on the row at each turn's end.
  defp goal(%{"status" => "active", "objective" => objective} = goal, state) do
    kept = %{tokens: goal["tokensUsed"], rounds: 0}

    case state.goal do
      nil ->
        job = %{job_id: "goal", kind: "goal", shows: :loop, name: objective}
        {[{:job_started, present(job)}], [], %{state | goal: kept}}

      known ->
        {[], [], %{state | goal: %{known | tokens: goal["tokensUsed"]}}}
    end
  end

  defp goal(_goal, %{goal: nil} = state), do: {[], [], state}

  # Paused, out of budget or cleared: it starts no more turns.
  defp goal(goal, state) do
    done =
      present(%{
        job_id: "goal",
        status: if(goal["status"] == "complete", do: :completed, else: :stopped),
        tokens: goal["tokensUsed"]
      })

    {[{:job_done, done}], [], %{state | goal: nil}}
  end

  defp goal_round(%{goal: nil} = state), do: {[], state}

  defp goal_round(state) do
    state = update_in(state.goal.rounds, &(&1 + 1))
    {goal_progress(state), state}
  end

  defp goal_progress(%{goal: nil}), do: []

  defp goal_progress(%{goal: goal}),
    do: [{:job_updated, present(%{job_id: "goal", rounds: goal.rounds, tokens: goal.tokens})}]

  # What the turn ended without reading goes back to Ontic's queue.
  defp unread_steers(state) do
    Enum.flat_map_reduce(Enum.sort(state.steers), state, &steered(&1, false, &2))
  end

  defp steered(mid, accepted?, state) do
    if mid in state.steers,
      do:
        {[{:steer_result, %{message_id: mid, accepted: accepted?}}],
         %{state | steers: MapSet.delete(state.steers, mid)}},
      else: {[], state}
  end

  defp pending_turn_start?(requests) do
    Enum.any?(requests, fn {_id, purpose} -> purpose == :turn_start end)
  end

  defp remember_completed_turn(turns, id) when is_binary(id) and id != "" do
    Enum.take([id | Enum.reject(turns, &(&1 == id))], @completed_turns_cap)
  end

  defp remember_completed_turn(turns, _id), do: turns

  defp ending(%{"status" => "completed"}, _state), do: [{:turn_done, %{stop: :end_turn}}]
  defp ending(%{"status" => "interrupted"}, _state), do: [{:turn_done, %{stop: :cancelled}}]

  defp ending(turn, state) do
    error = turn["error"] || state.error || %{}

    case failure_kind(error) do
      :quota ->
        [quota(error, state)]

      :login_expired ->
        [{:turn_failed, %{reason: :login_expired, reset_at: nil, detail: error_text(error)}}]

      nil when state.turn.cancel != nil ->
        [{:turn_done, %{stop: :cancelled}}]

      nil ->
        stop = error_stop(error)
        text = "Codex ended the turn with an error: #{error_text(error)}."

        Logger.warning(
          "codex turn error: session=#{state.session} model=#{inspect(state.model)} status=#{inspect(turn["status"])} stop=#{stop} error=#{inspect(error)}"
        )

        [{:notice, %{text: text, severity: :error}}, {:turn_done, %{stop: stop}}]
    end
  end

  defp failure_kind(error) do
    info = error["codexErrorInfo"]

    said =
      Enum.join(Enum.filter([error["message"], error["additionalDetails"]], &is_binary/1), " ")

    cond do
      info in ["usageLimitExceeded", "rateLimitExceeded"] or Regex.match?(@quota, said) ->
        :quota

      info == "unauthorized" or status_401?(info) or Regex.match?(@login, said) ->
        :login_expired

      true ->
        nil
    end
  end

  defp error_stop(error) do
    info = error["codexErrorInfo"]

    said =
      Enum.join(Enum.filter([error["message"], error["additionalDetails"]], &is_binary/1), " ")

    if info == "contextWindowExceeded" or Regex.match?(@context_exhausted, said),
      do: :context_exhausted,
      else: :turn_error
  end

  defp status_401?(info) when is_map(info),
    do:
      Enum.any?(info, fn {_kind, detail} -> is_map(detail) and detail["httpStatusCode"] == 401 end)

  defp status_401?(_info), do: false

  defp quota(error, state) do
    text =
      if is_binary(error["message"]), do: error["message"], else: "Codex is at its usage limit."

    {reset_at, detail} =
      case reset_in_text(error["message"] || inspect(error), DateTime.utc_now()) do
        %DateTime{} = at ->
          {at, text}

        nil ->
          case usage_impl().reset_at(:codex, state.profile, []) do
            {:ok, at} -> {at, text}
            {:error, _why} -> {nil, text <> " Ontic could not learn when the limit resets."}
          end
      end

    {:turn_failed, %{reason: :quota, reset_at: reset_at, detail: detail}}
  end

  @doc """
  The reset time in a usage-limit error's text, "try again at 4:37 PM" or
  "try again at Dec 5th, 2026 3:05 PM", local clock text Codex printed in
  the host's time zone, as UTC. A time with no date is today's, as Codex
  prints the date only for another day. nil when the text names none.
  """
  @spec reset_in_text(String.t(), DateTime.t()) :: DateTime.t() | nil
  def reset_in_text(text, now) do
    with [_, month, day, year, hour, minute, half] <- Regex.run(@reset, text <> ""),
         {:ok, date} <- reset_date(month, day, year, now),
         {:ok, time} <- Time.new(hour(hour, half), String.to_integer(minute), 0),
         {:ok, naive} <- NaiveDateTime.new(date, time) do
      to_utc(naive)
    else
      _ -> nil
    end
  end

  defp reset_date("", _day, _year, now), do: {:ok, NaiveDateTime.to_date(local(now))}

  defp reset_date(month, day, year, _now) do
    case Enum.find_index(@months, &(&1 == String.downcase(month))) do
      nil -> :error
      i -> Date.new(String.to_integer(year), i + 1, String.to_integer(day))
    end
  end

  defp hour(hour, half) do
    h = rem(String.to_integer(hour), 12)
    if String.upcase(half) == "PM", do: h + 12, else: h
  end

  defp local(%DateTime{} = now) do
    case Keyword.get(config(), :utc_offset) do
      offset when is_integer(offset) ->
        now |> DateTime.to_naive() |> NaiveDateTime.add(offset)

      nil ->
        now
        |> DateTime.to_naive()
        |> NaiveDateTime.to_erl()
        |> :calendar.universal_time_to_local_time()
        |> NaiveDateTime.from_erl!()
    end
  end

  defp to_utc(naive) do
    case Keyword.get(config(), :utc_offset) do
      offset when is_integer(offset) ->
        naive |> NaiveDateTime.add(-offset) |> DateTime.from_naive!("Etc/UTC")

      nil ->
        case :calendar.local_time_to_universal_time_dst(NaiveDateTime.to_erl(naive)) do
          [utc | _] -> utc |> NaiveDateTime.from_erl!() |> DateTime.from_naive!("Etc/UTC")
          [] -> nil
        end
    end
  end

  ## Approval requests

  defp server_request(method, id, params, state)
       when method in ["item/commandExecution/requestApproval", "item/fileChange/requestApproval"] do
    kind = if method =~ "commandExecution", do: :command, else: :file
    work_id = work_id(params, state)
    item = Map.get(items(state, work_id), params["itemId"], %{})

    {tool, input} =
      case kind do
        :command -> {"Bash", %{"command" => params["command"] || command_text(item)}}
        :file -> {"apply_patch", %{"command" => patch_text(item)}}
      end

    call = %{
      request_id: id,
      kind: kind,
      tool: tool,
      input: input,
      tool_use_id: params["itemId"],
      server: nil,
      cwd: params["cwd"] || item["cwd"] || state.cwd,
      work_id: work_id
    }

    decide(call, state)
  end

  defp server_request(
         "mcpServer/elicitation/request",
         id,
         %{"_meta" => %{"codex_approval_kind" => "mcp_tool_call"} = meta} = params,
         state
       ) do
    server = params["serverName"]
    name = meta["tool_name"]
    work_id = work_id(params, state)

    call = %{
      request_id: id,
      kind: :elicitation,
      tool: "mcp__#{server}__#{name}",
      input: meta["tool_params"] || %{},
      tool_use_id: mcp_item(items(state, work_id), server, name),
      server: server,
      cwd: state.cwd,
      work_id: work_id
    }

    decide(call, state)
  end

  # A question waits for the owner's own answers, in every mode.
  defp server_request("item/tool/requestUserInput", id, params, state) do
    call = %{
      request_id: id,
      kind: :question,
      tool: "request_user_input",
      input: %{},
      tool_use_id: params["itemId"],
      server: nil,
      cwd: state.cwd,
      work_id: work_id(params, state),
      questions: user_questions(params["questions"])
    }

    case call.questions do
      [] ->
        {[], [question_line(call, %{})], state}

      [first | _] ->
        case open_question(call, state) do
          {:deny, _reason} ->
            {[], [question_line(call, %{})], state}

          _ask ->
            event =
              {:approval_requested,
               with_work(
                 %{
                   request_id: id,
                   call_id: call.tool_use_id,
                   tool: call.tool,
                   input_summary: first["question"],
                   kind: :question,
                   questions: call.questions
                 },
                 call.work_id
               )}

            {[event], [], %{state | pending: Map.put(state.pending, id, call)}}
        end
    end
  end

  # An elicitation that is not a tool approval asks for input Ontic has no
  # one to give: declined.
  defp server_request("mcpServer/elicitation/request", id, _params, state),
    do: {[], [answer_line(%{kind: :elicitation, request_id: id}, "decline")], state}

  # Any other server request (extra permissions, user input, dynamic tools,
  # the v1 approvals) is refused with an error, so Codex never waits on it.
  defp server_request(method, id, _params, state),
    do: {[], [unsupported_line(id, method)], state}

  @doc "The error Ontic answers a server request it does not handle with."
  @spec unsupported_line(term(), String.t()) :: iodata()
  def unsupported_line(id, method) do
    error = %{"code" => -32601, "message" => "Ontic does not handle #{method}"}
    line(%{"id" => id, "error" => error})
  end

  defp decide(call, state) do
    cond do
      call.server == "ontic" ->
        {[], [answer_line(call, "accept")], state}

      state.native? and foreign?(call.server, state) and call.server not in state.own ->
        native_failure(state, "Codex requested an external MCP tool.")

      foreign?(call.server, state) or state.mode in [:gate_answered, :run_free] ->
        {lines, state} = refuse_or_accept(call, gate_answer(call, state), state)
        {[], lines, state}

      true ->
        case ask(call, state) do
          :ask ->
            event =
              {:approval_requested,
               with_work(
                 %{
                   request_id: call.request_id,
                   call_id: call.tool_use_id,
                   tool: call.tool,
                   input_summary: input_summary(call)
                 },
                 call.work_id
               )}

            {[event], [], %{state | pending: Map.put(state.pending, call.request_id, call)}}

          verdict ->
            {lines, state} = refuse_or_accept(call, verdict, state)
            {[], lines, state}
        end
    end
  end

  # A decline has no room for a reason. The pointer to the desktop driver goes into the turn
  # right behind it (ontic.runtime.floor.desktop_pointer).
  defp refuse_or_accept(call, :allow, state), do: {[answer_line(call, "accept")], state}

  defp refuse_or_accept(call, {:deny, reason}, state) do
    declined = answer_line(call, "decline")

    if Desktop.pointer?(reason) do
      params = %{
        "threadId" => state.thread,
        "expectedTurnId" => state.turn.id,
        "input" => [%{"type" => "text", "text" => reason}]
      }

      {line, state} = request("turn/steer", params, :pointer, state)
      {[declined, line], state}
    else
      {[declined], state}
    end
  end

  defp foreign?(server, state), do: is_binary(server) and server not in state.mounts

  defp open_question(call, state) do
    if Code.ensure_loaded?(state.gate) and function_exported?(state.gate, :question, 2),
      do: state.gate.question(call, gate_context(call, state)),
      else: :ask
  end

  # requestUserInput's questions as a question hold keeps them: Codex has no
  # pick-any question, and `options: null` takes a typed answer only.
  defp user_questions(questions) when is_list(questions) do
    for %{"id" => id, "question" => text} = q <- questions, is_binary(id) and is_binary(text) do
      options =
        for %{"label" => label} = option <- List.wrap(q["options"]),
            is_binary(label),
            do: %{"label" => label, "description" => option["description"]}

      %{
        "id" => id,
        "header" => if(is_binary(q["header"]), do: q["header"], else: ""),
        "question" => text,
        "options" => options,
        "multiple" => false,
        "other" => q["isOther"] == true or options == [],
        "secret" => q["isSecret"] == true
      }
    end
  end

  defp user_questions(_questions), do: []

  defp ask(call, state) do
    if Code.ensure_loaded?(state.gate) and function_exported?(state.gate, :ask, 2) do
      case state.gate.ask(call, gate_context(call, state)) do
        :allow -> :allow
        {:deny, _reason} = deny -> deny
        _ask -> :ask
      end
    else
      :ask
    end
  end

  defp gate_answer(call, state),
    do: hooked(call, state) || state.gate.answer(call, gate_context(call, state))

  # The verdict of the gate check a PreToolUse hook made for this item
  # through POST /gate. Codex runs the hook before it starts the item
  # and asks, under the same item id (S0c, the 0.173 probe). Asking the gate
  # again would spend an allowance the owner approved and open a second hold,
  # so a recorded allow accepts and a recorded hold or deny declines. nil
  # when no hook reached the gate, which then checks the call itself.
  defp hooked(%{tool_use_id: id}, %{session: session})
       when is_binary(id) and id != "" and is_binary(session) do
    case :ets.lookup(@gate_checks, {:check, session, id}) do
      [{_key, :allow}] ->
        :allow

      [{_key, verdict}] when verdict in [:hold, :deny] ->
        {:deny, "Ontic's gate held or denied this call when the hook checked it."}

      [] ->
        nil
    end
  end

  defp hooked(_call, _state), do: nil

  # The gate resolves relative paths and cwd-implicit deletes (`rm keep.txt`,
  # `git clean -fdx`) against the command's own working directory, which can
  # sit outside the session's worktree.
  defp gate_context(call, state) do
    %{
      session_id: state.session,
      cwd: call[:cwd] || state.cwd,
      mounts: state.mounts,
      foreign: state.foreign,
      mode: state.mode,
      # Only the thread's own running turn can be told why.
      mute?: call[:work_id] != nil or not match?(%{turn: %{id: "" <> _}}, state)
    }
  end

  # The open items of the thread a request came from. A request never
  # resolves to another thread's call: that call's recorded gate check would
  # answer for this one.
  defp items(state, nil), do: state.items
  defp items(state, work_id), do: Map.get(state.child_items, work_id, %{})

  # The MCP tool call item an elicitation is about: the newest open one on
  # its thread for the same server and tool.
  defp mcp_item(items, server, name) do
    items
    |> Map.values()
    |> Enum.filter(
      &(&1["type"] == "mcpToolCall" and &1["server"] == server and &1["tool"] == name)
    )
    |> Enum.max_by(&(&1["startedAtMs"] || 0), &>=/2, fn -> %{} end)
    |> Map.get("id")
  end

  # A file change as the apply_patch text the gate reads.
  defp patch_text(%{"changes" => changes}) when is_list(changes) do
    body =
      Enum.map(changes, fn change ->
        verb =
          case get_in(change, ["kind", "type"]) do
            "add" -> "Add"
            "delete" -> "Delete"
            _ -> "Update"
          end

        "*** #{verb} File: #{change["path"]}\n"
      end)

    IO.iodata_to_binary(["*** Begin Patch\n", body, "*** End Patch"])
  end

  defp patch_text(_item), do: ""

  defp input_summary(%{tool: "Bash", input: %{"command" => command}}), do: clip(unwrap(command))
  defp input_summary(%{tool: "apply_patch", input: %{"command" => patch}}), do: clip(patch)
  defp input_summary(%{input: input}), do: summary(input)

  @doc """
  The answer line to an approval request: `accept`, `decline` or `cancel`,
  as a command or file change's `decision` or an elicitation's `action`.
  Never a for-session or policy-changing decision.
  """
  @spec answer_line(map(), String.t()) :: iodata()
  # A question has no decision to send: any answer but the owner's is none.
  def answer_line(%{kind: :question} = call, _verdict), do: question_line(call, %{})

  def answer_line(%{kind: :elicitation, request_id: id}, "accept"),
    do: line(%{"id" => id, "result" => %{"action" => "accept", "content" => %{}}})

  def answer_line(%{kind: :elicitation, request_id: id}, verdict),
    do: line(%{"id" => id, "result" => %{"action" => verdict}})

  def answer_line(%{request_id: id}, verdict) when verdict in ~w(accept decline cancel),
    do: line(%{"id" => id, "result" => %{"decision" => verdict}})

  @doc """
  The answer to a requestUserInput request: `answers` maps each question's
  id to its answers. An empty map dismisses it.
  """
  @spec question_line(map(), %{String.t() => [String.t()]}) :: iodata()
  def question_line(%{request_id: id}, answers) do
    given = Map.new(answers, fn {qid, list} -> {qid, %{"answers" => List.wrap(list)}} end)
    line(%{"id" => id, "result" => %{"answers" => given}})
  end

  ## Commands

  @impl Ontic.Harness
  def steers, do: :turn

  @impl Ontic.Harness
  def command(
        {:steer, %{turn_seq: seq} = prompt},
        %{turn: %{id: id, seq: seq, cancel: nil}, thread: thread} = state
      )
      when is_integer(seq) and is_binary(id) and is_binary(thread) do
    params = steer_params(prompt, state)
    {line, state} = request("turn/steer", params, {:steer, prompt.message_id, id}, state)
    {:write, line, %{state | steers: MapSet.put(state.steers, prompt.message_id)}}
  end

  # A turn Codex started by itself takes the number Ontic gave it.
  def command({:steer, prompt} = steer, %{turn: %{id: id, seq: nil, cancel: nil} = turn} = state)
      when is_binary(id),
      do: command(steer, %{state | turn: %{turn | seq: prompt.turn_seq}})

  def command({:steer, _}, _state), do: {:error, :no_turn}

  # Codex reads it at once, so there is nothing left to take back.
  def command({:unsteer, _}, _state), do: {:error, :unsupported}

  def command({:prompt, prompt}, state) do
    {_events, replies, state} = flush(%{state | queue: state.queue ++ [prompt]})
    {:write, replies, state}
  end

  def command({:approval, id, decision, _note}, state) do
    case Map.pop(state.pending, id) do
      {nil, _pending} ->
        {:error, :not_pending}

      {%{kind: :question} = call, pending} ->
        answers =
          case decision do
            {:answers, %{} = answers} -> answers
            _dismissed -> %{}
          end

        {:write, question_line(call, answers), %{state | pending: pending}}

      {call, pending} ->
        verdict = if decision == :allow, do: "accept", else: "decline"
        {:write, answer_line(call, verdict), %{state | pending: pending}}
    end
  end

  def command(:cancel, %{turn: nil, queue: [:cancelled | _]} = state), do: {:write, [], state}

  def command(:cancel, %{turn: nil, queue: [_ | _]} = state),
    do: {:write, [], %{state | queue: [:cancelled]}}

  def command(:cancel, %{turn: nil}), do: {:error, :no_turn}

  def command(:cancel, %{turn: %{cancel: true}}), do: {:error, :cancelling}

  # Stop cancels the turn's own requests; a subagent's stay open for the owner.
  def command(:cancel, state) do
    kept = subagent_requests(state.pending)

    cancels =
      for {id, call} <- state.pending, not is_map_key(kept, id), do: answer_line(call, "cancel")

    state = %{state | pending: kept, turn: %{state.turn | cancel: true}}

    case state.turn.id do
      nil ->
        {:write, cancels, state}

      _id ->
        {line, state} = interrupt(state)
        {:write, [cancels, line], state}
    end
  end

  # Codex asks under every mode, so the narrowed mode answers its next
  # request, mid-turn included.
  def command({:permission_mode, mode}, state) when mode in [:ask, :gate_answered, :run_free],
    do: {:write, [], %{state | mode: mode}}

  def command(:close, _state), do: {:error, :no_close}

  def command(:mcp_status, %{thread: thread, calls: calls} = state)
      when is_binary(thread) and calls != nil do
    {lines, state} = status_requests(state.expected, state)
    {:write, lines, state}
  end

  def command(:mcp_status, %{thread: thread} = state) when is_binary(thread) do
    {line, state} = request("mcpServerStatus/list", mcp_status_params(state), :mcp_refresh, state)
    {:write, line, state}
  end

  def command(:mcp_status, _state), do: {:error, :not_ready}

  defp subagent_requests(pending),
    do: Map.filter(pending, fn {_id, call} -> call[:work_id] != nil end)

  # Sends the next queued prompt when the thread is ready and no turn runs.
  # Only prompts that mention a `/skill` or `$skill` wait for the initial
  # skills/list, and even those proceed once skills/list fails or times out.
  defp flush(%{phase: :ready, turn: nil, queue: [:cancelled | rest]} = state) do
    {[{:turn_done, %{stop: :cancelled, prompt_sent?: false}}], [], %{state | queue: rest}}
  end

  defp flush(%{phase: :ready, turn: nil, queue: [prompt | rest]} = state) do
    cond do
      state.skills_ready? or not needs_skills?(prompt) ->
        start_turn(prompt, rest, state)

      skills_timed_out?(state) ->
        Logger.warning(
          "codex skills/list timed out; proceeding without skills catalog: session=#{state.session}"
        )

        start_turn(prompt, rest, %{state | skills_ready?: true})

      true ->
        {[], [], state}
    end
  end

  defp flush(state), do: {[], [], state}

  @doc """
  Milliseconds until a prompt waiting on Codex's `skills/list` should be
  flushed without the skills catalog, or `nil` when no prompt is waiting.
  `Ontic.Runtime.Session` arms a timer from this so a silent `skills/list`
  never stalls the session.
  """
  @spec skills_timeout_ms(map()) :: non_neg_integer() | nil
  def skills_timeout_ms(%{
        phase: :ready,
        skills_ready?: false,
        turn: nil,
        queue: [_ | _],
        skills_requested_at: at
      })
      when is_integer(at) do
    max(at + skills_wait_ms() - System.monotonic_time(:millisecond), 0)
  end

  def skills_timeout_ms(_state), do: nil

  @doc """
  Flushes any prompt queued behind a stalled `skills/list` request after its
  timeout elapses, proceeding without the skills catalog.
  """
  @spec flush_skills_timeout(map()) :: {[term()], [iodata()], map()}
  def flush_skills_timeout(
        %{phase: :ready, skills_ready?: false, turn: nil, queue: [_ | _]} = state
      ) do
    Logger.warning(
      "codex skills/list timed out; proceeding without skills catalog: session=#{state.session}"
    )

    flush(%{state | skills_ready?: true})
  end

  def flush_skills_timeout(state), do: {[], [], state}

  defp start_turn(prompt, rest, state) do
    params = turn_params(prompt, state)
    {line, state} = request("turn/start", params, :turn_start, %{state | queue: rest})
    {[], [line], %{state | turn: %{id: nil, seq: prompt[:turn_seq], cancel: nil}}}
  end

  defp needs_skills?(%{text: text}) when is_binary(text), do: Regex.match?(@skill_mention, text)
  defp needs_skills?(_prompt), do: false

  defp skills_timed_out?(%{skills_requested_at: at}) when is_integer(at) do
    System.monotonic_time(:millisecond) - at >= skills_wait_ms()
  end

  defp skills_timed_out?(_state), do: false

  defp skills_wait_ms, do: Keyword.get(config(), :skills_wait_ms, @skills_wait)

  @doc """
  The params of the `turn/start` Ontic sends for `prompt` on the session's
  thread: its text, a skill input item when it names one of the session's
  skills, each raster image as a `localImage` at high detail, and the
  reasoning effort, service tier and access program when the session picked one.
  Codex counts `cyberAccessProgram` for the one turn.
  """
  @spec turn_params(Command.prompt(), map()) :: map()
  def turn_params(prompt, state) do
    %{
      "threadId" => state.thread,
      "input" => input(prompt, state) ++ local_images(prompt),
      "clientUserMessageId" => prompt.message_id
    }
    |> put_present("effort", Map.get(state, :effort))
    |> put_present("serviceTier", Map.get(state, :service_tier))
    |> put_present("cyberAccessProgram", Map.get(state, :access_program))
    |> Map.merge(turn_policy(state))
  end

  # A pick of Run free or Ask me on a live session moves the sandbox with the next turn.
  defp turn_policy(%{native?: true, mode: mode}) do
    sandbox =
      if mode == :ask,
        do: %{"type" => "workspaceWrite", "networkAccess" => false, "writableRoots" => []},
        else: %{"type" => "dangerFullAccess"}

    %{native?: true, mode: mode}
    |> policy()
    |> Map.delete("sandbox")
    |> Map.put("sandboxPolicy", sandbox)
  end

  defp turn_policy(_state), do: %{}

  # A leading skill and each skill named mid-sentence go as `$name` in the
  # text and one skill item each (ontic.harness.codex.req.skill_mentions).
  defp input(prompt, state) do
    skills = Map.get(state, :skills, [])

    {leading, text} =
      case Ontic.Commands.route(prompt.text, :codex, skills) do
        {:skill_input, skill} -> {[skill], Ontic.Commands.dollar_text(skill, prompt.text)}
        _as_typed -> {[], prompt.text}
      end

    case Enum.uniq_by(leading ++ Ontic.Commands.mentions(prompt.text, skills), & &1.path) do
      [] ->
        Command.text_blocks(Command.text(prompt))

      named ->
        text = Command.text(%{prompt | text: Ontic.Commands.dollar_mentions(text, named)})

        Command.text_blocks(text) ++
          for(
            skill <- named,
            do: %{"type" => "skill", "name" => skill.name, "path" => skill.path}
          )
    end
  end

  defp local_images(prompt) do
    for %{path: path} <- Command.images(prompt) do
      %{"type" => "localImage", "path" => path, "detail" => "high"}
    end
  end

  @doc "Active-turn precondition and user input for turn/steer."
  def steer_params(prompt, state) do
    turn_params(prompt, state)
    |> Map.take(["threadId", "input", "clientUserMessageId"])
    |> Map.put("expectedTurnId", state.turn.id)
  end

  defp interrupt(state), do: request("turn/interrupt", interrupt_params(state), :interrupt, state)

  @doc "The params of the `turn/interrupt` Ontic sends for the running turn."
  @spec interrupt_params(map()) :: map()
  def interrupt_params(state), do: %{"threadId" => state.thread, "turnId" => state.turn.id}

  defp request(method, params, purpose, state) do
    id = state.next
    line = line(%{"id" => id, "method" => method, "params" => params})
    {line, %{state | next: id + 1, requests: Map.put(state.requests, id, purpose)}}
  end

  defp line(map), do: [Jason.encode!(map), "\n"]

  ## Exits and resume

  @impl Ontic.Harness
  def classify_exit(_status, stderr_tail, state) do
    said = Enum.join([stderr_tail | exit_error_text(state)], " ")

    cond do
      Regex.match?(@login, said) -> :login_expired
      Regex.match?(@quota, said) -> :quota
      true -> :crashed
    end
  end

  defp exit_error_text(%{error: %{} = error}) do
    info = if is_binary(error["codexErrorInfo"]), do: error["codexErrorInfo"]
    Enum.filter([error["message"], error["additionalDetails"], info], &is_binary/1)
  end

  defp exit_error_text(_state), do: []

  @impl Ontic.Harness
  def resumable?(pointer), do: match?({:ok, _}, History.locate(pointer))

  @impl Ontic.Harness
  def history(pointer), do: History.read(pointer)

  @impl Ontic.Harness
  def subagent_history(pointer, work_id, opts), do: History.subagent(pointer, work_id, opts)

  ## Summaries

  defp summary(input) when is_map(input) and map_size(input) == 0, do: ""
  defp summary(input) when is_map(input) or is_list(input), do: input |> Jason.encode!() |> clip()
  defp summary(_input), do: ""

  defp clip(text) do
    text = text |> to_string() |> String.replace(~r/\s+/, " ") |> String.trim()

    if String.length(text) > @summary_max,
      do: String.slice(text, 0, @summary_max - 1) <> "…",
      else: text
  end

  defp mcpd_url do
    Ontic.Env.get(Ontic.Mcpd, [])
    |> Keyword.get(:base_url, "http://127.0.0.1:7425")
    |> String.trim_trailing("/")
  end

  defp usage_impl, do: Keyword.get(config(), :usage, Ontic.Usage)
  defp config, do: Ontic.Env.get(__MODULE__, [])
end
