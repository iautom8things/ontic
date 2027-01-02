# Claude harness over stream-json

`Ontic.Harness.Claude` runs an agent's turns on Claude Code 2.1.337 (the binary S0b found auto-updated from 2.1.336) as `claude -p` with stream-json in and out. Claude has no ACP mode, and its stream-json control messages have no published contract, so the module is pinned to fixtures recorded in spike S0b and in C2 under test/fixtures/claude, and a model-free canary checks that the installed binary still answers the way the recording does (03 §5.5, 04b T6).

The launch uses the agent shim by absolute path, the profile's home in `CLAUDE_CONFIG_DIR`, `--strict-mcp-config` and an MCP config file of mode 0600 that names Ontic's server and the definition's mcpd mounts. The MCP bearer never sits in argv (04a T18). Four exchanges ride on `control_request` and `control_response`: `hook_callback` for the gate's check before each Bash, Monitor and MCP call, `can_use_tool` for ask-me and gate-answered modes, `interrupt` for Stop and `mcp_status` for the canary. The first `system/init` checks the MCP set (04a T1 fix 3). A claude.ai connector, or any server the definition lacks, no longer ends the session: the gate denies that server's tools and the thread shows a warning line (the owner's friction ruling, 2026-12-04).

A quota hit or an expired login ends the turn with its reason, and a quota end carries the reset time `agent-usage` reports through `Ontic.Usage` (spec Must Have "the turn ends with the reason and the reset time"; 03 §5.7). A process that dies mid-turn ends the turn as crashed. After a BEAM kill mid-turn, Recovery relaunches with `--resume` on the same profile home and the conversation goes on in the same Claude session (04a S3, S8).

`Ontic.Harness.History.Claude` reads the session JSONL under the home the session pointer names, never a hard-coded ~/.claude, and returns each message with the id the live stream gave it, so a page that reattaches shows each message once (04a T21).

`Ontic.Canary` sends `initialize` and `mcp_status` to `claude --print --no-session-persistence` and never a user message, so no model runs. `ontic-ship` runs the probe with the new release and records drift as degraded without failing the deploy. `/healthz` shows the cached result. The running refresher probes at boot, when it detects a binary change, or when the last probe reaches 24 hours. `Ontic.Jobs.ProtocolCanary` runs the probe nightly, updates the same cache, and opens a `protocol_drift` pending item when the reply stops matching the recording. The ship check and the `/healthz` field are specified in `ontic.deploy`.

S0b records the fixtures and answers what these requirements depend on: the quota and login fields in `result`, whether `--strict-mcp-config` drops claude.ai connectors and which setting does if it does not, whether a config file expands `${ONTIC_MCP_TOKEN}`, and the probe. Its recordings pass `secret-scan` before they leave the scratch directory. C2 builds the modules on C1's runtime. Other subjects own `Launch.build/3`, Recovery and the session records (runtime), the gate and ask holds (floor) and the quota Retry list (`ontic.domains`).

Intent: an agent on Claude keeps working through a deploy, a reboot or a Claude auto-update, and when Claude's protocol changes under Ontic, the owner learns it from a pending item before a turn breaks.

```spec-meta
id: ontic.harness.claude
kind: integration
status: draft
summary: "Harness.Claude launches with --strict-mcp-config and a 0600 MCP config, speaks control_request and control_response for can_use_tool, interrupt, set_permission_mode and mcp_status, and resumes by --resume after a BEAM kill mid-turn. A quota or an expired login ends the turn with the reason and the reset time from agent-usage. A claude.ai connector or any server the definition lacks in system/init keeps the session running, with that server's tools denied at the gate and one warning line in the thread. In gate-answered mode can_use_tool is answered from Gate.classify/2. History reads the JSONL under the pointer's home, never a hard-coded ~/.claude, and keeps message ids for reattach. A model-free protocol canary runs in ontic-ship, at boot, on binary change, after 24 hours, and nightly. The nightly job raises a protocol_drift pending item when the reply stops matching the recording."
surface:
  - lib/ontic/harness/claude.ex
  - lib/ontic/harness/history/claude.ex
  - lib/ontic/harness/subagent.ex
  - lib/ontic/usage.ex
  - lib/ontic/canary.ex
  - lib/ontic/jobs/protocol_canary.ex
decisions:
  - ontic.decision.starter_artifacts
  - ontic.decision.harness_transports
  - ontic.decision.one_launch_path
  - ontic.decision.pointers_not_copies
  - ontic.decision.split_endpoints
  - ontic.decision.deny_and_hold
  - ontic.decision.test_tiers
  - ontic.decision.friction_floor
  - ontic.decision.no_floor_run_free
  - ontic.decision.gate_over_protocol
  - ontic.decision.raw_transcripts
```

