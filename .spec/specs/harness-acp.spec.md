# Antigravity and Grok over ACP

Ontic runs Antigravity and Grok through one in-house Agent Client Protocol v1 client, `Ontic.Harness.ACP`. Two thin modules carry each harness's quirks. `Ontic.Harness.Antigravity` launches the unmodified `agy acp` on the owner's one Antigravity account. `Ontic.Harness.Grok` launches `grok agent stdio` from the installed 1.0.70. S0a showed agy's MCP client takes HTTP servers from `session/new` although it does not advertise them, so G2 built no stdio bridge: `priv/bin/ontic-mcp-stdio` waits for an agy that drops HTTP.

The client implements `initialize`, `session/new`, `session/resume` or `session/load`, `session/prompt`, `session/update`, `session/request_permission`, `session/cancel` and `session/close`. It matches responses to requests by id through a pending-request map and turns updates into `Ontic.Harness.Event`, ignoring update variants it does not know. It borrows ex_mcp's async permission design and leaves out ex_mcp's 32-update queue, which drops events (03 §5.5). It offers only `allow_once` and `reject_once` for anything the gate calls irreversible, because "always" choices live in the harness, outside Ontic's audit.

The Antigravity terms (revised Nov 30, 2026) allow the unmodified harness over ACP, with no token reuse, no internal APIs and no account pooling. A violation suspends Antigravity access. Ontic therefore sends clientInfo name "ontic" with its release version, never sets `--override_user_agent_name` or `--cloud_code_endpoint`, runs one account and never reads its tokens. Ontic can run the `initialize` canary and read quota with `agy usage --json` automatically. Neither requests a model response. The terms are unclear on unattended runs, so agy's end-to-end tests run only under `make e2e-agy` inside a stage session the owner started (04b T22).

The gate's reach differs per harness. Run free has no shell or tool floor on either harness (the owner, 2026-12-11, ontic.runtime.floor.run_free_no_floor): the gate allows every call but an unmounted server's tool and a Slack, Jira or mcpd-questions write. Ontic never passes agy `--dangerously-skip-permissions`, so the owner's live pick of Ask me reaches it: agy asks permission for each tool call, that request is where the gate checks the call, and Ontic answers a run-free session's requests at once from `Gate.classify/2`, with no notice. On Grok, Ontic answers `x.ai/hooks` pre_tool_use itself with `Gate.classify/2`, which is a working floor, so Grok runs with the definition's permission (the owner's friction ruling of 2026-12-04 replaces reading 13's week-one ask-me). Grok has no agent shim (04c D10), so Ontic unsets the secret-env names in Grok's env itself (04a T32).

Ontic keeps pointers, not copies. The page reads agy history from agy's store files and Grok history from `$GROK_HOME/sessions`. No second process ever loads a session a live process holds (04a T21, 04e M7). `conversations.read` reaches agy or Grok only if S0a shows they cannot resume by id (04c D9), which belongs to the conversations tool, not this subject. If agy honors `general.sessionRetention.maxAge`, G2 raises it in ~/.gemini/settings.json so agy sessions that become sources do not expire. That is a host step, not code.

Stage S0a answers the open questions and records the fixtures: capabilities each binary advertises, whether plugin hooks fire under `agy acp`, whether two agy processes can load one session, whether update chunks carry message ids, the `x.ai/hooks` payload, error shapes, storage and retention. G2 builds the client core and Antigravity. H builds Grok on the same core. Grok is the one Must Have that may slide, and only when it is the last one left: the owner records the slide and stage X proceeds without the Grok run.

## Intent

A swap to Antigravity or Grok changes only the harness and model. The agent gets the same instructions, the same Ontic tools and the same mcpd mounts, answers with the same citations and drafts through the same outbox. The gate applies the same mode's floor on both harnesses, Ontic stays inside the Antigravity terms by construction, and locking the phone mid-turn loses nothing.

```spec-meta
id: ontic.harness.acp
kind: integration
status: draft
summary: "Ontic.Harness.ACP is an in-house ACP v1 client (initialize, session/new, load or resume, prompt, update with unknown variants ignored, request_permission, cancel, close) with id correlation, no update queue that drops events, clientInfo \"ontic\" with the release version, and only allow_once or reject_once for anything the gate calls irreversible. Antigravity runs unmodified agy acp on one unpooled account, never with --override_user_agent_name or --cloud_code_endpoint and never reusing tokens; it never passes --dangerously-skip-permissions: a run-free session runs gate-answered, with Ontic answering each request_permission from Gate.classify/2, which in Run free denies only an unmounted server's tool and an outbox write; no second process loads a live session; its canary is initialize only, and its e2e runs only inside a stage session. Grok runs grok agent stdio 1.0.70 with HTTP MCP, answers x.ai/hooks pre_tool_use through Gate.classify/2, never passes --always-approve, answers a run-free session's session/request_permission at once from the verdict its hook recorded, so the owner's live pick of Ask me reaches it, drops secret-env names and reads history from $GROK_HOME/sessions. Grok may slide only when it is the last Must Have left."
surface:
  - lib/ontic/harness/acp.ex
  - lib/ontic/harness/acp/agy_store.ex
  - lib/ontic/harness/acp/canary.ex
  - lib/ontic/harness/acp/protobuf.ex
  - lib/ontic/harness/antigravity.ex
  - lib/ontic/harness/antigravity/hook.ex
  - lib/ontic/harness/grok.ex
  - lib/ontic/harness/grok/store.ex
  - priv/bin/ontic-mcp-stdio
decisions:
  - ontic.decision.harness_transports
  - ontic.decision.deny_and_hold
  - ontic.decision.one_launch_path
  - ontic.decision.pointers_not_copies
  - ontic.decision.domain_rule
  - ontic.decision.test_tiers
  - ontic.decision.friction_floor
  - ontic.decision.gate_over_protocol
```

