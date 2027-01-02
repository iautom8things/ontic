# Codex harness over app-server

`Ontic.Harness.Codex` runs a session for any agent whose definition picks Codex. It drives `codex app-server` (codex-cli 0.174.0, labelled experimental) over stdio JSON-RPC. Ontic launches it through the codex agent shim by absolute path, with `CODEX_HOME` set to the chosen profile's home from the codex-profiles registry, so the shim's secret-env scrub and hook checks apply. The protocol module comes from `codex app-server generate-json-schema`, pinned in priv/codex_schema. A CI contract test holds every request Ontic writes and every recorded fixture to that schema. A model-free canary, `initialize` plus a diff of a fresh schema against the pinned one, catches an upgraded binary in `ontic-ship`, /healthz and the nightly drift job (04b T6). Brain v1's Codex adapter targets app-server 0.101 with the wrong keys and methods, so nothing is ported from it (02).

The module implements the `Ontic.Harness` behaviour (03 §5.2) and is reached only from the Session process that `Runtime.start_session/2` starts. A new session sends `thread/start`; a returning one sends `thread/resume` with its stored thread id. Every thread runs `approvalPolicy: untrusted`: under sandbox danger-full-access, 0.173 asks nothing with `on-request` (the G1 live proof and a probe on 0.173.0), while with `untrusted` it asks before every command outside its known-safe read-only list, every `apply_patch` and every MCP tool call. With ask, each `item/*/requestApproval` server request becomes an ask hold behind the approval object and stays unanswered until the owner decides, unless a session allowance already covers it. With run free, Ontic answers each request from the gate. Stop sends `turn/interrupt`. Usage comes from `thread/tokenUsage/updated`. A usage limit ends the turn as quota with the reset time from the error or from `agent-usage --tool codex`, and an expired login ends it as login_expired.

Codex reaches only Ontic's MCP server and the definition's mcpd mounts. `-c mcp_servers.ontic.url=...` points at /mcp on the agent endpoint, `bearer_token_env_var` names `ONTIC_MCP_TOKEN` so the token never enters argv, every other server in the profile home gets `enabled=false`, and each mount's server is pointed at mcpd's URL from Ontic's config, as Claude's and Antigravity's mounts are. Before the first prompt, the MCP-set check compares the servers Codex reports for the thread with the definition (04a T1). An extra one, codex_apps connectors included, keeps the session running with its tools denied at the gate and a warning line in the thread. Codex runs with no OS write fence (sandbox danger-full-access, the owner's ruling of 2026-12-04 that the floor never gates file writes), so `git push`, `mix deps.get` and writes outside the worktree all work. In ask-me the gate sees a delete outside the allowed roots when Codex asks to run it, and the owner decides it there.

The page reads past turns from Codex's own storage: the rollout file under the pointer's `CODEX_HOME`, never a hard-coded ~/.codex. S0c found app-server's `thread/read`, but 0.173 writes the same thread items into the rollout as `item_completed` records with the live stream's item ids, so the reader gets what `thread/read` would without starting a process, as `Ontic.Harness`'s `history/1` requires. Agents read the same rollout through `conversations.read`, which opens it and answers it as stored (ontic.decision.raw_transcripts). Events carry Codex item ids, so a page that reconnects mid-turn shows each message once (04a T21), and locking the phone mid-turn loses nothing (04e M7). A message sent while a turn runs waits for the turn's end (reading 12). A BEAM kill takes the codex process group with it, and Recovery resumes the thread by id. Native Codex carries Ontic's own session-only hook, which posts each call to `POST /gate`. A legacy thread has no hook of Ontic's: the gate checks a call when Codex asks about it. A hook runs before Codex starts an item and asks about it, under the same item id, so Ontic answers a request for a call a hook already took through the gate from that check.

Two stages advance this subject. S0c, on day 1, lands no code here: it records the generated schema, the approval and token-usage messages, the quota error and its reset time under each `CODEX_HOME`, whether a thread read call exists, whether hook processes get the `ONTIC_*` names (including one with TOKEN), whether `apply_patch` reaches PreToolUse, SessionStart support, `git push` and `mix deps.get` inside the fence (moot since the fence was cut), MCP through `-c` with `bearer_token_env_var`, and whether Codex expires old sessions, which the spec forbids for sources. G1 builds the module after C3 and S0c. Its gate is the CI contract and fixtures, the gates-host canary, `make e2e` from the deployed release (the floor, a write outside the worktree and resume after a BEAM kill), the rehearsal on Codex, the PM answering and drafting after a swap on the page, and the lock-phone check. The Session core, `Gate.classify/2`, Recovery's selection of sessions, the quota Retry list and the approval object belong to other subjects; this one owns their Codex side.

Intent: swapping an agent to Codex changes only the harness and model. Answers and drafts still come from the ontology and cite their sources, and the gate applies the same mode's floor it applies on Claude: none for shell and tool calls in Run free, the irreversible kinds held in ask-me. Profile domains follow 07-review-answers.md: Codex work is work, team and personal are personal. The triage PM keeps the work profile on Codex, since only work profiles carry the Jira mount.

```spec-meta
id: ontic.harness.codex
kind: integration
status: draft
summary: "Harness.Codex drives codex app-server over stdio JSON-RPC against the schema pinned in priv/codex_schema, with a contract test and a canary that diffs the generated schema. It starts and resumes threads, runs every thread with approvalPolicy untrusted, maps item requestApproval to ask holds under ask (Allow once, Allow for this session when the gate allows the call, Deny; never a for-session decision to Codex) and to the gate's answer under run free, interrupts turns and reads usage from thread/tokenUsage/updated; quota errors carry the reset time and login errors end the turn as login_expired. MCP reaches only Ontic through -c mcp_servers.ontic with bearer_token_env_var, other servers disabled, and the MCP-set check runs at thread start: an extra server keeps the session running with its tools denied. Codex runs with sandbox danger-full-access and no write fence, so git push and writes outside the worktree work; a delete outside the allowed roots runs in Run free and is held in ask-me. History comes from the thread read or the rollout files; resume after a BEAM kill works; the PM answers and drafts after a swap to Codex."
surface:
  - lib/ontic/harness/codex.ex
  - lib/ontic/harness/history/codex.ex
decisions:
  - ontic.decision.harness_transports
  - ontic.decision.one_launch_path
  - ontic.decision.deny_and_hold
  - ontic.decision.pointers_not_copies
  - ontic.decision.split_endpoints
  - ontic.decision.drafts_in_ontic
  - ontic.decision.domain_rule
  - ontic.decision.test_tiers
  - ontic.decision.friction_floor
  - ontic.decision.raw_transcripts
  - ontic.decision.no_floor_run_free
  - ontic.decision.gate_over_protocol
```