```spec-requirements
- id: ontic.harness.claude.req.models_catalog
  priority: must
  statement: "Claude's `initialize` reply's models become a `{:models, %{entries: [...]}}` event beside its commands (`Claude.model_entries/1`): the default alias dropped, each model's value as its id, displayName as its label, its supportedEffortLevels (none for a model that takes no level, such as Haiku 4.5), supportsFastMode as fast? and as the one tier Fast, and overflow as an older version. The reply names no default effort, so the catalog takes the profile's `effortLevel` from its home's settings.json as each model's default (`Claude.profile_effort/1`, `Claude.settings_effort/1`), nil when the file or key is missing. On the work profile the reply lists Mythos 5.2 and 5.1 as older versions (test/fixtures/claude/probe_models_work.jsonl)."
- id: ontic.harness.claude.req.fast_mode
  priority: must
  statement: "Claude's fast mode reads off with sdk_opt_in_required until a session runs with the `fastMode` settings key, which turns it on (probe_fast_optin.jsonl). `Launch.build/3` puts it in the one `--settings` value only when the session's service tier is `fast`, which only a thread's own pick on Claude gives. No thread starts with it, and a helper, a worker or a side chat never takes it from the thread it came from. After a change of the tier the next session resumes the conversation, since each launch names the tier."
- id: ontic.harness.claude.req.image_content
  priority: must
  statement: "A prompt with images writes stream-json text and base64 image blocks. History counts a user record with image blocks as a prompt even when the text is empty and restores attached images in that turn. Image blocks in tool results are available to the thread."
- id: ontic.harness.claude.req.argv
  priority: must
  statement: "On hosts with a registry `Harness.Claude.argv/1` returns the Claude agent shim by absolute path, never `cl`, with `-p --input-format stream-json --output-format stream-json --verbose --include-partial-messages --replay-user-messages`, `--model` with the version's model, `--mcp-config` with the session's config file path, `--strict-mcp-config` and `--append-system-prompt` with the version's instructions. A new session adds `--session-id` with the UUID Ontic chose; a resume adds `--resume` with the harness session id instead. Ask mode adds `--permission-mode default --permission-prompts host --permission-prompt-tool stdio`; run free adds `--allow-dangerously-skip-permissions --permission-mode bypassPermissions --permission-prompt-tool stdio`, because without the stdio prompt tool Claude denies every prompt on the spot (S0b), and a run-free session drops to ask-me or gate-answered mid-session through a `control_request` of subtype `set_permission_mode` with mode `default`. Named profiles set `CLAUDE_CONFIG_DIR` from the claude-profiles registry. The profileless default uses the inherited `CLAUDE_CONFIG_DIR` or ~/.claude for history and adds no override to the env."
- id: ontic.harness.claude.req.project_settings
  priority: must
  statement: "A session that asks first starts with `--setting-sources user` when its folder or its repository has a .claude folder that the owner never trusted in Claude (`Ontic.Runtime.ClaudeProject`). Claude then loads none of the repository's settings, CLAUDE.md, skills, commands or subagents, the session starts, and its thread says so in one line. Trust is `hasTrustDialogAccepted` in Claude's .claude.json, for the folder, the repository's main checkout or a folder above one of them. A file that is missing or cannot be read holds no trust and stops no start. A session in Run free starts as before, and so does one with no such folder or in a trusted one."
- id: ontic.harness.claude.req.mcp_config_file
  priority: must
  statement: "Each Claude session's MCP config is a file of mode 0600 under the state root's mcp directory. Its servers are exactly `ontic`, at the agent endpoint's `/mcp` (http://127.0.0.1:4849/mcp in production), and the definition's mcpd mounts. No argv element holds the session's MCP bearer. Ontic follows S0b's recorded answer, held in config: when Claude expands `${ONTIC_MCP_TOKEN}` in a config file, the file holds that reference and never the bearer; otherwise it holds the bearer and is deleted when the session ends. Each mcpd mount sends the profile used to sign the launch credential and references it as `${ONTIC_MCPD_SESSION_TOKEN}` in `X-Mcpd-Ontic-Session`. When env expansion is off, the file carries the literal credential. The mount config omits headersHelper."
- id: ontic.harness.claude.req.stream_events
  priority: must
  statement: "`Harness.Claude.handle_line/2` turns the stream-json lines S0b recorded into `Ontic.Harness.Event`s in stream order, each `tool_started` with the call's raw input and each tool result's `tool_updated` with its text as `output`, capped at 64 KB, which Session.Core turns into words: `system/init` gives `session_started` with Claude's session id, model and MCP servers; partial text gives `text_delta`; a finished assistant message gives `message_done`; a tool use gives `tool_started`; the `result` line gives `usage` (input, output, cache read, cache write with its 5 minute and 1 hour parts, and `total_cost_usd`, with the subagents' tokens where Claude counts by model) and then `turn_done`. Every event from an assistant message carries the message id Claude gave that message. A line whose type the fixtures lack yields no event and leaves the session running. Message and tool deduplication lasts through the turn and is cleared at its result. A thinking_delta in an open thinking block yields thinking_delta text with the API message id. Signatures stay out."
- id: ontic.harness.claude.req.can_use_tool
  priority: must
  statement: "In ask mode a `control_request` of subtype `can_use_tool` goes to `Gate.ask/2`: a call a session allowance covers, and that `Gate.classify/2` still allows, is answered allow at once with no event; any other becomes one ask hold and one `approval_requested` event with Claude's request id, the tool and a summary of its input. Ontic answers it with exactly one `control_response` carrying that request id and allow, or deny with the owner's note, and never a permission update, Allow for this session included. In gate-answered mode Ontic answers each request at once from `Gate.classify/2` with no `approval_requested` event: allow, or deny carrying the gate's text. A request for a tool-use id the PreToolUse callback already took through the gate is answered from the verdict that check recorded, never a second check: a recorded allow allows, so an allowance the owner approved is spent once, and a recorded hold or deny denies, so no second hold opens. If a request omits the server name, the longest matching MCP server name wins when names share a prefix. A second answer to a request already answered writes nothing to Claude's stdin."
- id: ontic.harness.claude.req.ontic_tools_run_free
  priority: must
  statement: "A `can_use_tool` request for a tool of Ontic's own MCP server (`mcp__ontic__*`) is answered allow at once in every mode. It raises no `approval_requested` event and opens no approval object."
- id: ontic.harness.claude.req.interrupt
  priority: must
  statement: "The `:cancel` command writes one `control_request` of subtype `interrupt`. The turn then ends with `turn_done` and stop `:cancelled`, never `turn_failed`. The Claude process and its session id stay, so the next prompt goes to the same process with no new launch."
- id: ontic.harness.claude.req.next_step
  priority: must
  statement: "A message the session hands over during a turn is a second user line with a uuid of its own. Claude reads it before its next step and echoes that uuid with `isReplay: true`, and only the echo counts as read. A step follows while the last reply ended with `stop_reason` `tool_use`, until the next `message_start`: the adapter reports both as `:next_step`, because in Code Mode the stream does not show the running script. Claude would start a turn of its own for a line it still holds at the turn's end, so on `result` and on `:cancel` the adapter writes `cancel_async_message` for every line not read yet, and a `cancelled: true` answer gives the message back unread. In storage it is a `queued_command` attachment, which reads as the owner's or the agent's message inside the running turn and never counts as a prompt."
- id: ontic.harness.claude.req.mcp_set_exact
  priority: must
  statement: "A Claude session launched by an Ontic release on a profile whose account has claude.ai connectors reports in `system/init` exactly Ontic's server and the definition's mcpd mounts, and no claude.ai connector. When `--strict-mcp-config` alone does not drop the connectors, the launch also carries the setting S0b named that does."
- id: ontic.harness.claude.req.foreign_server_ends_session
  priority: must
  statement: "When `system/init` lists any MCP server other than `ontic` and the definition's mounts, a claude.ai connector included, the session keeps running. Ontic records each extra server as foreign for the gate, so a `tool_use` for one of its tools reaches `tool_started` and gets the gate's deny, and the thread shows one warning line: \"<server> loaded though this agent does not mount it. Its tools are denied.\" The session's record lists the extra servers. A server is foreign whenever it is neither `ontic` nor a mount, whether or not `system/init` named it, so its tools never reach the owner as an ask, and a foreign server that first shows in a later turn's `system/init` is recorded and warned about then."
- id: ontic.harness.claude.req.limit_ends_turn
  priority: must
  statement: "When a turn's `result` is an error and the turn's assistant message carries `error` `rate_limit`, or the result carries `api_error_status` 429 or the limit text (\"You've hit your session limit\"), the shape S0b recorded for the login failure and the quota transcript records, Harness.Claude emits `turn_failed` with reason `:quota` and `reset_at` set to the reset time `Ontic.Usage` reads from `agent-usage --tool claude --json` for the session's profile. The login-expired fields (`error` `authentication_failed`, or \"Please run /login\" in the result) give reason `:login_expired` with `reset_at` nil. Either way the turn gets no `turn_done`, Ontic writes no further prompt to that process, and the session ends with that reason and keeps `reset_at` in its record. The recorded quota end invalidates the previous headroom measurement for its harness even if the harness already supplied the reset time."
- id: ontic.harness.claude.req.usage_failure
  priority: must
  statement: "`Ontic.Usage` reads `agent-usage`'s rows whatever its exit code, since it exits 1 whenever any profile is in an error state (S0b). When it prints output that is not JSON, or reports no reset time for the profile, `Ontic.Usage` returns an error and the quota turn still ends with reason `:quota` and `reset_at` nil. A failing `agent-usage` never turns a quota end into a crash or a finished turn. Headroom readers for the same harness share one measurement at a time and reuse it for 60 seconds. A recorded quota end expires that harness's measurement. A custom executable or environment bypasses the cache."
- id: ontic.harness.claude.req.usage_windows
  priority: must
  statement: "`Ontic.Usage.windows/1` and `known/1` list only the harnesses that are on and installed (`Ontic.Instances.enabled_harnesses/0`), so none that is off or missing reads as Unavailable, here or on a linked machine, while `only:` still reads the harness a thread runs on and the activity on /usage keeps its history. `windows/1` reads them in parallel from the same cached measurement `headroom/2` uses, so one measurement per harness serves both for 60 seconds, and `force: true` measures again past the cache, joining a measurement already running, and when using agent-usage asks it for a response at most 60 seconds old (`--cache-ttl 60`) instead of its own 15 minute cache. Cached snapshots expire early once any window's `ends_at` reset time or `cache_expires_at` passes, refreshing `agent-usage` with `--no-cache` when a cached window is past its reset, and any `Used up` window whose `ends_at` is already in the past normalizes to inactive so it never renders as active. If the uncached retry still reports that expired window, ordinary reads reuse the inactive result for up to 60 seconds. It keeps only rows whose `tool` names the harness asked for, through a fixed table of tool names. Antigravity reads `agy usage --json` unless the caller supplies `:bin`. A missing command, timeout, nonzero exit or unusable response falls back to agent-usage. If agy ran and the fallback also fails, Ontic reports the agy error. If neither command exists, it reports the missing agent-usage command. Ontic requests --all from agent-usage to retain idle windows. It lists gemini-5h before gemini-weekly and keeps 3p-5h and 3p-weekly (and `limit: \"3p\"` rows from agent-usage) as separate `Third-party` limits outside default windows. If agy reports only third-party limits, agent-usage supplies the defaults. Active or blocked third-party limits remain visible even if that fallback fails and never govern profile headroom, watch scheduling or the default reset. Ontic timestamps the live reading and computes usage from the remaining fraction and elapsed time from a reset within the window. Disabled, expired and full windows without a reset are inactive. Exhausted active windows are blocked. agent-usage gives the login of a CLI's own home an empty name. It reads as default, the name Ontic's sessions use, in `windows/1`, `headroom/2` and `reset_at/3`. When agent-usage also reports a registry profile named default for that harness, even one it failed to read, the home keeps its empty name, so neither takes the other's domain, error or numbers. Each profile carries its domain from the profile table, the oldest known fetch time across its readings, its default windows and its extra credits. Each window keeps its own `cache_fetched_at` so fresh secondary limits cannot mask older defaults. limits/1 includes named limits and excludes the balances returned by credits/1. visible_limits/1 hides inactive secondary limits and keeps all default windows. An inactive window has no reset time, and a profile whose only row is an error carries that row's detail. A harness whose read failed carries the error instead. Timeout errors name the command that timed out. A custom executable or environment bypasses the cache here too. `only: [harness]` reads just those harnesses. A thread shares one read across the toolbar, More, Inspector, header and composer. Shell reads with preloaded profile domains use the cached measurement until expiry or reset without querying session ends. Tests supply their own agy and agent-usage executables. config/test.exs sets an empty PATH, so no test runs the host's own. Ontic skips individual agent-usage rows whose window, limit or detail is neither text nor null. Healthy rows remain visible."