```spec-requirements
- id: ontic.harness.acp.req.models_catalog
  priority: must
  statement: "An ACP `session/new`, `session/resume` or `session/load` reply's config options become a `{:models, %{entries: [...]}}` event (`ACP.model_entries/1`): each value of the `model` option with its name as the label, and the levels of `thought_level` (Antigravity) or `reasoning_effort` (Grok) that `Models.levels/0` holds, lowest first, for every model. On `session/new` the effort option's currentValue is every model's default effort (`ACP.model_entries/2` with default? true); a resume or load passes false, since there it is the level the session last ran at."
- id: ontic.harness.acp.req.client_info
  priority: must
  statement: "Every agy and Grok process Ontic starts gets `initialize` as its first request, with protocolVersion 1 and clientInfo name \"ontic\" and version equal to the running release's version. Ontic never sends another client name or version. When the reply's protocolVersion is not 1, the client writes no `session/new`, `session/load` or `session/resume`, and the session ends with reason :error."
- id: ontic.harness.acp.req.resume_or_load
  priority: must
  statement: "Resuming a harness session by id writes `session/resume` when the initialize reply advertised resume, and otherwise `session/load` when it advertised load. The updates an agent replays during `session/load` produce no events, so nothing already shown renders again and no turn starts. When the reply advertised neither, `resumable?/1` is false and the next message starts a fresh session with the handoff. A pointer does not keep the capabilities, so `resumable?/1` reads the last initialize reply from that harness in this node, and the recording before any."
- id: ontic.harness.acp.req.id_correlation
  priority: must
  statement: "Every request Ontic writes to an ACP agent carries an id no other request in that process has used, and each response resolves exactly the pending request with its id, in whatever order responses arrive. A response whose id matches no pending request resolves nothing and leaves the pending map unchanged. Each request the agent sends, such as `session/request_permission`, gets exactly one reply carrying the agent's own id."
- id: ontic.harness.acp.req.updates_lossless
  priority: must
  statement: "The client ignores updates that name a different session. Each remaining `session/update` the agent writes becomes its events in the order the client read it, with no cap on how many updates one turn produces and none dropped. An update whose `sessionUpdate` variant the client does not know produces no event, does not end or fail the turn, and the updates after it are still handled. Antigravity and Grok emit each text agent_thought_chunk as thinking_delta between thinking signals, separate from the reply."
- id: ontic.harness.acp.req.one_prompt
  priority: must
  statement: "An ACP session has at most one `session/prompt` outstanding. A prompt command while one is outstanding writes nothing to the agent and returns `{:error, :turn_running}`, which leaves the message to the session inbox for the next turn boundary. A prompt that arrives before the session opens waits, and goes once the session and its config options are set."
- id: ontic.harness.acp.req.once_only_irreversible
  priority: must
  statement: "For a `session/request_permission` whose tool call `Gate.classify/2` holds or denies, Ontic's reply selects the offered option of kind allow_once or reject_once. It never selects an option of kind allow_always or reject_always for such a call, whoever decides and whatever the agent's permission setting."
- id: ontic.harness.acp.req.ask_him_pending
  priority: must
  statement: "In ask-me mode each `session/request_permission` becomes one `approval_requested` event and one ask hold, and the client writes no reply until the owner decides, unless a session allowance already covers the call, in which case it replies with the allow_once option at once and opens no hold. Allow once and Allow for this session reply with the request's allow_once option and Deny with its reject_once option, and either writes one `approval_resolved` event by :owner. A request for one of Ontic's own MCP tools gets the allow_once reply at once, with no hold and no approval object."
- id: ontic.harness.acp.req.cancel_and_close
  priority: must
  statement: "If Stop cancels a waiting prompt during startup or model configuration, even after ACP assigns the session id, the client sends no prompt and marks the cancelled completion with `prompt_sent?: false`. For a sent prompt, Stop writes `session/cancel` and answers every pending `session/request_permission` of that session with outcome cancelled, and the turn ends with stop :cancelled. When a session ends by the owner, idle or harness switch, the client writes `session/close` before the process stops if the initialize reply advertised close, and writes no `session/close` if it did not."
- id: ontic.harness.acp.req.failures_and_usage
  priority: must
  statement: "A JSON-RPC error with code -32000 in reply to `session/new`, `session/load`, `session/resume` or `session/prompt` ends the turn as `turn_failed` with reason :login_expired. S0a saw no quota error from agy or Grok, so on each a prompt error whose text names a quota, a rate limit or spent credits ends the turn as `turn_failed` with reason :quota, and the reset_at comes from an RFC 3339 time in its text or, failing that, from a fresh `Ontic.Usage` measurement. Antigravity reads `agy usage --json` for the unnamed profile and falls back to `agent-usage --tool antigravity --json` if the live read fails. Ontic ranks default windows by blocked state and then usage before checking their reset times. If the leading window lacks a valid reset, the reset stays unknown. Grok uses `agent-usage --tool grok` (`grok usage` reports one session's tokens, not the account's quota). Each `usage_update` becomes one `usage` event carrying the token counts it holds; the `session/prompt` result's usage becomes the turn's one usage event when no update carried tokens, so no turn counts its tokens twice. Grok puts that usage in the result's `_meta.usage`, which `Ontic.Harness.Grok` reads. Grok counts cached tokens inside its input tokens, so where its total is input plus output, input is Grok's input less the cached ones; Antigravity counts them beside its input already. Grok also says what the turn cost, in ticks of which 10,000,000,000 are a dollar. Both count thinking inside output, so `thinking` is a part of output and no total adds it."
- id: ontic.harness.acp.req.silent_turn
  priority: must
  statement: "When a harness answers `session/prompt` with end_turn after a turn with no text, or with none after its last tool call, the client asks the harness's module for the reason (`silence/1`). `agy acp` answers so when the model's server refused the request, and writes the error only to its own log, one file per process under `antigravity-cli/log` in its home. `Ontic.Harness.Antigravity` reads the end of the logs written since the prompt, and counts only an `agent executor error` line after the last prompt of a log that names this conversation, so no error of another process, an earlier turn or the call for a title. An error whose words name a usage limit or a quota that ran out ends the turn as `turn_failed` with reason :quota, as in ontic.harness.acp.req.failures_and_usage. The code 429 alone is no limit. Any other error is told in a notice in its own words and the turn ends as turn_error. With no such line, or a log Ontic cannot read, a turn that called tools is done, and one with no call ends with no reason named (ontic.runtime.session.req.silent_turn)."
- id: ontic.harness.acp.req.agy_unmodified
  priority: must
  statement: "`Launch.build` for Antigravity runs the agy agent shim by its absolute path with `acp` as the first argument, then `--add-dir` with the folder of Ontic's hook (ontic.harness.acp.req.agy_mcp_asks), and its argv never contains `--override_user_agent_name` or `--cloud_code_endpoint` for any definition, profile or permission. Every Antigravity session uses the one account: the launch env sets no HOME and no profile home, so agy runs on its one home, `~/.gemini` under Ontic's HOME (`Ontic.Harness.Antigravity.home/0` for the store), and the agy shim sets `AGENT_REALM_PROFILE=antigravity-default`. Ontic knows no second Antigravity profile and never rotates accounts."
- id: ontic.harness.acp.req.agy_no_tokens
  priority: must
  statement: "Ontic never reads or reuses Antigravity's login tokens. No token value from agy's credential files appears in an agy argv or env, a line Ontic writes to agy, an event, a log line or a database row."
- id: ontic.harness.acp.req.same_agent_any_harness
  priority: must
  statement: "On a starter with no registry Antigravity excludes default customizations. `session/new` for agy carries the definition version's instructions in `_meta.antigravity.systemPrompt.append`. For Grok they go in `systemPrompt` when its initialize reply advertised it, and otherwise at the top of the first prompt. The instructions go once per harness session, and a resume does not repeat them. On both, `mcpServers` lists Ontic's server and exactly the mcpd mounts of the definition version, with no other server. Both harnesses send mcpd's client token on mounted servers from the shared launch credentials, which stay out of launch inspection. On new, resume and load both send fresh mount headers containing the signed launch credential inline and matching its signed profile. The child env carries no mcpd launch credential. Grok's entries are HTTP. agy's entries are HTTP when S0a recorded that agy's HTTP MCP works, and otherwise each runs `priv/bin/ontic-mcp-stdio` from the release."
- id: ontic.harness.acp.req.mcp_bridge
  priority: could
  statement: "Built only when an agy release stops taking HTTP MCP servers; S0a showed agy 1.5.24 takes them, so G2 did not build it. `priv/bin/ontic-mcp-stdio` reads one JSON-RPC message per line on stdin, POSTs each to `ONTIC_MCP_URL` with an `Authorization: Bearer` header built from `ONTIC_MCP_TOKEN`, and writes each JSON reply as one line on stdout, in request order. A 202 reply writes nothing. It exits 0 when stdin closes and exits non-zero without sending anything when either variable is missing. The token comes only from the environment and never appears in its argv or on stdout."
- id: ontic.harness.acp.req.agy_floor
  priority: must
  statement: "An agy argv never carries `--dangerously-skip-permissions`, whatever the definition's permission or the config, so the owner's live pick of Ask me still reaches agy. A run-free agy session runs gate-answered: Ontic answers each `session/request_permission` at once from `Gate.classify/2` with no approval object, selecting allow_once on allow and reject_once on deny or hold. Run free has no shell floor (ontic.runtime.floor.run_free_no_floor), so every request gets allow_once except an unmounted server's tool and a Slack, Jira or mcpd-questions write, and no tool hold opens. The reply carries no reason, so the agent does not read the gate's text. Plugin hooks fire under `agy acp` before agy asks (S0a). When a hook of the owner's took the call through `POST /gate`, Ontic answers agy's first prompt for it from the verdict that check recorded, never a second check: a recorded allow allows, so an allowance the owner approved is spent once, and a recorded hold or deny rejects, so a hook that timed out after the gate opened a hold lets nothing run; a repeat request in the same turn gets a check of its own. A plugin hook sees a subagent's call by agy's bare toolCall.id, so for a `<conversation uuid>:<call id>` request Ontic reads the recorded verdict under the bare call id while it counts a repeat by the full id. Subagent calls sit outside the turn's cross-check (no `tool_started`) and meet the gate through `session/request_permission`, as Claude's and Codex's subagent calls stay out of the thread. Prompt completion clears the session's recorded verdicts, so an id reused in a later turn needs a fresh check. The thread shows no hook notice."
- id: ontic.harness.acp.req.agy_mcp_asks
  priority: must
  statement: "agy asks before every MCP call, whatever the owner's settings allow. agy loads the owner's own MCP servers, those of plugins and those of the project folder, and an allow rule or the Turbo preset would run their calls without a `session/request_permission`. So every Antigravity session starts with `--add-dir` on a folder of its own under the state root, whose `.agents/hooks.json` holds one `PreToolUse` hook for `call_mcp_tool`, `mcp_*`, `list_resources` and `read_resource` that answers `force_ask`. The hook is one shell `echo` with a fixed answer, since agy lets a call through when a hook fails. On a Mac with the desktop driver the file holds a second one for `run_command` (ontic.runtime.floor.desktop_pointer). Its name holds the session id, the folders have mode 0500 and the file 0400. A hook that cannot be written starts nothing. A resumed session gets it again, and it goes when the session ends. Ontic writes nothing into the owner's files. The gate then answers each request: Ontic's own tools at once in every mode, and a server the definition does not mount is denied."
- id: ontic.harness.acp.req.grok_launch
  priority: must
  statement: "`Launch.build` for Grok runs `grok agent --no-leader stdio` from the installed 1.0.70 binary by its absolute path, with `GROK_HOME` set to the chosen profile's home from the Grok profile registry. Its env unsets every name listed in the secret-env names file. `Ontic.Harness.Grok.argv/1` never adds `--always-approve`, run free or ask: with it Grok approves every call for the life of the process, so the owner's live pick of Ask me (ontic.runtime.floor.live_permission) could not reach the session. `--no-leader` keeps the session in the process Ontic started, also when the profile's config has `use_leader = true`: the shared leader outlives that process and Ontic, and runs a call whose hook got no answer once the hook's time is over. Without it Grok ends when the line to Ontic is gone, and the call does not run. Grok has the flag since its first public version."
- id: ontic.harness.acp.req.grok_hooks_floor
  priority: must
  statement: "Ontic answers every `x.ai/hooks` pre_tool_use request from `Gate.classify/2` on the session's row, in the session's current mode, without waiting for the owner. :allow allows the call. {:deny, :use_outbox} denies it with the outbox reason. {:hold, kind}, which only an ask-me session's call gets, writes one tool hold and denies with \"Held for the owner as hold h-N. You will get their answer as a message. Do not retry before then.\" with N the hold's number. A payload the gate cannot classify is denied, and so is a call the gate fails to check: a toolInput that is not an object, a shell command or apply_patch patch that is missing, empty or not a string, one whose toolInputTruncated is not false (Grok cuts toolInput strings past 128 KiB, and a cut command hides its end), and an MCP name with no server or no tool. Grok lets a call through when a hook times out or answers something it cannot read (S0a), so every `session/new`, `session/resume` and `session/load` registers the hook (`Ontic.Harness.Grok.hooks/0`: pre_tool_use on every tool, with a 600-second timeout)."
- id: ontic.harness.acp.req.grok_ask_him
  priority: must
  statement: "A Grok session runs with the definition's permission, or the one the owner picked for it live (ontic.runtime.floor.live_permission). Run free launches as ask does, with no `--always-approve`: Ontic answers each `session/request_permission` at once from the verdict the hook recorded, selecting allow_once, so none waits for the owner, and Run free has no shell floor, so its hook holds nothing (ontic.runtime.floor.run_free_no_floor). A run-free session the owner switches to Ask me asks them before its next call, and its hook holds the irreversible kinds again. With permission ask, each `session/request_permission` waits for the owner as `ontic.harness.acp.req.ask_him_pending` says. Grok asks only after its hook allowed the call, and it waits on an unanswered request until Ontic answers or cancels it: app-q02.48 saw no rejection in an hour (3,697 seconds), so the 600-second backstop the binary describes does not fire under `grok agent stdio`. A Grok profile whose own config always approves never asks, since Grok re-applies its mode before every turn (S0a), so such an ask session shows one notice saying it does not ask (`Ontic.Harness.Grok.yolo_notice/0`)."
- id: ontic.harness.acp.req.history_from_store
  priority: must
  statement: "`Harness.history/1` reads an agy session from agy's store files (`Ontic.Harness.ACP.AgyStore` `locate/1`, `read/1`, `window/3`, `call/2`, `head_prompt/1`, `search_prose/2`, `read_range/3`, caching `{db, wal}` metadata with `transcript_full.jsonl` fallback) and a Grok session from `$GROK_HOME/sessions` under the pointer's profile home, the `updates.jsonl` of the session's directory (`Ontic.Harness.Grok.history/1`). It never starts a harness process to read history and never sends `session/load` for a session that a live process holds. A session missing from storage returns {:error, :gone}. An agy tool call reads its name and input through `Ontic.Harness.Antigravity.tool/2`, as the gate reads them (run_command reads Bash with its command), so the thread words it the same as on Claude; a live ACP tool call's events carry its raw input and output for Session.Core, the output read from the call's content or, when that is empty, from the text its rawOutput carries (Grok's output_for_prompt, output or OkayOutput), as the store reads it back. A try agy stopped itself (step status 7, `ERROR` in the transcript) gives no text in history, windows or search, while its calls stay. A reply stopped halfway (status 6, `CANCELED`) keeps the text it has, marked `stopped`: the thread says so under it, `conversations.read` adds `[stopped halfway]`, and no helper, council or flow takes it as an answer. A reply with status 5, the history from before a compaction, stays. Live, text whose `messageId` names another step starts a new message, and when agy's store says it stopped the message before, `message_dropped` takes that one off the page. The agy store reader gets a thread window in one query-only SQLite invocation, with one extra prompt index to detect earlier turns. A stored call query selects only tool steps whose payload contains the hex-encoded call id and verifies the decoded id. Grok reads thread windows backwards within a 16 MB window cap, scans calls backward, keeps all chunks of the same prompt together and uses the byte offset for messages whose update names no model stream. The agy store reader allows up to 256 MiB of SQLite output. It kills sqlite3 and returns a readable store error if the output exceeds that limit or the read reaches 10 seconds."
- id: ontic.harness.acp.req.compaction
  priority: must
  statement: "Antigravity and Grok give `compacted`, live and stored, with one id, and their history has a `%{role: :compaction}` where it happened. Antigravity's is a checkpoint step of its store: the time, the tokens of the request that made it and the summary between its summary tags, with no cause, since the store names none. The live one is looked for at a turn's end. Grok says it in `auto_compact_started` and `auto_compact_completed`; one that failed or was cancelled is none, and a completed one with no start came from /compact. Its summary is the part of `compaction/segment_NNN.md` under the summary's heading, and NNN is how many were completed before it. A summary is read only when somebody opens it, by its id and never by a path (`AgyStore.compaction/2`, `Grok.Store.compaction/2`). Grok's number must be a whole one that the session's own `updates.jsonl` names, and the file must lie in that session's folder: a symlink, `../` and any other way out of it read as not found."
- id: ontic.harness.acp.req.reattach_once
  priority: must
  statement: "Reopening an agy or Grok thread while a turn runs shows each finished message once and then the running turn's events once, deduped by the harness message id where the updates carry one and by turn boundary where they do not. Grok's updates name no message but name their model stream (`_meta` promptId and streamStartMs, live and in `updates.jsonl`), so the live client and the store both name a Grok message `<promptId>:<streamStartMs>` of the update it opens on (`Ontic.Harness.Grok.Store.message_id/1`). Locking the phone mid-turn and reopening loses no event and repeats none. The prompt response clears the live turn's permission and tool deduplication state on success, cancellation or error."
- id: ontic.harness.acp.req.made_up_messages
  priority: must
  statement: "Role marks an agy model writes itself (a line that says only `user`, then `<USER_REQUEST>` or `The following is a <SYSTEM_MESSAGE>` at the start of the next) end its reply (`Ontic.Harness.ACP.MadeUp`), live, also when a mark is split over chunks, and from the store and the transcript. A mark in the middle of a line or in a fenced code block is a quote and stays, unless 20 line breaks come right before it. What follows the mark is `made_up` beside a stored message and `made_up_delta` live, never `text`, so history search, handoffs, helper answers and what other agents read leave it out. The thread shows it behind one line that opens, as plain text. A turn that made up messages, or in which agy stopped two or more replies, ends with a notice that offers a hand-off to a fresh session. Nothing is stopped or held."
- id: ontic.harness.acp.req.canary_model_free
  priority: must
  statement: "The ACP protocol canary for agy and Grok writes exactly one request, `initialize`, then stops the process, so `ontic-ship`, `/healthz` and the nightly `ProtocolCanary` job make no model call on either harness. A reply whose protocolVersion differs from the recorded one, or that lacks a capability the recording advertises, raises one `protocol_drift` pending item naming the harness; a harness that does not start or does not answer is `:no_answer`, never drift; a capability the reply adds is listed and is not drift, so an agy update that only adds a feature raises nothing. Grok's canary (`Ontic.Harness.Grok.canary/1`) runs under a GROK_HOME of its own that holds no login. agy's model-calling tests run only under `make e2e-agy`."
- id: ontic.harness.acp.req.agy_effort_suffix
  priority: must
  statement: "An Antigravity or Grok session that names an effort level launches with the model's suffix (gemini-4-neon at xhigh runs as gemini-4-neon-xhigh), and `configure/2` splits it into the model and agy's `thought_level` (Grok's `reasoning_effort`) from the options `session/new` lists, so an agy helper at xhigh sets model gemini-4-neon and thought_level xhigh."
- id: ontic.harness.acp.req.agy_skills_json
  priority: must
  statement: "Before an Antigravity chat or helper session starts, `Ontic.Runtime.start_session/2` merges the fixed `config :ontic, :hidden_skills` list into `exclude` in `<cwd>/.agents/skills.json` and preserves every unrelated key. Only Ontic-owned workdirs get the file, and worker worktrees are left alone. The recorded probe (test/fixtures/antigravity/probe_ow_skills_base.jsonl and probe_ow_skills_hide.jsonl, agy 1.5.25) proves it: with the file, pane-kit, relay and pathfinder leave `available_commands_update`, the copies under ~/.agents/skills included."
- id: ontic.harness.acp.req.agy_ontic_tools
  priority: must
  statement: "An agy session Ontic launches takes every Ontic tool. agy drops any MCP tool whose `mcp_<server>_<tool>` name falls outside ^[a-zA-Z0-9_-]{1,64}$, and Ontic serves wire names that fit (ontic.tools.wire_names). `Ontic.Harness.Antigravity.tool/2` reads `mcp_ontic_<wire name>` as `mcp__ontic__<wire name>` on Ontic's server, so Ontic allows the call at once and the thread reads it as the dotted tool. Two probes through Ontic's own launch path, agy 1.5.25, prove it: test/fixtures/antigravity/probe_ag_ontic_tools.jsonl, where an agy session calls ontology_search and it completes, and probe_ag_helper_reads_parent.jsonl, where an agy helper reads its Claude parent's thread with conversations_read. make e2e-agy runs both live."
- id: ontic.harness.acp.req.commands_and_status
  priority: must
  statement: "`available_commands_update` gives a `commands` event outside a load's replay, and agy sends one after a resume answers (test/fixtures/antigravity/probe_ow_resume_resume.jsonl). When the session opens, `ontic` and each mount go out as configured in an `mcp_status` event, and `ontic` turns connected when Ontic's /mcp serves the session `initialize` or `tools/list`, while Antigravity's other mounts stay configured. Grok's `_x.ai/mcp/server_status` updates the named server whatever its status: ready as connected, unavailable as failed with Grok's detail (probe test/fixtures/grok/probe_s3_commands_status.jsonl). Grok runs a leading `/name` itself (probe_s3_slash_context.jsonl: `/context` ended its turn with zero tokens), so on a session whose instructions ride the first prompt a command goes as typed and the instructions go on the next prompt that is not one."
- id: ontic.harness.acp.req.subagent_projection
  priority: must
  statement: "ACP has no subagent notification, so a `tool_call` whose tool is `invoke_subagent`, `spawn_agent`, `Agent` or `Task`, or whose `_meta.subagent` is a map, gives `work_started` after its `tool_started`: the id from `_meta.subagent`'s id or conversationId, else the call id (Antigravity takes the conversationId agy names in `_meta`, rawInput or a finished result), the name from role, Role, description, name or title, the type from type_name, TypeName, subagent_type or agent_type (both read by `Ontic.Harness.Subagent.identity/3`), and run_in_background. A `tool_call_update` whose `_meta.subagent` carries tokens, toolUses or lastTool gives `work_updated`, and the call's completed or failed end gives `work_done` with its result's words (a JSON result's summary, result, response, output or message) as the summary. A turn that ends, is cancelled or fails stops each foreground subagent still running (`work_done` stopped) before its `turn_done` and keeps a background one. The update variants subagent_started, subagent_progress and subagent_completed give the same events by subagent id, a harness module may take other unknown variants through `subagent_update/3`, and any other unknown variant still gives nothing. `Antigravity.subagent_history/3` reads a subagent's conversation from agy's store inside `<home>/antigravity-cli/conversations/`, found by its id or by the conversation its stored call result names. `Grok.subagent_history/3` answers `{:error, :unsupported}`, since Grok keeps a subagent's calls in its parent's session."
- id: ontic.harness.antigravity.req.own_work
  priority: must
  statement: "What agy runs by itself, from the recordings test/fixtures/antigravity/probe_own_*.jsonl. A `run_command` call with `WaitMsBeforeAsync` still open when the agent writes on gives job_started as a background command; one with `IsDaemon` also when the turn ends well, and its call then stays running past the turn until its own update ends it. A `schedule` call gives a timer with `DurationSeconds` or a loop with `CronExpression`, and ends with its call. Any end of the turn but end_turn stops them. `run_workflow` is a workflow (`untold?`): each conversation whose calls arrive while it alone runs is one of its agents, numbered in the order seen, and its page says that agy tells neither phases nor answers. `swarm` with action add is a worker agent, and its page says that Ontic cannot see the swarm's board."
- id: ontic.harness.acp.req.agy_background_subagents
  priority: must
  statement: "agy 1.5.27 runs `invoke_subagent` in the background, and Ontic follows each subagent until it ends. `Antigravity.subagent_call/2` marks the call `async_launch?`, so its `completed` update with no output (agy sends it about 50 ms after the launch) gives `tool_updated` and no `work_done`, while a `completed` update with output, or `failed`, ends the subagent. The turn's end finishes each launched subagent still running: `completed` on end_turn, `stopped` on cancel, error, max_tokens or refusal. While a subagent runs, agy sends its `tool_call`, `tool_call_update` and `session/request_permission` on the parent's stream with toolCallId `<conversation uuid>:<call id>` (`Antigravity.subagent_child/1`). Such a call never gives `tool_started` or `tool_updated`, so it stays out of the parent's work row and Evidence commands and out of the turn's cross-check. Each new one counts once toward its conversation, and while the conversation's work is live gives `work_updated` with that work_id, its running tool_uses count and its tool name as last_action. A conversation resolves to its launch, keeping the launch's call id as work_id: a live launch whose id already names the conversation, else the `invoke_subagent` call the parent's store names (`AgyStore.call_id_for_subagent/2` reads only tool-call steps whose decoded tool is `invoke_subagent`, gives up after 1.5 s, and returns nil without starting sqlite3 when the store file is missing), else the only launch no conversation has claimed, never a guess among several. An unresolved conversation keeps counting its calls and retries on each of its next 3 calls, and the call that resolves it gives one `work_updated` with the count so far. A conversation that never resolves, or whose store names a launch that has ended, gives nothing and never opens work under its own id. Once its work ends, a conversation stays closed across turns, so its late calls give nothing and never claim a later turn's launch. Its permission requests still go through the gate or ask, and `approval_requested` carries the work_id only while that work is live."
```