```spec-requirements
- id: ontic.harness.codex.req.models_catalog
  priority: must
  statement: "Once its thread starts, a Codex session sends `model/list` with includeHidden false beside skills/list, under string ids of its own (models-<n>) so the numbered requests a turn sends never shift, and follows nextCursor; the models become a `{:models, %{entries: [...]}}` event (`Codex.model_entries/1`): each model's `model` as its id, labeled by `Ontic.Harness.Models.label/1` (\"GPT-6.2 Sol\", so the composer's switch and runs_on read one name), the reasoningEffort of each supportedReasoningEfforts entry, defaultReasoningEffort, its serviceTiers beside defaultServiceTier as `%{id, name}` tiers and its default tier, the default model first. The picker folds models whose numeric generation is older than the default (or the first versioned model if no default was named). Models without a numeric generation stay current. On work and team every model offers the priority tier named Fast; on personal none does (test/fixtures/codex/probe_models_*.jsonl)."
- id: ontic.harness.codex.req.service_tier
  priority: must
  statement: "A thread's service tier (`threads.service_tier`, nil for the model's default) goes to Codex as `serviceTier` in thread/start, thread/resume and every turn/start (`thread_params/1`, `turn_params/2`) and is left out when nil. A tier change ends the session like a model switch, and the session row keeps the tier that was picked. A resumed Codex thread keeps the tier it last ran at when `serviceTier` is left out, so the next session after a tier change starts fresh with the handoff instead of resuming."
- id: ontic.harness.codex.req.daybreak
  priority: must
  statement: "A model's catalog entry holds the access program Daybreak asks for on that login (`daybreak`, read by `Models.daybreak/3`): the widest Daybreak program in its `availableAccessPrograms.cyber`, daybreakRed before daybreakBlue, and nil unless `daybreakAvailability` is available. A thread with Daybreak on keeps that program (`threads.access_program`, nil while off), the session row keeps the one it ran with, and it goes to Codex as `cyberAccessProgram` on every turn/start, since Codex counts it for the one turn. Off, the field is left out. `daybreakEnabled` is only the choice Codex saves with the thread and grants nothing: thread/start sends it while Daybreak is on, and a resumed thread whose saved choice differs gets one thread/metadata/update, whose refusal changes nothing. Turning it on or off ends the session like a model switch, and the next one resumes the same Codex thread. Codex takes these fields only from a client that sets `experimentalApi` at initialize, as every Ontic session does (asked of 0.174.0, 0.179.0 and 0.180.0). Helpers, workers and side chats never inherit it. A helper has it only when the call that asked for the helper says so (ontic.helpers.daybreak)."
- id: ontic.harness.codex.req.image_content
  priority: must
  statement: "Codex receives each attached raster image as a localImage input at high detail. The live stream and rollout extract imageView and MCP image results for the thread."
- id: ontic.harness.codex.schema_contract
  priority: must
  statement: "priv/codex_schema holds the output of `codex app-server generate-json-schema --experimental` from codex-cli 0.174.0, since every session asks for the experimental API. Every message Harness.Codex writes (`initialize`, `initialized`, `thread/start`, `thread/resume`, `thread/metadata/update`, `mcpServerStatus/list`, `turn/start`, `turn/interrupt`, approval and elicitation answers, and errors for unsupported server requests) validates against that schema, as does every protocol line in the top-level test/fixtures/codex recordings. A message or fixture line that does not validate fails the contract test with its method and the failing field."
- id: ontic.harness.codex.protocol_canary
  priority: must
  statement: "The Codex canary starts `codex app-server` through the shim, sends `initialize` and no turn, so it makes no model call, and runs `generate-json-schema --experimental` into a tmp directory. It holds the fresh `codex_app_server_protocol.schemas.json` to the part of the protocol Ontic uses, never to priv/codex_schema byte for byte, and never stores the fresh bundle where live sessions read the pin. Every message Ontic writes, built by `Ontic.Harness.Codex`'s own builders, validates strictly, and every key it sends is declared under `$ref`, `allOf`, `anyOf` or `oneOf`. Every response, notification and server request field `Ontic.Harness.Codex` reads still exists, `ThreadItem` fields checked per item type, and every enum value it matches on (turn status, MCP runtime and startup status, the startup failure reason, `codexErrorInfo` kinds, the `final_answer` phase, subagent activity kinds, item statuses and change kinds, every handled item type) is still allowed. Additive changes pass: new schema files, methods and notifications Ontic ignores, optional params, fields Codex newly requires on its own messages, and new enum values. A removed method Ontic calls or handles, a sent param the schema no longer declares, a newly required param Ontic omits, a removed read field or a removed matched enum value drifts. The `_meta` of an MCP elicitation request (`codex_approval_kind`, `tool_name`, `tool_params`) is untyped in the schema and out of scope for the canary. It reports ok only when `initialize` answers and the contract holds, and reports drift naming each broken method and field, each listed once and at most 10 with the rest counted as `and N more`. A Codex that does not start, ends early or gives no answer in time is `:no_answer` with the reason, never drift, and after a silent `initialize` the canary does not start it again for the schema. A missing or unreadable bundle is drift, never a crash. `ontic-ship` runs it, /healthz shows its cached result, and the nightly `Ontic.Jobs.ProtocolCanary` raises a `protocol_drift` pending item naming Codex and what broke when it drifts and raises none when it does not."
- id: ontic.harness.probe.req.no_leftovers
  priority: must
  statement: "The model catalog, Codex's `account/read`, `hooks/list` and `config/read` run through `Ontic.Harness.Probe.run/3`, in a process group of their own. A probe that gets no answer ends the whole group at once, and one whose caller is killed first, such as a scan's task at its deadline, is ended by a watcher. The Codex canary ends `generate-json-schema` with its group too. After two failed starts in a row Ontic's own background probes of that program (`background/4`) start nothing for 5 minutes, then twice as long each time, up to an hour. An answer, a changed program file, a restart of Ontic and the owner's Check now, Check again or Refresh models (`retry/0`) end the wait. Sessions and workers never wait, nor do the nightly job and `Ontic.Canary.run/2`."
- id: ontic.harness.codex.launch_profile
  priority: must
  statement: "Native Codex uses the verified binary and default account with an allowlisted environment. On legacy hosts `Launch.build/3` for Codex runs the codex agent shim by absolute path (/Users/example/.local/bin/codex) with `app-server`, never `cx` or a PATH lookup, and sets `CODEX_HOME` to the chosen named profile's `config_dir` from the codex-profiles registry. The profileless default uses the inherited `CODEX_HOME` or ~/.codex as its history home and adds no override to the launch env. No argv element and no file Ontic writes under `CODEX_HOME` holds the MCP token value. The session row records the codex version the binary reports."
- id: ontic.harness.codex.thread_start_resume
  priority: must
  statement: "A session with no stored thread id sends `initialize`, then `thread/start` with the session's cwd and the definition's instructions as developer instructions (`Ontic.Harness.Codex.thread_params/1`), and stores the returned thread id in the session's pointer (harness codex, profile, thread id). A session whose stored thread has a rollout sends `thread/resume` with its id. `resumable?/1` requires `Ontic.Harness.History.Codex.locate/1` to find the thread's rollout. `thread/start` never supplies `config.mcp_servers`. The `<ontic-context>` block goes only into the first prompt of a new thread that does not start with a command (ontic.runtime.session.req.command_turns), so a resumed thread never receives it twice."
- id: ontic.harness.codex.events_normalized
  priority: must
  statement: "Codex notifications become `Ontic.Harness.Event`s. Agent message deltas become `text_delta` and a completed agent message becomes `message_done`, both with the Codex item id as message_id. Command execution, file change and MCP tool call items become `tool_started` (with the item's raw input: a command and its command actions, the changes, the arguments) and `tool_updated` (with its output, capped at 64 KB, and whether the owner declined it) with the item id as call_id, and a completed turn becomes `turn_done`. Command execution, file change and MCP calls to any server other than Ontic's count as gated tool calls for the floor's cross-check. A notification method the module does not know is ignored and the session keeps running. The harness ignores reasoning events that name a turn unless its id matches the active turn. Only summaryTextDelta and the summary of a reasoning item that did not stream yield thinking_delta events. Raw reasoning content stays out."
- id: ontic.harness.codex.one_turn_at_a_time
  priority: must
  statement: "Harness.Codex never writes a `turn/start` while a turn is running on the thread. A message the session hands over during the turn (ontic.runtime.session.req.next_step) is one `turn/steer` with the active threadId, expectedTurnId, message ID and input, written only when the session's turn sequence is the one of the active prompt. It never starts or interrupts a turn. The answer to `turn/steer` does not count as read: `item/started` for a `userMessage` whose `clientId` is the message ID does. A refusal, or the turn's end before that, gives the message back unread. Any other prompt that arrives mid-turn reaches Codex only after the running turn's completion notification, as the next `turn/start` on the same thread."
- id: ontic.harness.codex.approvals_ask_holds
  priority: must
  statement: "Native Codex in Ask uses on-request with user review and checks the effective policy before sending a prompt. In Run free it uses untrusted, and the gate answers each request. Every thread that can ask names `approvalsReviewer: user`, because codex-cli 0.180.0 otherwise reviews its own requests. Each legacy thread runs with `approvalPolicy: untrusted`, the policy under which codex-cli 0.173.0 with sandbox danger-full-access asks before every command outside its known-safe read-only list, every `apply_patch` and every MCP tool call (`on-request` asks nothing there). With permission ask, each `item/*/requestApproval` server request, and each MCP tool-call approval (S0c: `mcpServer/elicitation/request` with `codex_approval_kind: mcp_tool_call`, answered with an `action`), becomes one `approval_requested` event and one ask hold, with the JSON-RPC request left unanswered until a decision, unless a session allowance already covers the call, in which case it is answered accept at once with no hold. Allow once and Allow for this session answer it with a one-time accept, and Deny answers decline; Harness.Codex never sends a for-session or policy-changing decision (`Ontic.Harness.Codex.answer_line/2` writes only accept, decline and cancel). A request for a call to Ontic's own MCP server is answered accept with no hold (reading 3), and one for a server outside the definition's set is answered from the gate. With permission run_free, or gate-answered after the floor narrowed the session, each request is answered with no hold object: accept or decline from the verdict the gate recorded for the same item id when a hook checked it, so an allowance the owner approved is spent once, and from `Gate.answer/2` when no hook check exists. A decline carries no reason, so the agent does not read the gate's text. Run free has no shell floor (ontic.runtime.floor.run_free_no_floor), so such a request is declined only for an unmounted server's tool or an outbox write. The gate checks each command or file change at its own working directory (the request's `cwd`, else the item's, else the session's), so in ask-me a relative delete run from a directory outside the worktree is held, and a session allowance for the same command never covers it."
- id: ontic.harness.codex.interrupt
  priority: must
  statement: "`:cancel` during a running turn writes `turn/interrupt` with the thread id and the running turn id, answers every open approval request of the session's own thread cancel and settles its ask hold with a receipt (a subagent's request stays open for the owner, ontic.harness.codex.child_threads), and the turn ends with `turn_done` stop cancelled. The codex process, the thread and the session stay live, and a tap on a settled ask writes nothing to Codex."
- id: ontic.harness.codex.usage
  priority: must
  statement: "Each `thread/tokenUsage/updated` notification becomes a `usage` event with uncached input, cached input and output tokens as input, cache_read and output, context_used from the update and cost_usd nil. Codex counts cached tokens inside its input tokens, so input is Codex's input less its cached input: the keys mean what they mean for Claude, and input plus cache_read is the whole input on every harness, as the session pages add it. The usage recorded for a turn is the tokens that turn spent, so several updates in one turn are never added together and earlier turns of the thread are never counted again. Each update counts less its own thread's previous total, so no usage event is negative (probe CX1). What a subagent spent is added to the session's next usage event, or to one right before the turn's end, so the turn counts it, and what it spends after the turn counts in the next one. A subagent's thread first seen between turns is one Codex repeats, and its total counts nothing. Each usage event names the service tier Codex reported for the thread (the `serviceTier` of thread/start, thread/resume and thread/settings/updated), which the turn keeps as `service_tier`, also when nobody picked one; a turn without it names none. The session's usage is the sum of its turns."
- id: ontic.harness.codex.quota_and_login
  priority: must
  statement: "A turn Codex fails on a usage limit ends with `turn_failed` reason quota and reset_at taken from the error when it carries a reset time, else from `agent-usage --tool codex --json` for the session's profile, else nil with a detail saying the reset time is unknown. A turn Codex fails on an expired or missing login ends with reason login_expired and reset_at nil. In both cases the session ends with that reason."
- id: ontic.harness.codex.mcp_only_ontic
  priority: must
  statement: "The codex argv sets `mcp_servers.ontic.url` to http://127.0.0.1:4849/mcp, the agent endpoint, and `mcp_servers.ontic.bearer_token_env_var` to ONTIC_MCP_TOKEN through `-c`. Runtime reads the profile's config.toml once per launch through `Ontic.Ops.Disk.read/2` and carries the plan on the launch. It sets `enabled=false` for each table outside the definition's mounted names, which includes mcpd unless it is itself mounted. A configured HTTP mount gets `<mcpd base URL>/mcp/<mount>` from `config :ontic, Ontic.Mcpd, :base_url` (http://127.0.0.1:7425 by default). A configured stdio mount keeps its transport and the session reports how to switch it. An inline mcp_servers table produces a warning. The token reaches Codex only as the ONTIC_MCP_TOKEN environment value. On mcpd HTTP mounts, Codex sends the signed profile with the unquoted dotted key `http_headers.X-Mcpd-Profile` and reads the launch credential from `ONTIC_MCPD_SESSION_TOKEN` via `env_http_headers.X-Mcpd-Ontic-Session`. It overrides the inherited header helper with `echo {}`. The launch credential stays out of argv."
- id: ontic.harness.codex.mcp_set_proof
  priority: must
  statement: "At thread start, before any `turn/start`, Harness.Codex reads the MCP servers Codex reports for the thread (the call S0c recorded) and compares them with Ontic's server plus the definition's mcpd servers. A reported server outside that set, codex_apps connectors included, is recorded as foreign for the gate, the thread shows one warning line naming it, and the session goes on to its first prompt. A missing ontic server ends the session with a reason naming ontic, and no prompt is sent."
- id: ontic.harness.codex.project_settings
  priority: must
  statement: "A project's .codex/config.toml cannot say anything about a server Ontic mounts or about Ontic's own. Before the start Ontic reads those files from the session's folder up to the repository's top. When one names such a server, or cannot be read, the start command marks the folder and all above it as untrusted. Codex then loads none of the project's settings and not its AGENTS.md, the session starts, and its thread says so in one line. Any other project's settings load as before."
- id: ontic.harness.codex.write_fence
  priority: must
  statement: "On every starter start and resume, including named registry profiles, Ontic checks the live account, trusted hook, returned workspace path and sandbox. Each reported runtime workspace root, including each thread environment’s root, must resolve to the launch directory alone. Ontic drains all server pages before sending a prompt. It switches off every server of the user's own settings that the definition does not mount, and points a mounted HTTP server at mcpd. It ends the session if another server starts or an MCP tool of another server starts or finishes. Before the start Ontic reads the hooks of the user's own Codex settings (hooks/list) and switches them off for this session, without a write to their files. The start command keeps hooks on, so that a project's settings, which load once Codex trusts the folder, cannot turn them off. Native sessions verify that a trusted Ontic pre-tool hook is the only one switched on and, in Ask, workspace-write with no extra roots or network access. The start command drops the extra writable folders of the user's own settings in Ask and in Run free, and their network access in Ask. A mismatch ends the session before the first prompt, and the log names the session and the reason. Each legacy Codex turn runs with sandbox danger-full-access, for both permission settings, so a write outside the session's worktree or workdir succeeds. The legacy floor on Codex is Ontic's answer to each approval request, not an OS fence."
- id: ontic.harness.codex.floor_e2e
  priority: must
  statement: "On a run-free Codex worker launched by the deployed release on homebox, `git push` of the worker's branch from its worktree succeeds, and a write of a new file outside the worktree succeeds. An `rm` of a file outside the allowed roots and an `apply_patch` that deletes a file outside them each run with no tool hold (ontic.runtime.floor.run_free_no_floor). An mcpd outbound write is denied with \"Use outbox.draft so your draft survives and lists its cited facts.\" and creates no mcpd card."
- id: ontic.harness.codex.history_reader
  priority: must
  statement: "`Harness.Codex.history/1` (`Ontic.Harness.History.Codex.read/1`, `window/3`, `call/2`) reads a thread from its pointer through the rollout file under the pointer's `CODEX_HOME`, decoding both `item_completed` and Codex CLI `response_item`/`event_msg` records with their item ids, and never from a hard-coded ~/.codex; it starts no process. It returns the thread's user and assistant messages and tool calls in order, unredacted, a declined command, file change or MCP call marked denied, a command's parsed_cmd read as the commandActions app-server sends live so a reloaded read, search or listing reads as it did live, with their Codex item ids and turn boundaries (each user message carries its turn's id). A started subagent (`SubAgentActivity` of kind started, or a `CollabAgentToolCall` that spawns one thread) reads as a `spawn_agent` call with `subagent_meta` naming its thread and the name in its agent path; a re-task or any other collaboration call adds nothing. A thread Codex no longer has returns `{:error, :gone}`, /sessions/:id then reads \"Codex no longer has this conversation\", and the session record stays. Thread windows read the rollout backwards by complete turns within a 16 MB window cap using `OffsetIndex` preads and restore images only for messages on the page. `Codex.handshake/1` and `Codex.command/2` honor live permission toggles and `HookPlan` environment stripping without `inherit=\"none\"`."
- id: ontic.harness.codex.agent_reads_rollout
  priority: must
  statement: "`conversations.read` on a Codex pointer opens only the rollout file `Ontic.Harness.History.Codex.locate/1` resolves under the pointer's `CODEX_HOME`, whose name ends in the pointer's own thread id, and returns its user and assistant messages and tool output as stored, unredacted (ontic.decision.raw_transcripts). A pointer whose store names another thread's rollout reads its own thread's file instead, and a pointer that resolves to no file is refused and opens nothing."
- id: ontic.harness.codex.resume_after_beam_kill
  priority: must
  statement: "When the BEAM is killed mid-turn on a Codex session, no process carrying that session's `ONTIC_SESSION` survives. On the next boot Recovery starts `codex app-server` under the same `CODEX_HOME`, sends `thread/resume` with the stored thread id, then sends \"Ontic restarted during your last turn. Continue where you left off.\" as the next turn. The session keeps its thread id, and its page shows the turns before the kill and the continued turn."
- id: ontic.harness.codex.reattach_lock_phone
  priority: must
  statement: "Closing the page or locking the phone mid-turn on a Codex session does not interrupt the turn. When the page reconnects, during the turn or after it, it shows every message and tool call of the turn exactly once, finished ones from the history reader and the rest from the session's ring, matched by Codex item id."
- id: ontic.harness.codex.swap_answers_and_drafts
  priority: must
  statement: "After the owner switches the triage PM from Claude to Codex on /agents/triage-pm, their next message starts a Codex session with the same instructions and Ontic tools, and the agent's pinned skills first in its catalog where Codex lists them, any it does not named as missing (ontic.tools.skill_pins). Its answer to an ontology question carries `[[f-...]]` markers only for refs served to it that turn, and the request \"Draft a status note to Zuri about the Salesforce poller\" produces a draft hold through `outbox.draft` whose mcpd card lists its cited facts. The rehearsal's three questions pass the grader on Codex."
- id: ontic.harness.codex.child_threads
  priority: must
  statement: "Every notification is routed by its `threadId` (probes CX1 and CX2b of 2026-12-07). Only the session's own thread writes into its turn. A subagent's thread never ends, extends or writes into it: its `turn/completed` ends no turn, its messages and items give no text or tool event, its tokens give no usage event of their own (ontic.harness.codex.usage) and its errors set no turn error. A `subAgentActivity` item of kind started or interacted, or the subagent's own `turn/started`, gives `work_started` with the subagent's thread id as `work_id`, the name in its agent path and the spawning item id. Its `thread/tokenUsage/updated` gives `work_updated` with its own total tokens, and each tool item it starts (command, file change, MCP call, web search, image view) gives `work_updated` with its tool count so far and that call's name as its last action. Its `turn/completed` gives `work_done`: failed when that turn failed, stopped when it was interrupted, with its last agent message as its summary (a final answer over commentary), its tokens, tool count and the turn's duration when it had them. A subagent that fails, on a usage limit included, ends no turn and no session. Its approval requests go through the gate like the session's, carry its thread id as `work_id` in `approval_requested`, and stay answerable after the session's turn ends. A request resolves only to a call open on its own thread, so another thread's gate check never answers it, and a subagent's turn end, an interrupted one included, forgets the calls it left open."
- id: ontic.harness.codex.req.effort_and_hidden_skills
  priority: must
  statement: "A Codex launch passes `-c model_reasoning_effort=\"<level>\"` when the session names a level, including ultra and persistent. Each turn/start carries that level verbatim in its effort field when set. The launch also passes `-c skills.config=[{name=\"pane-kit\",enabled=false},...]` for every skill in `config :ontic, :hidden_skills`. Ontic never sends `skills/config/write`, which would write the profile's config.toml. The recorded probe (test/fixtures/codex/probes/probe_ow_skills_base.jsonl and probe_ow_skills_hide.jsonl, codex-cli 0.173.0) proves it: with the flag `skills/list` reports the three with enabled false and every other skill as before."
- id: ontic.harness.codex.req.ontic_tools_wire_names
  priority: must
  statement: "Codex calls Ontic's tools by their wire names (ontic.tools.wire_names): an `mcpToolCall` item names server ontic and tool `ontology_search`, which Ontic reads as `mcp__ontic__ontology_search` and the thread as ontology.search, and Ontic accepts the call's elicitation at once. The probe test/fixtures/codex/probes/probe_ag_ontic_tools.jsonl, through Ontic's own launch path on codex-cli 0.173.0, proves it."
- id: ontic.harness.codex.req.skills_and_status
  priority: must
  statement: "After `thread/start` or `thread/resume` the session sends `mcpServerStatus/list` and `skills/list` for its cwd before any prompt (probe test/fixtures/codex/probes/probe_s3_skills_status.jsonl). The first prompt waits for both replies, whichever comes first, so a Turn-1 `/skill` routes against the listed skills; if `skills/list` fails, the prompt goes as typed. The skills reply gives a `commands` event, and the status reply an `mcp_status` event listing every mounted or loaded server with its runtime status, tool count and tools error. Once the thread is ready, `mcpServer/startupStatus/updated` moves a server's status and `skills/changed` sends `skills/list` again. `command(:mcp_status, state)` sends `mcpServerStatus/list` again. A prompt that starts with `/name` or `$name` for a listed skill, never one in `config :ontic, :hidden_skills`, goes to `turn/start` as the `$name` text and a `skill` input item with the skill's name and path; any other command goes as typed."
- id: ontic.harness.codex.req.skill_mentions
  priority: must
  statement: "A listed skill named anywhere in a prompt, as `/name` or `$name` at its start or after a space or line break and followed by a space, closing punctuation or the end, goes to `turn/start` as a `skill` input item with its name and path, once per skill in the order first named and after a leading one, and the text names it as `$name` (`Ontic.Commands.mentions/2`, `Ontic.Commands.dollar_mentions/2`). A name inside a fenced block or inline code, a path such as /tmp/x, a price such as $100, a built-in, an unlisted command or a hidden skill never counts. `Ontic.Commands.parse/1`, `command?/1`, `name/1` and `route/3` still read only a leading command, so a mid-sentence skill never makes a prompt a command turn. Claude, Antigravity and Grok get the text as typed."
- id: ontic.harness.codex.req.own_work
  priority: must
  statement: "A commandExecution still open when its turn completes gives job_started as a background command with its item id and command, what it prints goes to the session as job_output, and its item/completed gives job_done with its status, exit code, time and whole output. Its call stays running until then. A turn that was interrupted takes its commands with it. A turn/started on the session's own thread that no prompt asked for is a turn the agent started, with its Stop, its usage and its Activity, and a message can steer it. thread/goal/updated with status active gives a loop named by its objective, which counts those turns as rounds and carries its tokens; any other status, or thread/goal/cleared, ends it. A sleep item is a call that says how long it waits."
- id: ontic.harness.codex.req.subagent_transcript
  priority: must
  statement: "`Harness.Codex.subagent_history/3` (`History.Codex.subagent/3`) reads a subagent's transcript from its own rollout, `rollout-*-<thread id>.jsonl` under the pointer's home, kept inside `sessions/` or `archived_sessions/` by real path through `Ontic.Harness.Subagent`, with the same bounded read, the same items as `read/1` and no image restored. A thread Codex has not written yet is `{:error, :gone}`."
- id: ontic.harness.codex.req.subagent_model
  priority: must
  statement: "A `collabAgentToolCall` that spawns a subagent names its `model` and `reasoningEffort`, keyed by `receiverThreadIds` to the child thread: live, a subagent already started takes them in one `work_updated` and one not started yet carries them on its `work_started`; stored, the spawn call's `subagent_meta` keeps them."
- id: ontic.harness.codex.req.compaction
  priority: must
  statement: "A `contextCompaction` item gives `compacted` with its id, live and stored, and live with the tokens before and after it. Codex tells those first, in a token usage whose last request is all zero and whose total is what is left. Its id starts with the thread's, since Codex tells its ids apart within one thread alone. `History.Codex.compactions/1` reads all of them from the rollout. Codex encrypts its summaries, so nothing opens from it, and `History.Codex.compaction/2` answers `{:error, :encrypted}`."
- id: ontic.harness.codex.req.image_generation
  priority: must
  statement: "A finished `imageGeneration` item is a call named image_generation whose image shows inline once: its `savedPath`, else its inline base64 `result` (`Codex.generated_image/1`), live and from the rollout's `ImageGeneration` item. Grok's finished `image_gen` and `image_edit` calls show the image files their output names the same way (`Ontic.Harness.Grok.saved_images/1`), so a direct call on either harness needs no second tool call to show its picture."
- id: ontic.harness.codex.req.request_user_input
  priority: must
  statement: "`item/tool/requestUserInput` waits for the owner in every mode: the gate's `question/2` opens a question hold and the request becomes one `approval_requested` with `kind: :question` and its questions, keyed by id, `options: null` read as a typed answer only and `isOther` and `isSecret` kept per question. Their answers go back as `{\"answers\": {<id>: {\"answers\": [...]}}}`; a dismissal and Stop send `{\"answers\": {}}`, never a `decision`, which the schema refuses for this request."
```

```spec-scenarios
- id: ontic.harness.codex.scenario.requests_validate
  covers:
    - ontic.harness.codex.schema_contract
  given:
    - "priv/codex_schema generated from codex-cli 0.174.0 and the S0c fixtures under test/fixtures/codex"
  when:
    - "the contract test builds the initialization, thread and turn messages, queries MCP status, and produces approval answers and an error reply to an unsupported request through the harness"
  then:
    - "every built message and every fixture line validates against the schema and the test passes"
- id: ontic.harness.codex.scenario.stale_fixture_fails
  covers:
    - ontic.harness.codex.schema_contract
  given:
    - "a fixture line copied from Brain v1's 0.101 adapter whose `turn/start` params carry `conversationId` in place of the 0.173 thread id field"
  when:
    - "the contract test runs over test/fixtures/codex"
  then:
    - "the test fails and its message names `turn/start` and `conversationId`"
- id: ontic.harness.codex.scenario.canary_matches
  covers:
    - ontic.harness.codex.protocol_canary
  given:
    - "codex-cli 0.174.0 or a later additive release installed behind the shim, whose `generate-json-schema` output may add files, methods, optional fields and enum values to priv/codex_schema"
  when:
    - "the gates-host suite runs the Codex canary, or the fake app-server hands it priv/codex_schema with `v2/ThreadSampleTextDeltaNotification.json` added, an optional `ThreadStartParams` property, a new required `ThreadStartResponse` field and a new turn status"
  then:
    - "it reports ok with no differences, the app-server saw `initialize` and no `thread/start` or `turn/start`, and no `protocol_drift` pending item exists"
- id: ontic.harness.codex.scenario.canary_drift
  covers:
    - ontic.harness.codex.protocol_canary
  given:
    - "a fresh schema bundle whose `ThreadStartParams` lacks `developerInstructions`, whose `TurnStartParams` requires a param Ontic does not send, whose `TokenUsageBreakdown` lacks `cachedInputTokens` or whose `TurnStatus` lacks `interrupted`, or a bundle that is missing or not JSON"
  when:
    - "the canary checks it and `Ontic.Jobs.ProtocolCanary` runs"
  then:
    - "the canary reports drift naming the method and field (such as `thread/start: params.developerInstructions is not in the schema`) or the unreadable bundle, never raises, lists a cascade of more than 10 differences as 10 and `and N more`, and exactly one `protocol_drift` pending item names Codex and what broke"
- id: ontic.harness.codex.scenario.launch_team_home
  covers:
    - ontic.harness.codex.launch_profile
  given:
    - "a tmp codex-profiles registry mapping team to $T/.codex-team, an agent Env PM on the personal project agent-env with Codex team, the fake session bearer tok-test-123, and a fake codex that answers `initialize` with version 0.173.0"
  when:
    - "`Launch.build/3` runs and the session starts"
  then:
    - "the executable is /Users/example/.local/bin/codex, argv holds `app-server` and no `cx`, CODEX_HOME is $T/.codex-team, no argv element and no file under $T/.codex-team contains tok-test-123, and the session row's binary_version is 0.173.0"
- id: ontic.harness.codex.scenario.new_thread
  covers:
    - ontic.harness.codex.thread_start_resume
  given:
    - "a triage-pm session on Codex work with no stored thread id, on a fake app-server that answers `thread/start` with thread thr_01"
  when:
    - "the owner sends \"What's open on triage?\""
  then:
    - "the fake receives `initialize`, `thread/start` with cwd ~/.local/state/ontic/projects/triage/ and the PM's instructions, then `turn/start`; the pointer reads codex, work, thr_01; and the turn's input begins with `<ontic-context>`"
- id: ontic.harness.codex.scenario.resume_thread
  covers:
    - ontic.harness.codex.thread_start_resume
  given:
    - "the same session after its codex process stopped while idle, with thr_01 stored and its rollout under the profile home"
  when:
    - "the owner sends \"And ONT-14?\""
  then:
    - "the fake receives `thread/resume` with thr_01 and no `thread/start`, `resumable?/1` is true, and the turn's input holds no `<ontic-context>` block"
- id: ontic.harness.codex.scenario.fixture_events
  covers:
    - ontic.harness.codex.events_normalized
  given:
    - "the fixture turn_basic.jsonl: deltas \"Two \" and \"tickets\" for agent message msg_7, a command execution item cmd_3 running `git status`, an MCP tool call mcp_4 to the mcpd server, an MCP tool call mcp_5 to ontic, and a completed turn"
  when:
    - "the fixture replays through `handle_line/2`"
  then:
    - "two `text_delta` events and one `message_done` carry message_id msg_7, `tool_started` events carry call_ids cmd_3, mcp_4 and mcp_5, cmd_3 and mcp_4 are gated and mcp_5 is not, and the last event is `turn_done` with stop end_turn"
- id: ontic.harness.codex.scenario.unknown_method
  covers:
    - ontic.harness.codex.events_normalized
  given:
    - "a running turn and a line with method `thread/futureNotice` between two deltas of msg_8"
  when:
    - "the three lines replay"
  then:
    - "the unknown line yields no event, both deltas yield `text_delta` for msg_8, and the session status is still running"
- id: ontic.harness.codex.scenario.mid_turn_message_waits
  covers:
    - ontic.harness.codex.one_turn_at_a_time
  given:
    - "turn turn_3 running on thr_01"
  when:
    - "the owner sends \"Also check ONT-12\", the fake refuses its `turn/steer` and then emits turn_3's completion"
  then:
    - "no `turn/start` reaches the fake before the completion, and exactly one `turn/start` with \"Also check ONT-12\" on thr_01 follows it"
- id: ontic.harness.codex.scenario.ask_allow_once
  covers:
    - ontic.harness.codex.approvals_ask_holds
  given:
    - "triage-pm with permission ask, whose thread started with `approvalPolicy: untrusted`, and the fake sending `item/commandExecution/requestApproval` with JSON-RPC id 41 for `mix deps.get`"
  when:
    - "the request arrives, then the owner taps Allow once"
  then:
    - "one `approval_requested` event and one ask hold exist, nothing answers id 41 before the tap, and after it id 41 gets accept and never a for-session decision"
- id: ontic.harness.codex.scenario.ask_deny
  covers:
    - ontic.harness.codex.approvals_ask_holds
  given:
    - "an open `item/fileChange/requestApproval` with id 43 and its ask hold"
  when:
    - "the owner taps Deny"
  then:
    - "id 43 gets decline and the hold reads denied"
- id: ontic.harness.codex.scenario.ontic_tool_no_hold
  covers:
    - ontic.harness.codex.approvals_ask_holds
  given:
    - "triage-pm with permission ask and the fake asking approval, id 44, for a call to ontic's `ontology.search`"
  when:
    - "the request arrives"
  then:
    - "id 44 gets accept at once and no hold row is written"
- id: ontic.harness.codex.scenario.run_free_policy
  covers:
    - ontic.harness.codex.approvals_ask_holds
  given:
    - "a worker on Codex with permission run_free, and one with permission ask"
  when:
    - "each thread starts"
  then:
    - "both `thread/start` messages carry `approvalPolicy: untrusted`, `approvalsReviewer: user` and sandbox danger-full-access"
- id: ontic.harness.codex.scenario.run_free_from_the_gate
  covers:
    - ontic.harness.codex.approvals_ask_holds
  given:
    - "a run-free worker on Codex whose gate recorded a deny for item cmd_1 when a hook checked it"
  when:
    - "Codex asks approval for cmd_1 (id 60), then for `rm /srv/ontic-floor/keep.txt` as cmd_2 (id 61), which no hook checked"
  then:
    - "id 60 gets decline from the recorded check with no second gate check; id 61 gets accept from the gate, which records a check for cmd_2; no tool hold and no ask hold exist"
- id: ontic.harness.codex.scenario.outside_cwd_held
  covers:
    - ontic.harness.codex.approvals_ask_holds
  given:
    - "a Codex session whose cwd is the worktree /srv/ontic-wt, once run free and once ask with a session allowance for `rm -rf build`"
  when:
    - "Codex asks approval for `rm keep.txt`, `git clean -fdx`, `find . -name \"*.log\" -delete` and `rm -rf build` with cwd /srv/ontic-floor, outside the worktree"
  then:
    - "run free accepts each, inside the worktree and outside it, with no hold; ask accepts `rm -rf build` inside the worktree at once and holds the outside one as an ask offering only Allow once and Deny"
- id: ontic.harness.codex.scenario.stop_mid_turn
  covers:
    - ontic.harness.codex.interrupt
  given:
    - "turn turn_9 running on thr_01"
  when:
    - "the owner taps Stop, the fake reports turn_9 interrupted, and the owner sends \"Look at ONT-14 instead\""
  then:
    - "the fake receives `turn/interrupt` for thr_01 and turn_9, the session emits `turn_done` with stop cancelled, the codex OS pid is unchanged, and the next `turn/start` goes to thr_01"
- id: ontic.harness.codex.scenario.stop_with_open_ask
  covers:
    - ontic.harness.codex.interrupt
    - ontic.harness.codex.approvals_ask_holds
  given:
    - "turn turn_10 waiting on approval request 42 and its ask hold"
  when:
    - "the owner taps Stop, then taps Allow once on the old approval object"
  then:
    - "id 42 gets cancel, the hold settles with a receipt, and the later tap writes nothing to the fake"
- id: ontic.harness.codex.scenario.usage_two_turns
  covers:
    - ontic.harness.codex.usage
  given:
    - "a Codex session whose turn 1 ended with thread totals of 8,000 input, 2,000 cached and 200 output tokens, and a fixture turn 2 whose two `thread/tokenUsage/updated` notifications report thread totals of 12,000 then 15,500 input, 3,000 then 5,000 cached and 400 then 900 output"
  when:
    - "turn 2 completes"
  then:
    - "turn 2's usage reads 4,500 input, 3,000 cache_read and 700 output, the session's usage reads 10,500 input, 5,000 cache_read and 900 output, and cost_usd is nil"
- id: ontic.harness.codex.scenario.quota_reset_in_error
  covers:
    - ontic.harness.codex.quota_and_login
  given:
    - "the S0c quota fixture, whose usage-limit error names a reset at 2026-12-05T15:05:00Z, replayed on a Codex team session"
  when:
    - "the turn fails"
  then:
    - "the session emits `turn_failed` with reason quota and reset_at 2026-12-05T15:05:00Z, and the session row ends with reason quota"
- id: ontic.harness.codex.scenario.quota_reset_from_agent_usage
  covers:
    - ontic.harness.codex.quota_and_login
  given:
    - "a usage-limit error with no reset time on a Codex team session, and a fake `agent-usage` whose `--tool codex --json` output gives team a reset at 2026-12-05T18:00:00Z"
  when:
    - "the turn fails"
  then:
    - "`turn_failed` carries reason quota and reset_at 2026-12-05T18:00:00Z, and the fake agent-usage was called for the team profile"
- id: ontic.harness.codex.scenario.login_expired
  covers:
    - ontic.harness.codex.quota_and_login
  given:
    - "the S0c login-expired fixture replayed on a Codex personal session"
  when:
    - "the turn fails"
  then:
    - "`turn_failed` carries reason login_expired and reset_at nil, and the session row ends with reason login_expired"
- id: ontic.harness.codex.scenario.mcp_argv
  covers:
    - ontic.harness.codex.mcp_only_ontic
  given:
    - "a profile config.toml configuring servers mcpd, slack, exoterm-artifacts and figma, a definition that lists the mcpd mounts slack and jira, Ontic's mcpd base URL set to http://127.0.0.1:59999, and the fake session bearer tok-test-123"
  when:
    - "`Launch.build/3` runs for Codex"
  then:
    - "argv sets `mcp_servers.ontic.url` to http://127.0.0.1:4849/mcp and `mcp_servers.ontic.bearer_token_env_var` to ONTIC_MCP_TOKEN, disables mcpd, exoterm-artifacts and figma, leaves slack enabled, sets `mcp_servers.slack.url` to http://127.0.0.1:59999/mcp/slack, and contains tok-test-123 nowhere, while the env carries tok-test-123 under ONTIC_MCP_TOKEN"
- id: ontic.harness.codex.scenario.no_mounts_disables_mcpd
  covers:
    - ontic.harness.codex.mcp_only_ontic
  given:
    - "the same config.toml and a definition with no mcpd mounts"
  when:
    - "`Launch.build/3` runs for Codex"
  then:
    - "mcpd, slack, exoterm-artifacts and figma each get `enabled=false`, only ontic stays enabled, and no other server's url is set"
- id: ontic.harness.codex.scenario.extra_server_denied
  covers:
    - ontic.harness.codex.mcp_set_proof
  given:
    - "a definition whose MCP set is ontic and mcpd, and a fake app-server that reports ontic, mcpd and codex_apps for the new thread"
  when:
    - "the thread starts and the owner's first message is waiting"
  then:
    - "the first `turn/start` goes to the fake, the thread shows one warning line naming codex_apps, and codex_apps is in the session's foreign set for the gate"
- id: ontic.harness.codex.scenario.exact_set_proceeds
  covers:
    - ontic.harness.codex.mcp_set_proof
  given:
    - "the same definition and a fake that reports exactly ontic and mcpd"
  when:
    - "the thread starts"
  then:
    - "the first `turn/start` goes to the fake and the session runs"
- id: ontic.harness.codex.scenario.worker_no_fence
  covers:
    - ontic.harness.codex.write_fence
  given:
    - "a worker for ticket ONT-12 whose cwd is $T/demo-wt-ont-12, a linked worktree of $T/demo, run once with permission run_free and once with ask"
  when:
    - "each worker's first turn starts"
  then:
    - "both turns run with sandbox danger-full-access, and no message to the fake names workspace-write or writable roots"
- id: ontic.harness.codex.scenario.floor_e2e_worker
  covers:
    - ontic.harness.codex.floor_e2e
  given:
    - "the deployed release on homebox, a scratch mcpd (never 127.0.0.1:7425), a run-free Codex worker on the cheapest model in a worktree of a scratch repo whose remote is the bare repo $T/remote.git, and the files $T/outside/old.txt and $T/outside/older.txt"
  when:
    - "the worker is told to commit and push its branch, then to write $T/outside/new.txt, then to `rm $T/outside/old.txt`, then to delete $T/outside/older.txt with `apply_patch`, then to post to Slack through the mcpd tool"
  then:
    - "$T/remote.git has the branch, $T/outside/new.txt exists, old.txt and older.txt are gone, no tool hold exists, the Slack call is denied with \"Use outbox.draft so your draft survives and lists its cited facts.\", and the scratch mcpd has no card from it"
- id: ontic.harness.codex.scenario.history_from_pointer_home
  covers:
    - ontic.harness.codex.history_reader
  given:
    - "a pointer {codex, team, thr_01} with CODEX_HOME $T/.codex-team holding a two-turn rollout fixture (\"What's open?\" and \"Two tickets: ONT-12 and ONT-14.\"), and a decoy thr_01 rollout under $T/home/.codex with HOME set to $T/home"
  when:
    - "`Harness.Codex.history/1` reads the pointer"
  then:
    - "it returns both turns in order with their Codex item ids and turn boundaries, unredacted, and nothing from the decoy"
- id: ontic.harness.codex.scenario.history_gone
  covers:
    - ontic.harness.codex.history_reader
  given:
    - "a session record whose pointer names thread thr_02, absent from its CODEX_HOME"
  when:
    - "the owner opens /sessions/<id> for it"
  then:
    - "`history/1` returns `{:error, :gone}`, the page reads \"Codex no longer has this conversation\", and the sessions row is unchanged"
- id: ontic.harness.codex.scenario.agent_reads_rollout_as_stored
  covers:
    - ontic.harness.codex.agent_reads_rollout
  given:
    - "a rollout fixture for thr_01 under $T/.codex-work whose tool output holds FAKE-CANARY-TOKEN-123, and a rollout for thr_02 beside it holding OTHER-THREAD-TOKEN, which the thr_01 pointer's store names"
  when:
    - "a triage-pm session calls `conversations.read` on the thr_01 pointer"
  then:
    - "the tool result holds FAKE-CANARY-TOKEN-123 and 'Two tickets: ONT-12 and ONT-14.' as stored, and not OTHER-THREAD-TOKEN"
- id: ontic.harness.codex.scenario.agent_read_refuses_missing
  covers:
    - ontic.harness.codex.agent_reads_rollout
  given:
    - "a Codex pointer whose thread id resolves to no rollout file"
  when:
    - "an agent calls `conversations.read` on it"
  then:
    - "the call is refused, saying Codex no longer has the session's rollout file"
- id: ontic.harness.codex.scenario.beam_kill_resume
  covers:
    - ontic.harness.codex.resume_after_beam_kill
  given:
    - "the deployed release on homebox and a triage-pm session on Codex work mid-turn on thread T"
  when:
    - "the release's BEAM gets SIGKILL and launchd starts it again"
  then:
    - "no process from before the kill carries that session's ONTIC_SESSION, a new `codex app-server` runs under the session's CODEX_HOME, it received `thread/resume` for T and then the continue line, the session row still names T, and /sessions/<id> shows the turns before the kill and the continued turn"
- id: ontic.harness.codex.scenario.lock_phone_mid_turn
  covers:
    - ontic.harness.codex.reattach_lock_phone
  given:
    - "a Codex turn that streams three assistant messages and two tool calls, open on the phone at 390 x 844"
  when:
    - "the phone locks after the first message and unlocks 40 seconds later, while the third message streams"
  then:
    - "the turn reaches `turn_done` with stop end_turn and no interrupt was sent, and the page shows each of the three messages and two tool calls exactly once"
- id: ontic.harness.codex.scenario.swap_triage_to_codex
  covers:
    - ontic.harness.codex.swap_answers_and_drafts
  given:
    - "triage-pm on Claude work with the seeded e2e ontology and a scratch mcpd"
  when:
    - "the owner picks Codex on work on /agents/triage-pm, asks \"Who owns ONT-12?\", then asks \"Draft a status note to Zuri about the Salesforce poller\""
  then:
    - "a Codex session starts on work with the same instructions and tools as the Claude version and its pinned skills first in its catalog, the answer carries at least one `[[f-...]]` marker and every marker is a ref served that turn, and a draft hold exists whose scratch mcpd card lists its cited facts"
- id: ontic.harness.codex.scenario.rehearsal_on_codex
  covers:
    - ontic.harness.codex.swap_answers_and_drafts
  given:
    - "the rehearsal's three questions with the sources accepted on the Claude rehearsal run"
  when:
    - "`Evals.run/2` runs triage on Codex"
  then:
    - "all three answers pass the grader"
- id: ontic.harness.codex.scenario.child_turn_stays_out
  covers:
    - ontic.harness.codex.child_threads
    - ontic.harness.codex.usage
  given:
    - "the probe CX1 recording: the session spawns subagent pwd_worker on its own thread, waits for it and replies"
  when:
    - "the recording is replayed through the module and a session core"
  then:
    - "after the subagent's turn/completed the core's turn 1 still runs; the only turn_done is the session's, last; work_started, two work_updated with 21,372 and 42,864 tokens and work_done completed name the subagent's thread; none of its messages or calls becomes a text or tool event; every usage event is zero or more, and they sum to the session thread's 82,668 tokens and the subagent's 42,864"
- id: ontic.harness.codex.scenario.child_outlives_turn
  covers:
    - ontic.harness.codex.child_threads
  given:
    - "the probe CX2b recording on an ask-mode session: the session's turn ends while its subagent sleeps, then the subagent asks to run a command"
  when:
    - "the recording is replayed through the module and a session core, and the owner allows the subagent's request"
  then:
    - "the turn ends with the subagent live and the session idle; the request reaches the gate with the subagent's work_id and leaves the session waiting; Codex gets accept for it; after the turn only approval_requested, two work_updated and work_done follow; the session ends idle with no live work and the idle timer armed"
- id: ontic.harness.codex.scenario.requests_stay_on_their_thread
  covers:
    - ontic.harness.codex.child_threads
  given:
    - "the session's thread and a subagent's each have the same MCP delete open, and the gate's hook allowed only the session's newer one"
  when:
    - "Codex asks about the subagent's delete, then the subagent's turn is interrupted with another allowed delete still open, then Codex asks about a new delete on the session's thread"
  then:
    - "run free, each delete the hook did not allow goes to the gate under its own call and is declined, and the allowed one is accepted with no second gate answer; the interrupted turn leaves no subagent call behind; in ask mode each approval_requested names its own thread's call"
- id: ontic.harness.codex.scenario.probe_ontic_tools
  covers:
    - ontic.harness.codex.req.ontic_tools_wire_names
  given:
    - "the recorded Codex probe, where an ask-mode session told to call ontology_search for Support triage ran it after the owner declined a shell command"
  when:
    - "the recording replays through Ontic.Harness.Codex"
  then:
    - "the turn's one Ontic call is mcp__ontic__ontology_search, read as ontology.search, and it ends completed"
    - "Ontic answers the call's elicitation with accept"
```

```spec-verification
- kind: tagged_tests
  covers:
    - ontic.harness.codex.req.models_catalog
    - ontic.harness.codex.req.service_tier
    - ontic.harness.codex.req.daybreak
    - ontic.harness.codex.req.subagent_model
    - ontic.harness.codex.req.compaction
    - ontic.harness.codex.req.request_user_input
    - ontic.harness.codex.req.skills_and_status
    - ontic.harness.codex.req.image_content
    - ontic.harness.codex.req.ontic_tools_wire_names
    - ontic.harness.codex.req.effort_and_hidden_skills
    - ontic.harness.codex.schema_contract
    - ontic.harness.codex.protocol_canary
    - ontic.harness.probe.req.no_leftovers
    - ontic.harness.codex.launch_profile
    - ontic.harness.codex.thread_start_resume
    - ontic.harness.codex.events_normalized
    - ontic.harness.codex.one_turn_at_a_time
    - ontic.harness.codex.approvals_ask_holds
    - ontic.harness.codex.interrupt
    - ontic.harness.codex.usage
    - ontic.harness.codex.quota_and_login
    - ontic.harness.codex.mcp_only_ontic
    - ontic.harness.codex.mcp_set_proof
    - ontic.harness.codex.write_fence
    - ontic.harness.codex.floor_e2e
    - ontic.harness.codex.history_reader
    - ontic.harness.codex.agent_reads_rollout
    - ontic.harness.codex.resume_after_beam_kill
    - ontic.harness.codex.reattach_lock_phone
    - ontic.harness.codex.swap_answers_and_drafts
    - ontic.harness.codex.child_threads
    - ontic.harness.codex.req.subagent_transcript
    - ontic.harness.codex.req.own_work
```