- id: ontic.harness.claude.req.exit_classified
  priority: must
  statement: "A Claude process that exits during a turn with no `result` line ends that turn with `turn_failed` and reason `:crashed`, or `:login_expired` when its stderr tail carries the login-expired text S0b recorded. It never ends the turn with `turn_done`."
- id: ontic.harness.claude.req.resume_after_kill
  priority: must
  statement: "When the BEAM is killed during a Claude turn and Ontic starts again, Recovery relaunches the session with `--resume` and its harness session id under the same `CLAUDE_CONFIG_DIR` and sends \"Ontic restarted during your last turn. Continue where you left off.\" The session does not end as `host_restarted` and no handoff session starts. Afterwards the session's pointer names the session id the resumed `system/init` reported, and its history holds the messages from before the kill and the continued turn."
- id: ontic.harness.claude.req.resumable_needs_file
  priority: must
  statement: "`Harness.Claude.resumable?/1` is true only while the session's JSONL exists under the pointer's home. Once the file is gone it is false, so no relaunch tries `--resume` on a conversation Claude cannot load."
- id: ontic.harness.claude.req.history_pointer_home
  priority: must
  statement: "`Ontic.Harness.History.Claude` reads a session's JSONL only under the home its pointer names, never under `~/.claude` or `$HOME`. A pointer with no home, a relative home or no session id is refused with an error naming what is missing, and no file is read. The home is expanded before a file is matched against it, so a home written with `..` still finds its file. It takes only a file named for the pointer's own session id, `<id>.jsonl`, so a pointer whose store names another session's file never reads that file (ontic.decision.raw_transcripts). A pointer whose file is missing returns `{:error, :gone}`, and a file it cannot read returns the file error, such as `{:error, :eacces}`."
- id: ontic.harness.claude.req.history_message_ids
  priority: must
  statement: "Each assistant message History.Claude returns carries the same message id the live stream gave that message in `text_delta` and `message_done`, and messages come back in file order. A page that renders history and then the running turn's ring can therefore drop by id a message it already showed. Each tool call carries its input and the text of its result exactly as the file holds them, the time of the message that called it, the time its result came back, and whether the owner's interrupt stopped it. A call whose result record names a subagent (`toolUseResult` with `agentId`) also carries `subagent_meta`: the subagent's id and the status, total tokens, tool count and duration Claude wrote; any other call carries nothing more. A user record whose content is a string, as Ontic sends a prompt, is a prompt; Claude's own user records, the text-block notice \"[Request interrupted by user for tool use]\" an interrupt leaves and a compaction summary, are left out with meta and sidechain records, so the prompts line up with the session's turn numbers. The line \"No response requested.\" that Claude Code writes for itself (model `<synthetic>`) when it resumes a turn that was cut off is left out too; an error it writes under that model stays. `Ontic.Harness.Claude.history/1`, the harness behaviour's `history/1`, returns these messages for the session reader."
- id: ontic.harness.claude.req.binary_version
  priority: must
  statement: "Every session on Claude records in `sessions.binary_version` the Claude version that served it, as Claude reported it when the session started, for example `2.1.336`."
- id: ontic.harness.claude.req.canary_model_free
  priority: must
  statement: "`Ontic.Canary.run(:claude)` launches the agent shim with `--print --no-session-persistence`, stream-json input and output and `--strict-mcp-config`, under a `CLAUDE_CONFIG_DIR` of its own that holds no login, writes a `control_request` of subtype `initialize` and then one of subtype `mcp_status`, and writes no user message, so no model call happens. The process is gone when `run/1` returns, and a Claude that exits before it answers ends the probe at once, with no wait for an exit already seen."
- id: ontic.harness.claude.req.canary_matches_recording
  priority: must
  statement: "The canary compares Claude's replies with the recording of S0b's probe (C2 recorded it on 2.1.337 in the canary's own empty home) by shape: the response subtypes and the keys of each response. Values such as the version and server statuses may differ, and keys the recording lacks are allowed, so a newer binary that answers the same shape matches and the result reports its version. A recorded key the reply lacks, a different subtype, or a reply or response that is not a JSON object is drift, and the result names what differed; no reply shape makes the comparison raise. A Claude that does not start, ends before it answered or gives no reply before the canary's timeout is `:no_answer`, never drift, and the result names the reason."
- id: ontic.harness.claude.req.canary_hourly
  priority: must
  statement: "`Ontic.Canary.latest(:claude)` returns the cached result with the time it was taken and never starts a process. `Ontic.Canary.refresh/3` probes and caches a result when there is no cached result, when the cached executable identity differs from the current one, or when the cached probe is at least 24 hours old. Between probes it checks the launcher and cached binary path with file stats. It invokes the shim to resolve the binary path on the first check, when the shim stat changes, or at the 24-hour backstop. Otherwise an unchanged executable returns `:fresh` without starting a process. `Ontic.Canary.run/2` records the executable identity with its result, so the nightly job can update the same cache and restart the 24-hour interval. `/healthz` reads the cached result."
- id: ontic.harness.claude.req.nightly_drift_item
  priority: must
  statement: "`Ontic.Jobs.ProtocolCanary` runs once a night from Oban's cron and calls `Ontic.Canary.run/2` for each harness `Ontic.Canary.harnesses/0` lists: Claude, and Codex since stage G1 (`Ontic.Harness.Codex.Canary`). A harness that fails gets one pending item of kind `protocol_drift`, whose text and refs come from `Ontic.Canary.Card` alone. One that gave no answer reads \"Codex did not start\" with the reason and what the owner can do. Only a real difference reads \"changed how it talks to Ontic\", with the installed version and what differed. A version that is not known is left out. On a match the job opens none and settles the open one, as a probe of the refresher that passes does. It never rewrites the recording."