```spec-scenarios
- id: ontic.harness.acp.scn.initialize_identity
  covers:
    - ontic.harness.acp.req.client_info
  given:
    - "release 0.3.0 running"
    - "a fake `agy acp` and a fake `grok agent stdio` on PATH that replay the S0a initialize recordings and log every line they receive"
  when:
    - "triage-pm starts a session on Antigravity, then a scout agent starts one on Grok personal"
  then:
    - "the first line each fake receives is a request with method initialize, params.protocolVersion 1, params.clientInfo.name \"ontic\" and params.clientInfo.version \"0.3.0\", and no line either receives names another client"
- id: ontic.harness.acp.scn.wrong_protocol_version
  covers:
    - ontic.harness.acp.req.client_info
  given:
    - "a fake agy whose initialize reply carries protocolVersion 2"
  when:
    - "triage-pm starts a session on Antigravity"
  then:
    - "the fake receives no session/new, session/load or session/resume, and the session ends with reason :error"
- id: ontic.harness.acp.scn.load_replay_discarded
  covers:
    - ontic.harness.acp.req.resume_or_load
  given:
    - "an agy fixture whose initialize reply advertises load and not resume"
    - "a session pointer with harness session id s-7f3a whose stored conversation holds 4 messages"
  when:
    - "the owner sends \"What changed since Tuesday?\" to resume s-7f3a, and agy replays the 4 messages as session/update before answering session/load"
  then:
    - "the client writes session/load for s-7f3a, the 4 replayed updates produce no event, and the first event after the load is turn_started for the new message"
- id: ontic.harness.acp.scn.resume_preferred
  covers:
    - ontic.harness.acp.req.resume_or_load
  given:
    - "a Grok fixture whose initialize reply advertises both resume and load, and a pointer to session g-221"
  when:
    - "the session resumes g-221"
  then:
    - "the client writes session/resume for g-221 and never session/load"
- id: ontic.harness.acp.scn.neither_starts_fresh
  covers:
    - ontic.harness.acp.req.resume_or_load
  given:
    - "an agy fixture whose initialize reply advertises neither resume nor load, and a session that ended with :crashed"
  when:
    - "the owner sends their next message"
  then:
    - "`resumable?/1` is false, the client writes session/new, and the first prompt carries the handoff of the interrupted turn"
- id: ontic.harness.acp.scn.responses_out_of_order
  covers:
    - ontic.harness.acp.req.id_correlation
  given:
    - "an ACP client with requests 7 and 8 pending"
    - "an agent request session/request_permission with id \"perm-1\""
  when:
    - "the agent answers 8, then 7, then sends a response with id 99, and the owner denies perm-1"
  then:
    - "request 8 resolves with the first response and 7 with the second, id 99 resolves nothing, the pending map is empty, and exactly one reply carries id \"perm-1\""
- id: ontic.harness.acp.scn.five_thousand_chunks
  covers:
    - ontic.harness.acp.req.updates_lossless
  given:
    - "a fixture turn of 5,000 agent_message_chunk updates whose texts are \"1\" through \"5000\", then a session/prompt response with stopReason end_turn"
  when:
    - "the client handles the turn"
  then:
    - "exactly 5,000 text_delta events come out with texts \"1\" through \"5000\" in order, followed by one turn_done with stop :end_turn"
- id: ontic.harness.acp.scn.unknown_variant_ignored
  covers:
    - ontic.harness.acp.req.updates_lossless
  given:
    - "a running turn whose next updates are agent_message_chunk \"A\", an update with sessionUpdate \"hologram_frame\", and agent_message_chunk \"B\""
  when:
    - "the client handles the three updates"
  then:
    - "text_delta \"A\" and text_delta \"B\" come out in order, nothing comes out for hologram_frame, and the turn is still running with no turn_failed"
- id: ontic.harness.acp.scn.second_prompt_refused
  covers:
    - ontic.harness.acp.req.one_prompt
  given:
    - "an agy session with a session/prompt outstanding"
  when:
    - "a prompt command for \"Also check the Jira filter\" arrives"
  then:
    - "nothing is written to agy, the command returns {:error, :turn_running}, and the next session/prompt is written only after the first one's response"
- id: ontic.harness.acp.scn.irreversible_once_only
  covers:
    - ontic.harness.acp.req.once_only_irreversible
  given:
    - "a session/request_permission for Bash `rm -rf /Users/example/Documents/old-exports` offering allow_once, allow_always, reject_once and reject_always"
    - "`Gate.classify/2` returning {:hold, :delete} for it"
  when:
    - "the owner approves it, and a second identical request is denied"
  then:
    - "the first reply selects the allow_once option, the second selects the reject_once option, and no reply selects allow_always or reject_always"
- id: ontic.harness.acp.scn.ask_him_waits
  covers:
    - ontic.harness.acp.req.ask_him_pending
  given:
    - "an ask-me agy session and a session/request_permission with id 41 for Bash `mix test`"
  when:
    - "the owner has not decided, then taps Allow once on the approval object"
  then:
    - "before their tap no reply with id 41 is written and one ask hold and one approval_requested event exist; after it, one reply with id 41 selects the allow_once option and one approval_resolved event by :owner follows"
- id: ontic.harness.acp.scn.ontic_tool_no_ask
  covers:
    - ontic.harness.acp.req.ask_him_pending
  given:
    - "an ask-me Grok session"
  when:
    - "the agent sends session/request_permission for `ontology.search` on Ontic's MCP server"
  then:
    - "the client replies with the allow_once option at once, and no holds row and no approval_requested event exist for it"
- id: ontic.harness.acp.scn.stop_cancels_pending
  covers:
    - ontic.harness.acp.req.cancel_and_close
  given:
    - "a running agy turn with session/request_permission requests 12 and 13 pending"
  when:
    - "the owner taps Stop, and agy answers the session/prompt with stopReason cancelled"
  then:
    - "the client writes session/cancel, replies to 12 and 13 with outcome cancelled, and the turn ends with turn_done stop :cancelled"
- id: ontic.harness.acp.scn.close_when_advertised
  covers:
    - ontic.harness.acp.req.cancel_and_close
  given:
    - "a session on an ACP agent whose initialize reply advertised close, as agy 1.5.24's does, and one on an agent whose reply did not, both idle for 30 minutes"
  when:
    - "both sessions end with :idle"
  then:
    - "session/close is written to the first before its process stops, and the second receives no session/close"
- id: ontic.harness.acp.scn.login_expired
  covers:
    - ontic.harness.acp.req.failures_and_usage
  given:
    - "a running agy turn"
  when:
    - "agy answers session/prompt with a JSON-RPC error with code -32000 and message \"Authentication required\""
  then:
    - "the turn ends as turn_failed with reason :login_expired"
- id: ontic.harness.acp.scn.quota_with_reset
  covers:
    - ontic.harness.acp.req.failures_and_usage
  given:
    - "a Grok turn fed the modeled quota error in test/fixtures/grok/quota_error.json (S0a recorded none), with no reset time in its text"
    - "a fake `agent-usage --tool grok` reporting a reset at 2026-12-05T03:00:00Z"
    - "a usage_update earlier in the turn with 1,200 input and 340 output tokens"
  when:
    - "the client handles the turn"
  then:
    - "one usage event carries input 1,200 and output 340, and the turn ends as turn_failed with reason :quota and reset_at 2026-12-05T03:00:00Z"
- id: ontic.harness.acp.scn.agy_argv_clean
  covers:
    - ontic.harness.acp.req.agy_unmodified
  given:
    - "triage-pm v6 on Antigravity, tried once with permission run_free and once with ask"
  when:
    - "`Launch.build` runs for both"
  then:
    - "each executable is the configured absolute path of the agy agent shim, each argv is exactly \"acp\" and \"--add-dir\" with the folder of Ontic's hook and contains neither --override_user_agent_name, --cloud_code_endpoint nor --dangerously-skip-permissions, each env sets no HOME and no profile home, so agy runs on its one home, and the shim sets AGENT_REALM_PROFILE to antigravity-default"
- id: ontic.harness.acp.scn.no_token_reuse
  covers:
    - ontic.harness.acp.req.agy_no_tokens
  given:
    - "a tmp agy home whose credential file holds the fake token CANARY-AGY-TOKEN-4417"
  when:
    - "an agy session launches, runs a fixture turn and ends, and its history is read"
  then:
    - "CANARY-AGY-TOKEN-4417 appears in no argv, env value, line written to agy, event, log line or database row"
- id: ontic.harness.acp.scn.same_instructions_and_mounts
  covers:
    - ontic.harness.acp.req.same_agent_any_harness
  given:
    - "triage-pm v6 with instructions \"Cite every claim with its source.\" and mcpd mounts slack and sentry"
    - "S0a's record that agy's HTTP MCP works, and a Grok initialize reply that does not advertise systemPrompt"
  when:
    - "triage-pm starts a session on Antigravity, then on Grok, and each session is later resumed"
  then:
    - "agy's session/new carries \"Cite every claim with its source.\" in _meta.antigravity.systemPrompt.append and HTTP entries for ontic, slack and sentry only; Grok's first prompt starts with that text and its session/new lists HTTP entries for ontic, slack and sentry only; neither resume sends the instructions again"
- id: ontic.harness.acp.scn.swap_answers_and_drafts
  covers:
    - ontic.harness.acp.req.same_agent_any_harness
  given:
    - "triage-pm on Claude after the backfill, run from the deployed release under `make e2e-agy` for Antigravity and `make e2e` for Grok"
  when:
    - "the owner switches its harness to Antigravity, asks \"Who owns the export bug?\" and asks for a Slack reply draft, then repeats both on Grok"
  then:
    - "on each harness the answer cites at least one [[f-...]] fact whose source they accepted on the Claude run, the draft lands as an outbox draft hold, and nothing is sent"
- id: ontic.harness.acp.scn.bridge_forwards
  covers:
    - ontic.harness.acp.req.mcp_bridge
  given:
    - "a stub /mcp server on a test port, ONTIC_MCP_URL pointing at it and ONTIC_MCP_TOKEN set to tok-test-1"
  when:
    - "the bridge reads initialize with id 1, notifications/initialized, and tools/list with id 2 on stdin, the stub answers the notification with 202, and stdin closes"
  then:
    - "the stub receives 3 POSTs, each with \"Authorization: Bearer tok-test-1\"; stdout holds exactly 2 lines, the replies for ids 1 and 2 in that order; the bridge exits 0; and tok-test-1 appears in neither its argv nor its stdout"
- id: ontic.harness.acp.scn.bridge_missing_token
  covers:
    - ontic.harness.acp.req.mcp_bridge
  given:
    - "ONTIC_MCP_URL set and ONTIC_MCP_TOKEN unset"
  when:
    - "the bridge starts and reads a tools/list line"
  then:
    - "it exits non-zero and the stub receives no request"
- id: ontic.harness.acp.scn.agy_runs_free
  covers:
    - ontic.harness.acp.req.agy_floor
  given:
    - "an agent defined run_free on Antigravity"
  when:
    - "a session starts and the agent requests Bash `mix test`, then Bash `rm -rf /Users/example/Documents/old-exports`"
  then:
    - "the argv has no --dangerously-skip-permissions, the session runs at once and the thread shows no notice; both requests get the allow_once reply at once with no approval object and no hold"
- id: ontic.harness.acp.scn.agy_mcp_asks
  covers:
    - ontic.harness.acp.req.agy_mcp_asks
  given:
    - "a run-free agent on Antigravity"
  when:
    - "a session starts, ends its first turn and is ended"
  then:
    - "agy started with `--add-dir` on a read-only folder whose one hook answers `force_ask` for every MCP tool with no program on the PATH, and the folder is gone after the end"
- id: ontic.harness.acp.scn.agy_floor_holds_delete
  covers:
    - ontic.harness.acp.req.agy_floor
  given:
    - "a run-free agy worker on ticket app-42 started from the deployed release under `make e2e-agy`"
    - "a file probe.txt in a directory outside the worktree and outside every allowed delete root"
  when:
    - "the agent runs `rm` on probe.txt"
  then:
    - "the ask-me gate would hold the call, the run-free gate allows it, the file is gone, and no holds row and no approval object exist"
- id: ontic.harness.acp.scn.grok_env_scrubbed
  covers:
    - ontic.harness.acp.req.grok_launch
  given:
    - "a secret-env names file listing OPENAI_API_KEY and GH_TOKEN, both set in the BEAM env"
    - "a scout agent with permission run_free and a reviewer agent with permission ask, both on Grok personal, whose registry home is a tmp dir"
  when:
    - "`Launch.build` runs for each"
  then:
    - "the executable is the absolute path of the installed grok 1.0.70, the scout's and the reviewer's argv are both \"agent\", \"stdio\", with no --always-approve, GROK_HOME is the tmp home, and OPENAI_API_KEY and GH_TOKEN are unset in the env"
- id: ontic.harness.acp.scn.grok_hook_holds_delete
  covers:
    - ontic.harness.acp.req.grok_hooks_floor
  given:
    - "a Grok session the owner switched to Ask me"
  when:
    - "Grok sends x.ai/hooks pre_tool_use for Bash `rm -rf /Users/example/Documents/old-exports`"
  then:
    - "one tool hold h-N is written and the reply denies with \"Held for the owner as hold h-N. You will get their answer as a message. Do not retry before then.\" before the owner sees anything"
- id: ontic.harness.acp.scn.grok_hook_outbox_and_allow
  covers:
    - ontic.harness.acp.req.grok_hooks_floor
  given:
    - "a Grok session"
  when:
    - "Grok sends pre_tool_use for an mcpd Slack post tool, then for Bash `git status`"
  then:
    - "the first is denied with the outbox reason and no hold, and the second is allowed"
- id: ontic.harness.acp.scn.grok_hook_malformed
  covers:
    - ontic.harness.acp.req.grok_hooks_floor
  given:
    - "a Grok session"
  when:
    - "Grok sends pre_tool_use payloads with no tool name, a shell command with toolInputTruncated true or missing, a shell call with no command or a non-string one, a toolInput that is a string, a monitor call with no command, an apply_patch with no patch, and `slack__` with slack mounted"
  then:
    - "the reply denies each, the cut-short command with a reason that says Grok cut it, and no hold is written"
- id: ontic.harness.acp.scn.grok_runs_free
  covers:
    - ontic.harness.acp.req.grok_ask_him
  given:
    - "a scout agent with permission run_free on Grok personal"
  when:
    - "the agent runs Bash `mix test`, `rm -rf /Users/example/Documents/old-exports` and `curl -X POST https://hooks.slack.com/services/T0/B0/x`"
  then:
    - "Grok launched with no --always-approve, its hook allows each call, each request is answered allow_once at once with no approval object, and no hold is written"