- id: ontic.harness.claude.req.drift_item_once
  priority: should
  statement: "While a `protocol_drift` item for a harness is open, a later failure of that harness opens no second item. One that reads differently settles it and opens its own in its place."
- id: ontic.harness.claude.req.check_again
  priority: must
  statement: "The card of a `protocol_drift` item offers Check again, beside Got it and in its row's menu, unless the owner turned that program off, and says when the last check ended. It runs `Ontic.Jobs.ProtocolCanary.check/1` at once, under a supervisor, so the check outlives the page. While it runs every page shows Checking and a second tap starts no other. A pass settles the card, and a failure keeps it and says so. A linked machine's card has no Check again."
- id: ontic.harness.claude.req.fixtures_scanned
  priority: must
  statement: "Every file under test/fixtures/claude passes `mix ontic.scan.fixtures` with no finding, and the gates-host tier fails when one does not."
- id: ontic.harness.claude.req.ontology_search_e2e
  priority: must
  statement: "A Claude session launched by an Ontic release on the cheapest model and told to call `ontology.search` calls `mcp__ontic__ontology_search` over the agent endpoint's `/mcp`, and that call ends `completed`, not `failed`."
- id: ontic.harness.claude.req.work_after_result
  priority: must
  statement: "A `result` ends Claude's turn, not its work (probes CL2 and CL5 of 2026-12-07). `task_started` for a subagent or a workflow (task type local_agent or local_workflow) gives `work_started` with the task id as `work_id`, its description, subagent type, spawning tool-use id and background flag; `task_progress` gives `work_updated` with its total tokens, tool uses and last tool; `task_notification` gives `work_done`, completed, failed or stopped, with its summary (clipped) and, when Claude sent them, its total tokens, tool uses and duration. A background task other than a subagent or workflow gives job_started and no work event (ontic.harness.claude.req.background_jobs). A subagent's own assistant and user lines stay out of the thread. A later `system/init` of the same Claude session that no prompt of Ontic's asked for is a turn Claude started on its own and gives `turn_started` by agent. A `can_use_tool` that carries `agent_id` goes through the gate as any other request does; in ask mode its `approval_requested` carries the agent id as `work_id`, and the request stays answerable after the parent's `result`, so the owner's answer reaches Claude as one `control_response`."
- id: ontic.harness.claude.req.subagent_transcript
  priority: must
  statement: "`Harness.Claude.subagent_history/3` (`History.Claude.subagent/3`) reads a subagent's transcript from `<session>/subagents/agent-<work_id>.jsonl` beside the session file its pointer names, keeping that file's sidechain records; every read of the session itself still leaves sidechain records out. `Ontic.Harness.Subagent` refuses a work id outside `[A-Za-z0-9][A-Za-z0-9_-]{0,127}` before it builds a path, keeps the file inside its directory by name and by real path through `Ontic.Ops.Disk.realpath/2`, so a symlink out reads as gone, reads at most 2 MiB from the file's newest whole line, keeps the newest 150 messages with each call's input strings and output clipped to 2,000 bytes, and writes nothing, images included. A file Claude has not written yet is `{:error, :gone}`."
- id: ontic.harness.claude.req.background_jobs
  priority: must
  statement: "A task_started with a string task type other than local_agent or local_workflow gives job_started with its id and task type, unless is_backgrounded is false. This includes jobs started by subagents. A task_notification for a tracked job gives job_done and forgets the job. A background_tasks_changed snapshot gives job_done for each tracked job it omits and never starts a job. `shows` says command or monitor, with the name, command and call that started it, and job_done carries how it ended. A foreground command that task_updated moves to the background starts its job then. A task Claude marks ambient is a watcher of its own and gives nothing."
- id: ontic.harness.claude.req.workflow_agents
  priority: must
  statement: "A workflow's work events carry its phases and, per agent, its label, phase, state, model, last step, brief and answer, read from `workflow_progress` through `Ontic.Harness.Workflow`, only what is new each time. A workflow always counts as background work. An agent's transcript reads from the run's folder under subagents/workflows, and an ended workflow the session no longer knows reads from what Claude wrote down under workflows, matched by its task id."
- id: ontic.harness.claude.req.job_output
  priority: must
  statement: "`job_output/3` reads at most the last 64 KB of a background command's or monitor's output from Claude's own file, /tmp/claude-<uid>/<project>/<session>/tasks/<task id>.output, kept inside that folder by name and by real path, and writes nothing."
- id: ontic.harness.claude.req.effort_hidden_always_load
  priority: must
  statement: "A Claude launch passes `--effort <level>` when the session names a level, and `--settings` with `skillOverrides` set to off for every skill in `config :ontic, :hidden_skills` (pane-kit, relay, pathfinder). The session's MCP config gives the `ontic` server `\"alwaysLoad\": true`, so Ontic's tools are in the prompt from the first turn and a first Ontic call needs no ToolSearch. The recorded probe (test/fixtures/claude/probe_ow_base.jsonl and probe_ow_hide.jsonl, Claude Code 2.1.337 on haiku) proves both: with the same --settings the three skills leave `initialize`'s commands and `system/init`'s skills, and with alwaysLoad the turn calls the MCP tool with no ToolSearch first, one API call shorter and 490 prompt tokens lighter on the first call."
- id: ontic.harness.claude.req.code_mode
  priority: must
  statement: "While `config :ontic, :claude_code_mode` is true, the default, a Claude launch whose built-in tools are on carries `env.CLAUDE_CODE_EXPERIMENTAL_CODE_MODE: \"1\"` in the same `--settings` JSON as `skillOverrides`, for chats, workers and helpers alike, and its instructions add the house line to batch independent calls into one script; false drops both. `claude -p` reads Code Mode only from `--settings`, never from the process env. The probe through Ontic's own launch path (test/fixtures/claude/probe_cm_activation.jsonl, Claude Code 2.1.345 on Sonnet 5.5) shows the model holds REPL and Poll as its tools while `system/init` still lists the built-in ones."
- id: ontic.harness.claude.req.code_mode_inner_calls
  priority: must
  statement: "Claude's stream never carries a Code Mode script's REPL call. Each call the script makes comes as a synthetic assistant message (model `<synthetic>`) with its own tool_use, id `toolu_cc_...`, then a user tool_result, so `handle_line/2` gives a `tool_started` and a `tool_updated` for each, as for a direct call (test/fixtures/claude/probe_cm_floor.jsonl). The session JSONL keeps the REPL call with its `code`, and each inner call as a virtual record whose `ranByToolUseId` names the script, so a turn read back from storage holds the script and the calls it made. There an inner call's result has empty content and its output in `toolUseResult`, in the tool's own shape: `stdout` and `stderr` for Bash, `file.content` for Read, the text or text blocks for an MCP tool, nothing for an image, and the whole map, as JSON, for any other tool. The script's result wraps what it returned in `<repl-output>` framing beside `toolUseResult.result`: `History.Claude` reads each call's output from `toolUseResult`, the script's as what it returned, and gives each inner call the script's id as `script_id` (probe_cm_transcript.jsonl)."
- id: ontic.harness.claude.req.code_mode_floor
  priority: must
  statement: "Every call inside a Code Mode script meets the floor as a direct call does: Claude sends the PreToolUse callback for it under its own tool-use id (probe_hook_callback_cm.jsonl), and in ask mode Claude sends `can_use_tool` for it with that id, which becomes the same `approval_requested`. In an ask-me session the recorded delete outside the working folders inside a script opens the same tool hold, class delete, as the recorded direct delete, and the script's allowed command runs (probe_cm_floor.jsonl beside probe_cm_direct.jsonl). In Run free the gate holds neither (ontic.runtime.floor.run_free_no_floor)."
- id: ontic.harness.claude.req.gate_callback
  priority: must
  statement: "The handshake's `initialize` registers one PreToolUse callback, `ontic_gate`, with the matcher `Bash|Monitor|PowerShell|CronCreate|ScheduleWakeup|mcp__(?!ontic__).*`. Before each matching call Claude sends a `control_request` of subtype `hook_callback` with the tool, its input, its tool-use id and the shell's directory, in every permission mode, for a Code Mode script's and a subagent's calls too (test/fixtures/claude/probe_hook_callback.jsonl and probe_hook_callback_cm.jsonl, Claude Code 2.1.357 on haiku). Ontic answers it at once, in the session's own process, from `Gate.answer/2`, the check `POST /gate` makes: `{}` when the gate allows, so Claude's own permission flow goes on (with the hint of `Gate.schedule_hint/1` as `additionalContext` for a schedule), and `permissionDecision: deny` with the gate's reason when it denies or holds. When the gate raises or exits, a session running free is answered `{}` and an ask-me session is answered deny with \"Ontic's gate could not check this call, so it did not run.\" The callback needs no binary, file, HTTP call or profile setting. A Claude that stops sending it shows up in the cross-check's warning (ontic.runtime.floor.unguarded_ends_session)."
- id: ontic.harness.claude.req.ontic_tools_wire_names
  priority: must
  statement: "Claude lists Ontic's tools as `mcp__ontic__<wire name>` and calls them by it (ontic.tools.wire_names), so a Claude agent sees the same tool names it saw before the wire names and the same ones agy and Codex see. The probe test/fixtures/claude/probe_ag_ontic_tools.jsonl, through Ontic's own launch path on Claude Code 2.1.339, proves it: `system/init` lists only names that match ^[a-zA-Z0-9_-]{1,64}$, and ontology_search completes."
- id: ontic.harness.claude.req.handshake_reports
  priority: must
  statement: "The reply to `initialize` gives one `commands` event with Claude's commands, and Ontic sends `mcp_status` at once, before any prompt. Its reply gives `mcp_status` with each server's status (connected, failed, needs-auth, pending), tool count and error, and when `ontic` failed the session gets a notice naming it and ends before its first prompt. Each `system/init` that changes a server's status gives `mcp_status` again, even when the handshake's reply never came, and a server that turns connected drops its last error, and `command(:mcp_status, state)` sends another request (ontic.harness.claude.req.mcp_refresh). A prompt goes as one string, so a leading `/name` dispatches; probe S3 (test/fixtures/claude/probe_s3_two_block_turn1.jsonl) recorded that Claude reads a two-block message, `/bruh` then `<ontic-context>`, as plain text, and probe_s3_slash_turn1.jsonl that `/bruh` alone dispatched."
- id: ontic.harness.claude.req.mcp_refresh
  priority: must
  statement: "Session Info's refresh, `command(:mcp_status, state)`, is refused with `{:error, :not_ready}` until `initialize` has answered, and once sent it rides its own request purpose, apart from the handshake's. Its reply replaces the session's server list with the servers it names and reports them, and never ends the session, even when `ontic` reads failed. A full handshake reply replaces the list the same way, while `system/init` keeps updating only the servers it lists. The first `system/init` marks the handshake's moment past, so a handshake reply that lands after it reports and never ends the session."
- id: ontic.harness.claude.req.wake_quiet
  priority: must
  statement: "A user record whose whole trimmed text is one `<task-notification>...</task-notification>`, the prompt Claude writes when background work wakes it, still starts a turn in `History.Claude.read/1` and `window/3`, since the session numbered that turn, but reads as `%{role: :user, text: \"\", wake: summary}` with the `<summary>` text, so no page draws its XML. A prompt that only mentions the tag is a prompt. `subagent/3` drops wake records."
- id: ontic.harness.claude.req.compaction
  priority: must
  statement: "A `compact_boundary` system record, live (`compact_metadata`) or stored (`compactMetadata`), gives `compacted` with its uuid, its trigger (`:auto` or `:manual`) and the tokens before it, and after it where the record has them. A live one without a uuid says that its id is made up (ontic.runtime.session.req.context_fill). A stored one reads as `%{role: :compaction}` with the tokens the next reply started with (input plus cache read plus cache creation) and whether an `isCompactSummary` record follows, which stays out of the conversation. `History.Claude.compaction/2` and `History.Claude.call/2` scan backward over chunked preads via `Ontic.Harness.History.OffsetIndex`, decoding only matching lines, and answer `{:error, :gone}` when the file keeps none. `History.Claude.compactions/1` reads the whole file for all of them, each with its id, time, cause and tokens and never its summary (ontic.runtime.session.req.compactions_backfill)."
- id: ontic.harness.claude.req.subagent_model
  priority: must
  statement: "A subagent names the model it runs on: live, the first assistant line carrying its `parent_tool_use_id` gives one `work_updated` with `model`, and until then the Agent call's own `model` input (sonnet, opus, haiku, fable) stands for it; stored, each Agent call's `subagent_meta` takes the model its subagent's first reply names, read from the first 64 KB of `agent-<id>.jsonl` through `Subagent.contained_file/3`. Claude's Agent tool takes no effort, so a Claude subagent names none."
- id: ontic.harness.claude.req.ask_user_question
  priority: must
  statement: "`can_use_tool` for AskUserQuestion is the first check in every mode, ahead of Ontic's tools, Run free and the gate's answers (probe test/fixtures/claude/probe_q1_ask_user_question.jsonl, recorded under bypassPermissions): it opens one question hold through the gate's `question/2` and becomes one `approval_requested` with `kind: :question` and the questions. The owner's answers allow the call with `updatedInput.answers` keyed by each question's words, a pick-any question's labels joined with \", \"; a dismissal or any other answer denies it with \"the owner dismissed the question.\". Two questions with the same words are denied before any hold opens. No hook Ontic installs decides on AskUserQuestion."
```

```spec-scenarios
- id: ontic.harness.claude.scn.argv_new_ask
  covers:
    - ontic.harness.claude.req.argv
  given:
    - "triage-pm at v4 with model sonnet, permission ask and profile work"
    - "a claude-profiles registry copy in tmp mapping work to <tmp>/claude-work"
    - "a new session whose chosen id is 0193f1c2-7a4e-7b10-9c3d-5e6f7a8b9c0d"
  when:
    - "`Harness.Claude.argv/1` runs for the launch"
  then:
    - "the executable is the absolute path of the agent shim named claude and not `cl`"
    - "argv holds `-p`, `--input-format stream-json`, `--output-format stream-json`, `--verbose`, `--include-partial-messages`, `--replay-user-messages`, `--model sonnet`, `--strict-mcp-config`, `--mcp-config` with the session's config path, `--append-system-prompt` with v4's instructions, `--session-id 0193f1c2-7a4e-7b10-9c3d-5e6f7a8b9c0d` and `--permission-mode default --permission-prompts host --permission-prompt-tool stdio`"
    - "argv holds no `--resume` and no `bypassPermissions`, and the env sets CLAUDE_CONFIG_DIR to <tmp>/claude-work"