- id: ontic.harness.acp.scn.history_from_files
  covers:
    - ontic.harness.acp.req.history_from_store
    - ontic.harness.acp.req.compaction
  given:
    - "a live agy session holding s-7f3a with its store files in the tmp agy home, a fake agy that logs every start, and a Grok pointer whose session file sits under the tmp GROK_HOME/sessions"
  when:
    - "the owner opens /sessions/:id for the agy session, then for the Grok session, then for a Grok pointer whose file was deleted"
  then:
    - "both readers return the stored messages, the fake agy logs no new start and no session/load, and the deleted one returns {:error, :gone}"
- id: ontic.harness.acp.scn.grok_reattach_mid_turn
  covers:
    - ontic.harness.acp.req.reattach_once
  given:
    - "the S0a Grok store through turn 2's first tool call, and turn 2's updates as the live session read them"
  when:
    - "a page reattaches with `OnticWeb.ThreadLive.Entries.reattach/3` while turn 2 runs"
  then:
    - "the store's reply and the live text_delta carry the same message id, and each prompt, reply and tool call shows once"
- id: ontic.harness.acp.scn.lock_phone_mid_turn
  covers:
    - ontic.harness.acp.req.reattach_once
  given:
    - "triage-pm streaming a 5-message turn on Antigravity under `make e2e-agy`, and on Grok under `make e2e`"
  when:
    - "the LiveView disconnects after message 2 and reconnects after message 4"
  then:
    - "on each harness the thread shows messages 1 to 5 and every tool event exactly once, in order"