- id: ontic.harness.claude.scn.callback_answers
  covers:
    - ontic.harness.claude.req.gate_callback
  given:
    - "the recorded ask-me turn and the recorded run-free Code Mode script, each with an allowed and a refused Bash call, an allowed and a refused call to a mounted MCP server, and a call to Ontic's own server"
  when:
    - "the module writes its handshake, then reads each recorded `hook_callback`"
  then:
    - "the handshake is the recorded one; each callback gets the recorded answer, `{}` or a deny with the gate's reason, and Claude sent none for Ontic's own tool"
- id: ontic.harness.claude.scn.callback_gate_fails
  covers:
    - ontic.harness.claude.req.gate_callback
  given:
    - "a gate that raises on Bash calls and exits on MCP calls"
  when:
    - "Claude sends the recorded callbacks to a run-free session and to an ask-me session"
  then:
    - "every callback is answered: `{}` in the run-free session, and a deny that says the gate could not check the call in the ask-me one"
- id: ontic.harness.claude.scn.argv_resume_run_free
  covers:
    - ontic.harness.claude.req.argv
  given:
    - "a worker session on Claude personal with permission run_free and harness session id 7c1d0e2a-0b4f-4e8a-9d61-2f3b4c5d6e7f"
  when:
    - "`Harness.Claude.argv/1` runs for a resume"
  then:
    - "argv holds `--resume 7c1d0e2a-0b4f-4e8a-9d61-2f3b4c5d6e7f`, `--allow-dangerously-skip-permissions`, `--permission-mode bypassPermissions` and `--permission-prompt-tool stdio`, and holds no `--session-id` and no `--permission-prompts`"
- id: ontic.harness.claude.scn.config_file_reference
  covers:
    - ontic.harness.claude.req.mcp_config_file
  given:
    - "triage-pm with mcpd mounts [mcpd], the session bearer ontic_test_tok_A1, and config recording that Claude expands `${ONTIC_MCP_TOKEN}`"
  when:
    - "the launch writes the session's MCP config"
  then:
    - "the file sits under the state root's mcp directory with mode 0600, its servers are exactly ontic and mcpd, and ontic's URL ends in /mcp on the agent endpoint"
    - "the file holds `${ONTIC_MCP_TOKEN}` and not ontic_test_tok_A1, and no argv element contains ontic_test_tok_A1"
- id: ontic.harness.claude.scn.config_file_deleted
  covers:
    - ontic.harness.claude.req.mcp_config_file
  given:
    - "a session whose config records that Claude does not expand environment references, so its MCP config file holds the bearer ontic_test_tok_B2"
  when:
    - "the session ends as idle"
  then:
    - "the config file no longer exists and no argv element of the launch contained ontic_test_tok_B2"
- id: ontic.harness.claude.scn.text_tool_turn
  covers:
    - ontic.harness.claude.req.stream_events
  given:
    - "the C2 fixture turn_text_tool.jsonl: system/init, a Bash tool use in message msg_011Chi7QNrhf6W5ZvFZApNCz, partial text C2-ALPHA in message msg_011Chi7QXSdtHAJ2VgtJQ83z, the finished messages, and a result with 4 input tokens, 99 output tokens, 28601 cache-read tokens and this turn's cost 0.00608131"
  when:
    - "each line goes through `Harness.Claude.handle_line/2` in order"
  then:
    - "the events are session_started with the fixture's session id, tool_started for Bash, message_done for the tool message, a text_delta with the text message's id, message_done for it, usage with input 4, output 99, cache_read 28601 and cost_usd 0.00608131, then turn_done with stop end_turn"
- id: ontic.harness.claude.scn.unknown_line_type
  covers:
    - ontic.harness.claude.req.stream_events
  given:
    - "a running turn and the line {\"type\":\"x_future_event\",\"n\":1}"
  when:
    - "the line goes through `Harness.Claude.handle_line/2`"
  then:
    - "it yields no event and no reply, and the next fixture line still yields its event"
- id: ontic.harness.claude.scn.ask_allow_once
  covers:
    - ontic.harness.claude.req.can_use_tool
  given:
    - "an ask-mode session and the S0b fixture control_request req_7 of subtype can_use_tool for Bash with the command `rm -rf build`"
  when:
    - "the line is handled, the owner allows it from the phone, and the desktop page sends allow for req_7 a second later"
  then:
    - "one approval_requested event carries request id req_7, tool Bash and a summary holding `rm -rf build`"
    - "Claude's stdin got exactly one control_response, with request id req_7 and behavior allow"
- id: ontic.harness.claude.scn.ask_deny_with_note
  covers:
    - ontic.harness.claude.req.can_use_tool
  given:
    - "an ask-mode session with an open can_use_tool request req_9 for Write on /Users/example/notes.md"
  when:
    - "the owner denies it with the note \"not that file\""
  then:
    - "Claude's stdin got one control_response with request id req_9, behavior deny and a message holding \"not that file\""
- id: ontic.harness.claude.scn.ontic_tool_not_asked
  covers:
    - ontic.harness.claude.req.ontic_tools_run_free
  given:
    - "an ask-mode session and a control_request req_11 of subtype can_use_tool for mcp__ontic__ontology_search"
  when:
    - "the line is handled"
  then:
    - "Claude's stdin got one control_response for req_11 with behavior allow, and no approval_requested event and no hold row exist for it"
- id: ontic.harness.claude.scn.stop_then_redirect
  covers:
    - ontic.harness.claude.req.interrupt
  given:
    - "a running turn 3 on harness session id 7c1d0e2a-0b4f-4e8a-9d61-2f3b4c5d6e7f and the S0b interrupt fixture"
  when:
    - "the session sends `:cancel`, the fixture's result for the interrupted turn arrives, and the owner then sends \"Use the staging board instead.\""
  then:
    - "stdin got one control_request of subtype interrupt, turn 3 ends with turn_done and stop cancelled, no turn_failed is emitted, and the new prompt goes to the same OS process with no second launch"
- id: ontic.harness.claude.scn.e2e_mcp_set
  covers:
    - ontic.harness.claude.req.mcp_set_exact
  given:
    - "an e2e release on homebox, the cheapest Claude model, and an agent whose definition mounts mcpd, running on a profile whose account has the claude.ai Gmail and Slack connectors"
  when:
    - "the first message starts the session"
  then:
    - "system/init lists exactly ontic and mcpd, and no server whose name starts with claude.ai"
- id: ontic.harness.claude.scn.connector_denied
  covers:
    - ontic.harness.claude.req.foreign_server_ends_session
  given:
    - "a definition mounting mcpd and a fixture whose system/init lists ontic, mcpd and \"claude.ai Gmail\", followed by an assistant tool_use line for mcp__claude_ai_Gmail__send_message"
  when:
    - "the lines go through the session with a stub gate"
  then:
    - "the session is still live, the thread shows the warning line naming claude.ai Gmail, the stub gate got the send_message call with claude.ai Gmail in the session's foreign set and denied it, and the record lists claude.ai Gmail"
- id: ontic.harness.claude.scn.unlisted_mount_denied
  covers:
    - ontic.harness.claude.req.foreign_server_ends_session
  given:
    - "a definition with no mcpd mounts and a fixture whose system/init lists ontic and mcpd"
  when:
    - "the init line goes through the session"
  then:
    - "the session is still live, mcpd is in the session's foreign set, and the thread shows the warning line naming mcpd"
- id: ontic.harness.claude.scn.quota_with_reset
  covers:
    - ontic.harness.claude.req.limit_ends_turn
  given:
    - "a session on Claude work in turn 2, the synthetic quota result fixture shaped like S0b's records, and a fake agent-usage that prints a reset time of 2026-12-04T15:00:00Z for claude work"
  when:
    - "the quota result line is handled"
  then:
    - "turn 2 ends with turn_failed, reason quota and reset_at 2026-12-04T15:00:00Z, no turn_done follows, no prompt is written after it, and the session's record shows end reason quota and reset_at 2026-12-04T15:00:00Z"
- id: ontic.harness.claude.scn.login_expired
  covers:
    - ontic.harness.claude.req.limit_ends_turn
  given:
    - "a session on Claude k3 and the S0b login-expired result fixture"
  when:
    - "the line is handled"
  then:
    - "the turn ends with turn_failed, reason login_expired and reset_at nil, and the session's record shows end reason login_expired"
- id: ontic.harness.claude.scn.agent_usage_broken
  covers:
    - ontic.harness.claude.req.usage_failure
  given:
    - "a fake agent-usage that exits 1 and prints \"Traceback (most recent call last)\""
    - "a session on Claude work and the synthetic quota result fixture"
  when:
    - "the quota result line is handled"
  then:
    - "`Ontic.Usage` returned an error, the turn ends with turn_failed, reason quota and reset_at nil, and the session's end reason is quota, not crashed"
- id: ontic.harness.claude.scn.agent_usage_no_reset
  covers:
    - ontic.harness.claude.req.usage_failure
  given:
    - "a fake agent-usage that exits 0 with JSON that has no reset time for claude work"
  when:
    - "a quota result line is handled for a session on Claude work"
  then:
    - "the turn ends with turn_failed, reason quota and reset_at nil"
- id: ontic.harness.claude.scn.crash_mid_turn
  covers:
    - ontic.harness.claude.req.exit_classified
  given:
    - "a turn that streamed two text_delta events and then a process exit with status 137, an empty stderr tail and no result line"
  when:
    - "the session handles the exit"
  then:
    - "the turn ends with turn_failed and reason crashed, and no turn_done exists for it"
- id: ontic.harness.claude.scn.login_text_on_exit
  covers:
    - ontic.harness.claude.req.exit_classified
  given:
    - "a turn whose process exits with status 1, no result line, and a stderr tail holding the login-expired text from the S0b fixture"
  when:
    - "the session handles the exit"
  then:
    - "the turn ends with turn_failed and reason login_expired"
- id: ontic.harness.claude.scn.beam_kill_resume
  covers:
    - ontic.harness.claude.req.resume_after_kill
  given:
    - "an e2e release on homebox and a Claude session on the cheapest model whose turn is running `sleep 20` through Bash"
  when:
    - "the BEAM gets SIGKILL and launchd starts the release again"
  then:
    - "the relaunch argv holds `--resume` with the session's harness session id and the same CLAUDE_CONFIG_DIR, the session receives \"Ontic restarted during your last turn. Continue where you left off.\", and the turn finishes with turn_done"
    - "the session never has end reason host_restarted, no session with a handoff_from_id pointing at it exists, its pointer names the id the resumed system/init reported, and its history holds the messages from before the kill"
- id: ontic.harness.claude.scn.resumable_follows_file
  covers:
    - ontic.harness.claude.req.resumable_needs_file
  given:
    - "a session whose pointer names home <tmp>/claude-personal and id 7c1d0e2a-0b4f-4e8a-9d61-2f3b4c5d6e7f, with its JSONL present under that home"
  when:
    - "`Harness.Claude.resumable?/1` is asked, then the JSONL is deleted and it is asked again"
  then:
    - "the first answer is true and the second is false"
- id: ontic.harness.claude.scn.history_ignores_home
  covers:
    - ontic.harness.claude.req.history_pointer_home
  given:
    - "HOME set to <tmp>/h, with <tmp>/h/.claude/projects holding a JSONL for session S whose text is DECOY-HOME"
    - "a pointer with home <tmp>/p/claude-k3 and id S, whose JSONL holds the text REAL-POINTER"
  when:
    - "History.Claude reads the pointer"
  then:
    - "the messages hold REAL-POINTER and none holds DECOY-HOME"
- id: ontic.harness.claude.scn.history_refuses_bad_pointer
  covers:
    - ontic.harness.claude.req.history_pointer_home
  given:
    - "a pointer with no home, a pointer with home claude-k3 (relative), a pointer with home <tmp>/p/claude-k3 and no id, a pointer with home <tmp>/p/claude-k3 whose JSONL was deleted, and a pointer whose home <tmp>/p/../p/claude-k3 holds its JSONL"
  when:
    - "History.Claude reads or locates each"
  then:
    - "the first three return an error naming what is missing without opening any file, the fourth returns {:error, :gone}, and the fifth finds its file"
- id: ontic.harness.claude.scn.history_ids_match_stream
  covers:
    - ontic.harness.claude.req.history_message_ids
  given:
    - "the C2 fixture pair for one turn: the stream-json lines with assistant messages msg_011Chi7QNrhf6W5ZvFZApNCz and msg_011Chi7QXSdtHAJ2VgtJQ83z, and the JSONL Claude wrote for that turn"
  when:
    - "the stream lines go through handle_line and History.Claude reads the JSONL"
  then:
    - "history returns msg_011Chi7QNrhf6W5ZvFZApNCz before msg_011Chi7QXSdtHAJ2VgtJQ83z, both ids equal the message ids on the stream's text_delta and message_done events, and the Bash call in msg_011Chi7QNrhf6W5ZvFZApNCz carries the input command echo C2-ALPHA and the output C2-ALPHA"
- id: ontic.harness.claude.scn.version_recorded
  covers:
    - ontic.harness.claude.req.binary_version
  given:
    - "a fixture session whose start reports Claude version 2.1.337"
  when:
    - "the session starts"
  then:
    - "its sessions row has binary_version 2.1.337"
- id: ontic.harness.claude.scn.canary_writes_no_prompt
  covers:
    - ontic.harness.claude.req.canary_model_free
  given:
    - "a fake claude in test/support/bin that records its argv and stdin and replays the S0b canary reply"
  when:
    - "`Ontic.Canary.run(:claude)` runs"
  then:
    - "the recorded argv holds `--print` and `--no-session-persistence`, stdin holds exactly a control_request initialize followed by a control_request mcp_status and no line of type user, and the fake process has exited when run returns"
- id: ontic.harness.claude.scn.canary_newer_version_matches
  covers:
    - ontic.harness.claude.req.canary_matches_recording
  given:
    - "the recording from 2.1.337 and a reply from 2.1.340 with the same subtypes and keys, different server statuses and one added key"
  when:
    - "the canary compares them"
  then:
    - "the result is a match that reports version 2.1.340"
- id: ontic.harness.claude.scn.canary_missing_key_drifts
  covers:
    - ontic.harness.claude.req.canary_matches_recording
  given:
    - "the recording from 2.1.337 and a reply whose mcp_status response lacks the mcpServers key"
  when:
    - "the canary compares them"
  then:
    - "the result is drift naming mcp_status and mcpServers"
- id: ontic.harness.claude.scn.canary_silent_drifts
  covers:
    - ontic.harness.claude.req.canary_matches_recording
  given:
    - "a canary timeout of 2 seconds and a fake claude that reads stdin and never answers"
  when:
    - "`Ontic.Canary.run(:claude)` runs"
  then:
    - "it returns no_answer naming the seconds it waited, and no drift, within the timeout plus a second, and the fake process is gone"
- id: ontic.harness.claude.scn.canary_cache_hourly
  covers:
    - ontic.harness.claude.req.canary_hourly
  given:
    - "an empty cache and a fake Claude shim that records path resolutions and launches a fake binary that records each start"
  when:
    - "the refresher checks at boot and hourly for 23 hours, then checks after the executable is replaced at the same path"
    - "the refresher checks after the shim is replaced and again one second before and at the 24-hour boundary"
  then:
    - "the binary is probed at boot, after each replacement and at the 24-hour boundary, and latest returns the result of the last probe"
    - "only boot, shim replacement and the 24-hour boundary invoke the shim to resolve the binary's path"