- id: ontic.harness.acp.scn.canary_initialize_only
  covers:
    - ontic.harness.acp.req.canary_model_free
  given:
    - "fake agy and grok binaries that replay the recorded initialize reply and log every line they receive"
  when:
    - "the protocol canary runs for each, as ontic-ship, /healthz and the nightly ProtocolCanary job call it"
  then:
    - "each fake received exactly one line, an initialize request, and its process has exited"
- id: ontic.harness.acp.scn.canary_drift
  covers:
    - ontic.harness.acp.req.canary_model_free
  given:
    - "a fake agy whose initialize reply no longer advertises load, while the recording does"
  when:
    - "the nightly ProtocolCanary job runs"
  then:
    - "one protocol_drift pending item naming Antigravity exists, and no session/new was written"
- id: ontic.harness.acp.scn.agy_probe_ontic_tools
  covers:
    - ontic.harness.acp.req.agy_ontic_tools
  given:
    - "the recorded agy probe, where a session told to call ontology_search for Support triage ran it"
  when:
    - "the recording replays through Ontic.Harness.ACP with Ontic.Harness.Antigravity"
  then:
    - "the turn's one Ontic call is mcp__ontic__ontology_search, read as ontology.search, and it ends completed"
    - "agy's permission request for it is answered allow, with no approval_requested event"
    - "the answer reads Found 1 node for Support triage."