- id: ontic.harness.claude.scn.nightly_drift_opens_item
  covers:
    - ontic.harness.claude.req.nightly_drift_item
  given:
    - "a fake canary that returns drift naming mcp_status and mcpServers on version 2.1.341, and the recording file's checksum"
  when:
    - "`Ontic.Jobs.ProtocolCanary` performs"
  then:
    - "one open pending item of kind protocol_drift names claude, 2.1.341, mcp_status and mcpServers, and the recording's checksum is unchanged"
- id: ontic.harness.claude.scn.card_says_which
  covers:
    - ontic.harness.claude.req.nightly_drift_item
  given:
    - "a Codex that gave no answer, then one whose reply differs, each with no version"
  when:
    - "the card is kept for each result, and then a probe passes"
  then:
    - "it reads 'Codex did not start' with the reason, then 'Codex changed how it talks to Ontic', never 'unknown', one card is open at a time, and the pass settles it"
- id: ontic.harness.claude.scn.check_again_settles
  covers:
    - ontic.harness.claude.req.check_again
  given:
    - "an open card for Codex on two pages"
  when:
    - "the owner taps Check again, the check fails, and a second one passes after the page closed"
  then:
    - "both pages show Checking, a second tap starts no check, the failure keeps the card, and the pass settles it"
- id: ontic.harness.claude.scn.nightly_match_is_quiet
  covers:
    - ontic.harness.claude.req.nightly_drift_item
  given:
    - "a fake canary that returns a match, and the release's Oban cron config"
  when:
    - "`Ontic.Jobs.ProtocolCanary` performs and the test reads the cron entries"
  then:
    - "no pending item of kind protocol_drift exists, and the cron config schedules Ontic.Jobs.ProtocolCanary once a day"
- id: ontic.harness.claude.scn.drift_two_nights
  covers:
    - ontic.harness.claude.req.drift_item_once
  given:
    - "an open protocol_drift item for Claude from the night before and a fake canary that still returns drift"
  when:
    - "`Ontic.Jobs.ProtocolCanary` performs"
  then:
    - "exactly one open protocol_drift item for Claude exists"
- id: ontic.harness.claude.scn.fixtures_clean
  covers:
    - ontic.harness.claude.req.fixtures_scanned
  given:
    - "the committed files under test/fixtures/claude, and a copy of them in tmp with one file holding a fake key in a shape the built-in scanner flags"
  when:
    - "the gates-host fixture scan runs over each"
  then:
    - "the committed fixtures scan with no finding, and the run over the tmp copy fails naming the planted file"
- id: ontic.harness.claude.scn.e2e_ontology_search
  covers:
    - ontic.harness.claude.req.ontology_search_e2e
  given:
    - "an e2e release on homebox with a seeded fact on Support triage, and a Claude session on the cheapest model"
  when:
    - "the session is asked \"Call ontology.search for Support triage and reply with the first fact ref.\""
  then:
    - "the stream shows tool_started for mcp__ontic__ontology_search followed by tool_updated with status completed, and no tool_updated with status failed for that call"
- id: ontic.harness.claude.scn.wake_turn_by_agent
  covers:
    - ontic.harness.claude.req.work_after_result
  given:
    - "the probe CL2 recording: background subagent aee770b8445b9b2b7 sleeps, the parent's result arrives, the subagent is stopped, and Claude runs a second turn of its own"
  when:
    - "the recording is replayed through the module with the owner's one prompt"
  then:
    - "the events run session_started, work_started for aee770b8445b9b2b7 with its description, subagent type and background flag, the first turn_done, work_done stopped, turn_started by agent and the second turn_done; the subagent's background shell gives job_started for b00ghe8d3 with kind local_bash and job_done on its notification, and none of the subagent's messages becomes an event"
- id: ontic.harness.claude.scn.background_jobs
  covers:
    - ontic.harness.claude.req.background_jobs
  given:
    - "a background monitor that Claude reported with task_started"
  when:
    - "a task snapshot drops that id, followed by a task_notification for the same id"
  then:
    - "the snapshot emits one job_done, adds no new jobs, and the notification emits nothing"
- id: ontic.harness.claude.scn.child_approval_after_result
  covers:
    - ontic.harness.claude.req.work_after_result
  given:
    - "the probe CL5 recording on an ask-mode session, with the answer to the subagent's Bash request moved after the parent's result"
  when:
    - "the owner allows the request once the parent's turn has ended"
  then:
    - "approval_requested carries work_id a96f1baedc814a908; after the parent's turn_done the session is waiting with no turn; Claude's stdin gets one control_response allowing that request; work_done, turn_started by agent and its turn_done follow; the turns rows read 1 by owner and 2 by agent"
- id: ontic.harness.claude.scn.probe_ontic_tools
  covers:
    - ontic.harness.claude.req.ontic_tools_wire_names
  given:
    - "the recorded Claude probe, where a run-free session told to call ontology_search for Support triage ran it"
  when:
    - "Claude's lines replay through Ontic.Harness.Claude"
  then:
    - "system/init lists mcp__ontic__ontology_search, and every Ontic tool name there matches ^[a-zA-Z0-9_-]{1,64}$"
    - "the turn's one Ontic call is mcp__ontic__ontology_search, read as ontology.search, and it ends completed"
```

```spec-verification
- kind: tagged_tests
  covers:
    - ontic.harness.claude.req.code_mode
    - ontic.harness.claude.req.code_mode_inner_calls
    - ontic.harness.claude.req.code_mode_floor
    - ontic.harness.claude.req.models_catalog
    - ontic.harness.claude.req.fast_mode
    - ontic.harness.claude.req.wake_quiet
    - ontic.harness.claude.req.compaction
    - ontic.harness.claude.req.subagent_model
    - ontic.harness.claude.req.ask_user_question
    - ontic.harness.claude.req.usage_windows
    - ontic.harness.claude.req.handshake_reports
    - ontic.harness.claude.req.mcp_refresh
    - ontic.harness.claude.req.image_content
    - ontic.harness.claude.req.ontic_tools_wire_names
    - ontic.harness.claude.req.effort_hidden_always_load
    - ontic.harness.claude.req.argv
    - ontic.harness.claude.req.mcp_config_file
    - ontic.harness.claude.req.stream_events
    - ontic.harness.claude.req.can_use_tool
    - ontic.harness.claude.req.gate_callback
    - ontic.harness.claude.req.ontic_tools_run_free
    - ontic.harness.claude.req.interrupt
    - ontic.harness.claude.req.next_step
    - ontic.harness.claude.req.mcp_set_exact
    - ontic.harness.claude.req.foreign_server_ends_session
    - ontic.harness.claude.req.limit_ends_turn
    - ontic.harness.claude.req.usage_failure
    - ontic.harness.claude.req.exit_classified
    - ontic.harness.claude.req.resume_after_kill
    - ontic.harness.claude.req.resumable_needs_file
    - ontic.harness.claude.req.history_pointer_home
    - ontic.harness.claude.req.history_message_ids
    - ontic.harness.claude.req.binary_version
    - ontic.harness.claude.req.canary_model_free
    - ontic.harness.claude.req.canary_matches_recording
    - ontic.harness.claude.req.canary_hourly
    - ontic.harness.claude.req.nightly_drift_item
    - ontic.harness.claude.req.drift_item_once
    - ontic.harness.claude.req.check_again
    - ontic.harness.claude.req.fixtures_scanned
    - ontic.harness.claude.req.ontology_search_e2e
    - ontic.harness.claude.req.work_after_result
    - ontic.harness.claude.req.subagent_transcript
    - ontic.harness.claude.req.workflow_agents
    - ontic.harness.claude.req.job_output
```