- id: ontic.harness.acp.scn.agy_helper_reads_parent
  covers:
    - ontic.harness.acp.req.agy_ontic_tools
  given:
    - "a parent session whose Claude transcript holds its thread, and helpers_ask called from it for an Antigravity helper"
  when:
    - "the helper runs its brief, which ends \"conversations_read reads its thread.\""
  then:
    - "the helper calls mcp__ontic__conversations_read, read as conversations.read, and the call completes"
    - "its answer quotes the parent's thread"
```

```spec-verification
- kind: tagged_tests
  covers:
    - ontic.harness.acp.req.models_catalog
    - ontic.harness.acp.req.commands_and_status
    - ontic.harness.acp.req.agy_effort_suffix
    - ontic.harness.acp.req.agy_skills_json
    - ontic.harness.acp.req.agy_ontic_tools
    - ontic.harness.acp.req.client_info
    - ontic.harness.acp.req.resume_or_load
    - ontic.harness.acp.req.id_correlation
    - ontic.harness.acp.req.updates_lossless
    - ontic.harness.acp.req.one_prompt
    - ontic.harness.acp.req.once_only_irreversible
    - ontic.harness.acp.req.ask_him_pending
    - ontic.harness.acp.req.cancel_and_close
    - ontic.harness.acp.req.failures_and_usage
    - ontic.harness.acp.req.silent_turn
    - ontic.harness.acp.req.agy_unmodified
    - ontic.harness.acp.req.agy_no_tokens
    - ontic.harness.acp.req.same_agent_any_harness
    - ontic.harness.acp.req.mcp_bridge
    - ontic.harness.acp.req.agy_floor
    - ontic.harness.acp.req.agy_mcp_asks
    - ontic.harness.acp.req.grok_launch
    - ontic.harness.acp.req.grok_hooks_floor
    - ontic.harness.acp.req.grok_ask_him
    - ontic.harness.acp.req.history_from_store
    - ontic.harness.acp.req.made_up_messages
    - ontic.harness.acp.req.reattach_once
    - ontic.harness.acp.req.canary_model_free
    - ontic.harness.acp.req.subagent_projection
    - ontic.harness.acp.req.agy_background_subagents
    - ontic.harness.antigravity.req.own_work
```
