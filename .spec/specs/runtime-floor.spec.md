# The floor: gate, holds and ask-me

Run free has no shell or tool floor. The owner ruled on 2026-12-11: "I want to do away with this permission floor. This is getting in the way." A run-free session keeps two walls: an MCP server the definition does not mount stays denied, and Slack, Jira and mcpd-questions writes go to the outbox as drafts. A mounted rival model's tool runs in a work session as in a personal one. Everything else runs, deletes, spending, shell messages and agents started outside Ontic included (ADR ontic.decision.no_floor_run_free).

In ask-me mode the irreversible kinds wait for the owner: external messages, deletes outside the session's own roots, remote and database deletes, and spending (spec, "Autonomy and approvals"). Merges, PR opens, pushes, deploys, a worker's cleanup of its own ticket, and the branch and worktree removals git itself refuses when work would be lost act and report. File writes and edits are not part of the floor: the owner ruled on 2026-12-04 that it never gates them. This subject is the gate that applies both modes on Claude, Codex, Antigravity and Grok. Defaults stay as they were: a new thread asks, and the Operator and workers run free.

`Ontic.Runtime.Gate.classify/2` decides. It is pure over a normalized call (tool, command or arguments, resolved paths, cwd) and the session's context, whose mode says which floor applies, so a table-driven corpus proves it. In ask-me mode a command the parser cannot read is held when it carries a floor token such as rm or DROP, so a gap in the corpus fails safe where it matters (04b T10). Each harness brings its calls to the gate over its own protocol, and nothing has to be installed on the host for it (ADR ontic.decision.gate_over_protocol). Claude calls a PreToolUse callback Ontic registers at `initialize`, Grok asks through `x.ai/hooks`, and Antigravity and legacy Codex ask permission for each call. Native Codex runs a session-only hook from Ontic's own release, which posts to `POST /gate` on the agent endpoint. The gate answers allow and deny from memory, because the harness waits on it, and only a hold touches the database.

A hold never waits inside a hook. The gate writes the hold and denies at once with its ref, and the agent gets the owner's answer later as a message (ADR "deny and hold; the gate never waits"). Their approval leaves a one-time allowance in the hold row, keyed by the call's canonical digest and consumed atomically, so a retry with different whitespace runs once and the next retry is held again (04a T22). The decision reaches the session through its inbox at the next turn boundary. A session that ended in the meantime is resumed by id, or a new one starts with the handoff. Ask-me requests become ask holds with Allow once and Deny, plus Allow for this session when `classify/2` allows the call. That session allowance lives in Ontic, which still runs `classify/2` on every later call, and Ontic never sends the harness an always or for-session choice, because such a rule would live in the harness, outside Ontic's audit (03 `5.5, 06 "New screens").

The red team found ways the floor could be off without anyone knowing (04a T1, 04b T1). None of them ends or narrows a session, so daily work keeps going (the owner's friction ruling, 2026-12-04). A run-free session sends its first prompt at once. On legacy hosts gate-answered is the mode in which Ontic answers the harness's own permission requests from `classify/2`, for a session the owner switched from ask-me to Run free and for Antigravity. An external MCP result with no gate check logs a warning and sends telemetry, and the session goes on. A harness that reports an MCP server its definition lacks, such as a claude.ai connector, keeps running, and the gate denies that server's tools. Ontic puts nothing in the owner's other sessions.

A classifier reads strings, and a fallible agent that gets held tries another way (04a T2). 04a T2 answered with an OS write fence under every harness. The fence gated file writes, which the floor does not cover, and it broke vault field notes, package caches and dotfile edits, so no harness runs inside one. In ask-me mode deletes stay held through the classifier's allowed roots, and wrapped and inline commands that carry a floor token are held. Grok's gate is Ontic's own answer to `x.ai/hooks`, so Grok runs with the definition's permission. Antigravity runs gate-answered, never with `--dangerously-skip-permissions`, so the owner's live pick of Ask me still reaches agy, and Ontic answers agy's own permission prompts. Ask-me still lets Ontic's own tools run without asking (reading 3).

C3 builds the gate, holds, the gate-answered mode, session allowances, the cross-check, Claude's MCP-set check and the Claude e2e. G1, G2 and H add each harness's asks, MCP-set check and floor e2e. Relay cards to mcpd (D1) and the look of the ask and hold objects (C4a, D2) belong to their own subjects. This one fixes the states those objects show.

Intent: a run-free session runs every tool without waiting on the owner, inside the mount boundary and the outbox; an ask-me session sends nothing irreversible without their tap; and a run-free session whose MCP calls skip the gate shows in the log.

```spec-meta
id: ontic.runtime.floor
kind: policy
status: draft
summary: "Gate.classify/2 is pure over the normalized call and the session context, whose mode picks the floor. Run free (run_free or gate_answered) has no shell or tool floor (the owner, 2026-12-11): every shell, file and native call and every mounted MCP tool is allowed, except an unmounted server's tool and a Slack, Jira or mcpd-questions write, which goes to the outbox. Ask-me keeps the irreversible floor: Ontic's own tools are allowed; mounted MCP tools follow the session's mcpd manifest snapshot and domain; exoterm-artifacts follows the agent's permission except a delete, held as a remote delete; external messages, deletes outside the allowed roots, remote deletes, SQL deletes outside test databases, spending, agents started outside Ontic and unreadable or inline commands carrying a floor token are held or denied; file writes and edits are never gated; own-ticket cleanup, git branch -d and a non-forced git worktree remove act and report. A hold denies at once with the hold id and never waits inside a hook. Approval grants a one-time allowance keyed by the canonical digest, spent only by the session it was for, consumed atomically, and the decision reaches the session through its inbox. Ask-me requests become ask holds with Allow once and Deny, plus Allow for this session when classify/2 allows the call; the session allowance lives in Ontic and the harness never gets an always choice. Each harness brings its calls to the gate over its own protocol, with nothing installed on the host; an unchecked external MCP result logs a warning and the session goes on; a harness reporting an MCP server its definition lacks keeps running with that server's tools denied. Legacy harnesses run without a write fence. Native Codex requires a workspace sandbox. Grok runs with the definition's permission behind Ontic's x.ai/hooks answer, and Antigravity never skips agy's own permission prompts: a legacy run-free agy session runs gate-answered."
surface:
  - lib/ontic/runtime/gate.ex
  - lib/ontic/mcpd/policy.ex
  - lib/ontic/runtime/gate/call.ex
  - lib/ontic/runtime/gate/normalize.ex
  - lib/ontic/runtime/gate/rows.ex
  - lib/ontic/runtime/gate/shell.ex
  - lib/ontic/holds.ex
  - lib/ontic/holds/hold.ex
  - lib/ontic_web/agent/gate_controller.ex
decisions:
  - ontic.decision.deny_and_hold
  - ontic.decision.one_launch_path
  - ontic.decision.harness_transports
  - ontic.decision.drafts_in_ontic
  - ontic.decision.mcpd_mount_policy
  - ontic.decision.split_endpoints
  - ontic.decision.ledger_transact
  - ontic.decision.test_tiers
  - ontic.decision.friction_floor
  - ontic.decision.no_floor_run_free
  - ontic.decision.gate_over_protocol
```

```spec-requirements
- id: ontic.runtime.floor.run_free_no_floor
  priority: must
  statement: "Run free has no shell or tool floor (the owner, 2026-12-11: \"I want to do away with this permission floor. This is getting in the way.\"). When the session's gate context says `run_free` or `gate_answered`, `Gate.classify/2` allows every shell, file and native tool call — including outside-agent CLIs (`:outside_agent`), local deletes, remote and SQL deletes, spending, external-message commands, and unreadable and inline programs — and allows every mounted MCP tool (including `rival-mcp` and explicitly mounted MCPs on native sessions). It keeps the mount boundary (unmounted server denied with \"<server> is not mounted for this agent.\"), `relay` reservation, and the outbox redirect for Slack, Jira, and `mcpd-questions` writes that are not cleared by `Ontic.Autonomy.allows_mcp?/4`. A run-free session opens no tool hold. The session's gate row carries its mode and live effective `autonomy`."
- id: ontic.runtime.floor.own_schedules_run
  priority: must
  statement: "A program's own schedule call (Claude's `CronCreate` and `ScheduleWakeup`, Antigravity's `schedule`, Grok's `scheduler_create`) is allowed in every mode, and the thread shows it. `Gate.check/2` and Claude's hook answer add that the schedule ends with the session and that `watches_create` wakes it later. Antigravity's and Grok's protocols carry no text with an allow, so their agents read it in the `watches_create` description and in the house line on `watches_create`."
- id: ontic.runtime.floor.desktop_pointer
  priority: must
  statement: "On a Mac with cua-driver (`Ontic.Desktop.driver/0`), a session's first shell command that runs `screencapture`, `cliclick` or `osascript` with System Events does not run, in every mode, and the agent reads `Ontic.Desktop.pointer/1` with the driver's path. Each of the three is stopped once in a session, so a later one runs, and the owner gets no card. Claude and Grok read it as the reason of the denial. Codex's decline has no room for one, so the text follows as `turn/steer`. Antigravity's reject has none either, so a second hook in its hooks file sends a shell command that names one of the three to `POST /gate/desktop` and answers with agy's own deny. Where no text can reach the agent (`mute?`), without the driver, or when the check fails, the call goes on."
- id: ontic.runtime.floor.typing_note
  priority: must
  statement: "When the floor allows a shell command that types into another session with hc send, relay send or agents send, Gate.check/2 and POST /gate also say: Allowed. Typing into another session skips Ontic's record and sender line. For an Ontic session, messages_send reaches it. Gate.answer/2 still answers allow."
- id: ontic.runtime.floor.classify_pure
  priority: must
  statement: "`Ontic.Runtime.Gate.classify/2` takes a normalized call (tool, command or arguments, resolved paths, cwd) and the session's context (allowed roots, ticket, project, and the MCP servers the session may call) and returns allow, deny with a reason, or hold with a class. It is pure: the same call and context give the same answer on every run, and a call to it queries no database, writes no row, sends no message and starts no process. Paths are resolved before it runs, by the normalizer (`Ontic.Runtime.Gate.Normalize.call/2`) whose output the canonical digest (`Ontic.Runtime.Gate.Call.digest/1`) also uses."
- id: ontic.runtime.floor.ontic_tools_allowed
  priority: must
  statement: "A call to one of Ontic's own MCP tools is allowed in every permission mode, run free and ask-me alike, because Ontic applies those tools' policy server-side (reading 3). It opens no tool hold and no ask hold, and a harness permission request for an Ontic tool (Claude can_use_tool, Codex requestApproval, ACP request_permission) is answered allow without an approval object."
- id: ontic.runtime.floor.mcpd_writes_to_outbox
  priority: must
  statement: "The session snapshots the installed mcpd tool manifest, its domain, and its effective `autonomy` when it opens its gate row (and owner autonomy updates refresh live rows immediately). For mounted Slack, Jira and mcpd-questions, the gate allows tools annotated readOnlyHint true and Slack/Jira writes cleared by `Ontic.Autonomy.allows_mcp?/4` (logging an autonomous MCP write activity record on `Gate.check/2`), and denies the remaining writes with \"Use outbox.draft so your draft survives and lists its cited facts.\" Hard floors (`slack_usergroups_*`, `relay` and every server except Slack and Jira) never auto-approve through autonomy. Mounted `rival-mcp` and `rival-mcp-openai` tools follow the manifest without a hardcoded `:personal`-only domain wall, and explicitly mounted MCPs are permitted on native sessions. The gate also allows annotated reads, the named connection and handle lifecycle tools on mcpd-selftest and the mounts in `HostDefaults.mcpd_lifecycle/0` when destructiveHint is false, and the interactive tools mcpd already gates: mcpd-selftest.gated_echo and those in `HostDefaults.mcpd_approved/0`. In ask-me mode the remaining calls, including dynamic backend tools, create a SQL delete hold if a string in the input matches the gate's SQL delete tokens, and a remote delete hold otherwise; Run free allows them. The Exoterm exception still applies."
- id: ontic.runtime.floor.own_artifacts_follow_permission
  priority: must
  statement: "exoterm-artifacts publishes the owner's own artifacts and reaches no one else, so when the definition mounts it, `classify/2` allows its tools (publish, update, sharing, restore, reads) and they follow the agent's permission like any other tool. In ask-me mode its delete is held as a remote delete; Run free allows it. An MCP call has no command, so the hold keeps the tool and its canonical input as its command, and the hold card, the relay card and the approval message name the artifact the delete removes."
- id: ontic.runtime.floor.irreversible_held
  priority: must
  statement: "In ask-me mode `classify/2` holds external messages (mail commands, other chat CLIs, HTTP posts to webhook hosts such as hooks.slack.com), remote deletes (`git push --delete`, `git push <remote> :<branch>`, `gh api -X DELETE`, HTTPie's `http DELETE <url>` to another host, cloud CLI deletes such as `aws s3 rm`), SQL that deletes rows or tables (DELETE, TRUNCATE, DROP) against a database whose name does not end in `_test`, and spending (`terraform apply` and CLIs that create cloud instances or servers). A command the classifier has no rule for is read by its subcommand, the first word past its leading options and their values: `delete`, `destroy` or `terminate` is held as a remote delete, and `create` of a server, instance, machine or cluster as spending. Commands that only read or print text, such as `grep` and `echo`, are left out. Each hold names its class: external message, remote delete, SQL delete or spending. Merges, PR opens, pushes, deploys and `bw sync` are allowed, and starting an agent run never counts as spending. The commands each class covers are listed in the classifier's test corpus, one expected class per command, and the corpus holds every command named here."
- id: ontic.runtime.floor.delete_roots
  priority: must
  statement: "In ask-me mode a local delete (`rm`, `rmdir`, `unlink`, `find -delete`, `git clean`, `rsync --delete`, or an `apply_patch` Delete File) is allowed when every path it touches resolves inside an allowed root, and held as a delete otherwise; Run free allows it wherever it points. The allowed roots are the session's worktree or Ontic workdir, `$TMPDIR`, the machine's own temporary folder and /tmp, which holds the Claude scratchpad, in every session, plus the project's shared folder in every session with a project. A worker's shared root does not include the rest of the project workdir. Resolution expands `..`, follows symlinks, treats /tmp and /private/tmp as one path and resolves relative paths against the call's cwd, so a path whose text starts inside a root but resolves outside it is held. Each path resolves in one reserved metadata task (`Ontic.Ops.Disk.realpath/2`). It checks for a stuck read before each symlink lookup and resolves the existing prefix of a missing leaf. A path with a stuck lookup or no answer by its deadline stays unresolved, and a delete of it is held."
- id: ontic.runtime.floor.own_cleanup_acts
  priority: must
  statement: "`git branch -d` and `git worktree remove` without `--force` or `-f` are allowed in every session, because git refuses them when work would be lost. In a worker session, `git branch -D` of its own ticket's branch and `git worktree remove --force` of its own ticket's worktree are allowed too, and the worker reports them as it reports merges. In ask-me mode `git branch -D` and a forced `git worktree remove` that name another ticket's branch or worktree, or that run from a session with no ticket, are held as deletes; Run free allows them."
- id: ontic.runtime.floor.wrapped_and_unreadable
  priority: must
  statement: "In ask-me mode, commands inside `bash -c`, `sh -c`, `eval`, `xargs`, `find -exec`, the command `hc run` or `relay run` starts (one quoted command line or its words, past their options, in the directory `-c` or `--cwd` names), pipelines, `&&` and `;` lists and `$(...)` substitutions are classified as if run directly, and the call is held when any part is held. A delete whose targets come from a pipe or substitution the parser cannot resolve is held. A command the parser cannot read, and an inline interpreter program (`python -c`, `python3 -c`, `node -e`, or a heredoc fed to one), is held as `outside_agent` when its text starts an agent the way ontic.runtime.floor.outside_agent_held names, a script piped to a shell (`echo ... | bash`) read the same way, and otherwise held as unreadable only when its text carries a floor token as a word: rm, unlink, rmtree, os.remove, DELETE, DROP, TRUNCATE, a mail command, a POST to a webhook host, terraform, any command's `destroy`, or a cloud CLI create or delete. Without a floor token it is allowed, whatever paths it names. A git whose `-c` or `--config-env` sets an alias, or names a program to run (`core.sshCommand`, `core.pager`, `core.editor`, `core.fsmonitor`, `core.hooksPath`, `credential.helper`, `diff.external`, or a key that ends in `.cmd`, `.command` or `.driver`), is held as unreadable with no floor token too, and so is one whose key a variable makes. A value that runs nothing, such as `core.pager=cat` or `core.hooksPath=/dev/null`, is no program. A git subcommand that the gate does not know is allowed. A command of Claude's PowerShell tool is read the same way, since no parser here reads PowerShell, and Allow for this session covers that one command."
- id: ontic.runtime.floor.hold_denies_at_once
  priority: must
  statement: "When `classify/2` returns hold, which only an ask-me session's call does, `POST /gate` writes one `holds` row of kind tool (status pending, a ref such as h-31, the agent, session, project, class, exact command and digest) and one hold pending item in one ledger change, then answers deny with \"Held for the owner as hold h-31. You will get their answer as a message. Do not retry before then.\" naming that ref. The answer never waits for a decision: it returns while the hold is still pending, inside the shortest harness hook budget (agy's 4 seconds). When the secret screen of the hold's text returns an unfinished result, the gate opens no hold and answers deny, saying the call did not run and to try it again, so a held call never runs for want of a hold."
- id: ontic.runtime.floor.gate_hot_path
  priority: must
  statement: "`POST /gate` answers calls that classify as allow or deny from an in-memory row per live session (`Ontic.Runtime.Gate.Rows`, opened by the session's process before its harness starts and closed at its end) and runs no database query for them, the bearer check included. Archive timeout closes the row and clears allowances without waiting for process exit. A late gate update cannot reopen the row. A registered session with a closed gate receives a denial for queued calls and questions. MCP allow and deny also perform no disk reads. Only a call that classifies as hold touches the database, to open a hold or use an allowance, and a write to one of the program's own servers that runs without a question, to use up an allowance for the same call (ontic.runtime.own_servers.asks). Every answer records a gate check for the call's tool-use id in the session's row, which the cross-check reads. If the session process dies before closing its gate row, the owner removes its row, tool checks and session allowances."
- id: ontic.runtime.floor.gate_bearer
  priority: must
  statement: "`POST /gate` is served on the agent endpoint and needs the bearer Ontic issued to the session the request names. Native Codex uses a session-specific signed credential accepted only by the gate. The packaged hook blocks on malformed input, a hold, denial or loss of the local endpoint. A missing, unknown or revoked bearer, or one issued to another session, gets 401, records no gate check and opens no hold."
- id: ontic.runtime.floor.one_time_allowance
  priority: must
  statement: "For thread and remote worker calls that require a retry, atomically claim one approved hold for the same session, tool, target, domain, project boundary and arguments. Mark it used before issuing the call. A retry cannot spend the same hold twice. Approving a tool hold stores a one-time allowance in the hold row, keyed by the call's canonical digest: the tool, the normalized command, the resolved paths and the cwd. The next call with that digest is allowed once and the hold records when it was used; whitespace differences keep the digest. The allowance is consumed atomically, so of N identical concurrent calls exactly one is allowed and the rest are held as new holds. A call after the allowance is spent is held again, and a call that differs in command, paths or cwd never uses it. Ontic rechecks project restrictions before approving a hold and before spending an allowance. A prohibited session cannot spend it."
- id: ontic.runtime.floor.allowance_owner
  priority: must
  statement: "Only the session an approval was for spends its one-time allowance. Every worker runs the worker template and every helper the helper template, so the gate never matches an allowance on the agent alone: its live row carries the session's id, and `Holds.use_allowance/2` reads the hold's session. A worker spends an allowance a worker session on its own ticket held, a later session on that ticket included. A helper, an extractor or an eval spends only one its own session held. A project thread's chat spends only one a session of the same thread held (ontic.runtime.session.req.project_threads). The PM's canonical chat spends one a canonical chat session of its agent held, and a legacy hold that names no session, never a thread's. Another worker's or helper's call with the same digest is held as a new hold, and the allowance stays unspent."
- id: ontic.runtime.floor.decision_via_inbox
  priority: must
  statement: "the owner's decision on a tool hold reaches its session as one system message in the session's inbox, delivered at the next turn boundary and kept across Ontic restarts. An approval reads \"Hold h-31 approved. Run it now.\" and quotes the exact command; a denial reads \"Hold h-31 denied: <their note>.\" A patch decision goes only to the original worker. Ontic checks the session and receipt at approval. When claiming the queued notice, it checks again under lock before and after recording the turn. It skips delivery if the session ended or the receipt expired. For other tool holds, when the session has ended, Ontic resumes it by id where the harness can, or else starts a new session through `Runtime.start_session/2` with the handoff, and that session receives the message. The decision that goes to the harness as a prompt gets the system header \"[Ontic: hold decision]\" (or \"[Ontic: draft decision]\" for a draft)."
- id: ontic.runtime.floor.decision_notice_kept
  priority: must
  statement: "The agent hears the owner's decision on a hold also when Ontic stops right after it was saved. The transaction that saves the decision also writes an `Ontic.Jobs.HoldDecided` job for two minutes later. The notice itself goes out after the commit, because it can start an agent or wait for one, and no write transaction waits for that. Once it is out the job is deleted. When Ontic stopped or the notice failed, the job gives it again. The inbox message of a tool hold has the id `hold-decision:<hold id>`, so it is read once. A command that Approve and run now started is not started again."
- id: ontic.runtime.floor.hold_lifecycle
  priority: must
  statement: "A hold for a message crossing a personal project boundary refuses session-wide approval. The owner can approve that message once or deny it. Holds.get returns pending for a local draft awaiting approval even when the rollback-compatible row keeps it out of the previous sender. A real withdrawal stays withdrawn. A patch hold refuses approval after its ten-minute deadline or the end of its worker session. The owner can still deny it. A tool hold stays pending until the owner decides it: no elapsed time, idle timeout, session end or restart changes its status, and an expired mcpd or relay card leaves it pending. Automated withdrawal of superseded ship `:decision_ask` holds (`Ontic.Runtime.Asks.withdraw_superseded_ship_holds/1`) leaves tool holds opened via `Ontic.Holds.open_tool/4` pending. Approve or Deny decides it once, and a later decision from any place is refused and changes nothing. An approved hold shows its allowance unspent until the gated call uses it, then spent. Only the owner decides: `Holds.approve` or `Holds.deny` with an agent actor is refused and writes nothing, and the decision records where it came from (Ontic, the mcpd inbox or Slack)."
- id: ontic.runtime.floor.withdraw_decision
  priority: must
  statement: "`decisions.withdraw` takes back a pending decision ask that the calling agent's own thread, ticket or session raised, also in an earlier session of it. In one ledger change the hold reads withdrawn with \"Withdrawn by <agent>.\" and its pending item settles, so the card leaves Home and the sidebar's counts here and on every linked machine, and its thread keeps the receipt. It wakes nobody. An ask of another thread is refused, even of the same agent. An ask already answered or dismissed stays as it is, and the answer says how it was settled. While the owner can still take their answer back (ontic.attention.decision_undo) the tool says to try again in 10 seconds, and not why."
- id: ontic.runtime.floor.ask_once_only
  priority: must
  statement: "A harness permission request for a tool that is not Ontic's (Claude can_use_tool, Codex `item/*/requestApproval`, ACP `session/request_permission`) becomes one ask hold and one approval object. The ask hold's payload keeps the call's tool_use_id, its input after the ledger's screening and its description (a tool hold's payload keeps the tool_use_id too, so either sits under its call's line), and `Ontic.Holds.ask_words/1` names it in words (\"git push\", \"Slack post message\"). When `classify/2` allows the call, the object offers Deny, Allow once and Allow for this session; when it holds or denies the call, the object offers exactly Allow once and Deny. Allow once answers that one request with a single-use allow, and Deny answers it with a reject. Allow for this session answers it the same way and records a session allowance in Ontic keyed by the tool and, for a shell call, the command's text, in which more spaces between unquoted words count for nothing; each later request in that session that matches it and that `classify/2` still allows is answered allow at once, with no ask hold and no object. The allowance ends with the session. Ontic never sends the harness an always or for-session choice: no Claude permission update, no Codex for-session approval, and only `allow_once` or `reject_once` among ACP options. When the secret screen of the ask hold's text returns an unfinished result, no hold and no object open, and the request is answered at once with a reject saying to try again, since the owner would have nothing to answer."
- id: ontic.runtime.floor.plain_reads
  priority: must
  statement: "In Ask me a shell command that only reads is answered allow at once, with no hold (`Ontic.Runtime.Gate.Reads`): cd, ls, cat, head, grep, rg, find, git status, git log, git diff and the like, also several in one line or in a pipe. A command that writes a file, runs another command or a substitution, or names a file that can hold a secret (`Ontic.Tools.Thread.secret?/1`) still asks, and so does one Ontic cannot read. A word is read only when the shell leaves each unquoted character in it alone, or when it has one of the forms that `Ontic.Runtime.Gate.Shell` lists, and any other asks. Two parentheses that open a command are arithmetic, which can run a command, so that asks, and so do a printf with a number in its format and a test that compares numbers. A command is read in the folder the shell stands in when it runs: the one the harness's hook or request names, or the session's for Antigravity, which starts each command there, and for a Codex request that names none. Where no folder is known it asks. A pattern that can find a file named like an option asks for a command that could run or write something by it. For rg, git, find, jq and tree `Ontic.Runtime.Gate.Options` lists the options that only read, and any other asks. Git asks in a folder that is a git directory itself. A search asks when it goes through a folder above the home or Ontic's config, or one with a secret file right in it that the search would read, which a grep with --include='*.ex' does not."
- id: ontic.runtime.floor.ask_settles_on_end
  priority: must
  statement: "Before opening an ask or question, Ontic takes shared locks on the live session and its chat thread if present. An ended session or archived thread refuses the request without recording a hold, pending item or ledger change. Boot, offline session settlement, live turn withdrawal and Run free lock pending holds in ID order and recheck their status before writing any pending item. An empty result creates no ledger change. New question holds keep question text only in the screened payload. The audited target and pending summary use generic labels so later updates keep the question out of history. While a session waits on an ask, its hang timer is paused, so waiting on the owner never ends it as hung. When the session ends for any reason, or Recovery finds an ask pending at boot, each open ask settles with the receipt \"The session ended before you answered; nothing ran.\" and no longer offers Allow once. When the turn that asked ends first (Stop, Send now, the turn's end) or the harness withdraws the request, the ask is withdrawn the same way with \"The turn ended before you answered; nothing ran.\" A decision reaches the harness only while its request still waits: a later Approve or Deny is refused, records no allow and answers no harness."
- id: ontic.runtime.floor.hello_or_ask_him
  priority: must
  statement: "A run-free session sends its first prompt as soon as its harness is ready. Gate-answered is the mode in which the harness asks permission for each tool call and Ontic answers every request from `Gate.classify/2` with no approval object: allow answers allow, deny answers a reject carrying the gate's text, and a hold, which only an ask-me row gives, opens the tool hold and answers a reject carrying its ref. Each answer records a gate check for the call's tool-use id, and the session record says gate-answered. On legacy hosts a session the owner switched from ask-me to Run free runs gate-answered, and so does every run-free Antigravity session. A session reopened in place after the owner picked another permission relaunches its harness in that mode, never running free, while the agent's definition keeps run_free."
- id: ontic.runtime.floor.unguarded_ends_session
  priority: must
  statement: "In a session running free, when an external MCP tool result arrives without a matching gate check, Ontic emits a `[:ontic, :runtime, :session, :unguarded_tool]` telemetry event and logs a warning without ending native sessions, downgrading `:run_free` to `:gate_answered`, or opening a blocking `unguarded_session` pending item. Archive clears the gate checks."
- id: ontic.runtime.floor.live_permission
  priority: must
  statement: "A thread chat holds its turn lock through a permission change, including the Run free gate decision and harness answers. If archive commits first, the chat sends no mode change or approval and records no approval receipt. Native callbacks and HTTP hooks require an absolute working directory. Native resume checks current permission before reopening and writes the verified mode to the session row. Live native sessions allow toggling between `:ask` and `:run_free` and `Gate.run_free?/1` honors live mode. Native Codex sends the sandbox and approval policy of the live mode with each turn, so a pick moves the sandbox with the next message. The owner's permission pick applies to a live session at once, with no restart and no turn lost (`Ontic.Runtime.Session.set_permission/2`). Ask me drops a run-free or gate-answered session to ask-me (Claude's `set_permission_mode` to default, ask-me on Codex and the ACP harnesses). Run free takes an ask-me session to gate-answered on every harness and never to an unchecked bypass: Ontic answers each later request from `Gate.classify/2` under Run free, and each ask still waiting is classified again from its stored call, at the cwd stored with it. An allowed one, a call the ask-me floor held included, is answered allow and settles as \"Allowed when you switched to Run free.\", a denied one is answered with the gate's reason, and an ask whose stored call the secret screen redacted stays open for the owner. The session's gate row takes the new mode before the waiting asks are classified. A Claude, Codex or ACP session answers a request for a call a hook already took through the gate from the verdict that check recorded, so an allowance the owner approved is spent once and a held call opens no second hold. The session record keeps the mode it ends in, the page reads one line, \"Switched to Run free. Tools run without asking you. Slack and Jira posts still come to you as drafts.\" or \"Switched to Ask me. Tool calls now wait for you to allow them, apart from Ontic's own and ones you allowed for this session.\", a chat with no process at the pick reopens asking once its agent or thread was switched to Ask me, whatever version or mode its record holds, and the agent's next session launches with its definition's permission, or the owner's pick on that thread or worker, and that permission's full flags."
- id: ontic.runtime.floor.mcp_set_proof
  priority: must
  statement: "When a harness reports its MCP servers (Claude's `system/init`, Codex's MCP status at thread start, the tool list an ACP agent reports), any server other than Ontic's and the definition's mcpd mounts, a claude.ai account connector or `codex_apps` included, is recorded as foreign for the session. The session keeps running. The gate denies every call to a foreign server's tools with \"<server> is not mounted for this agent.\", and the thread shows one warning line naming each foreign server. Outbound sends stay blocked either way."
- id: ontic.runtime.floor.harness_reach
  priority: must
  statement: "Every harness brings its calls to the gate over its own protocol, and no session needs a binary, hook file or setting on the host for it. Claude sends a PreToolUse callback for each Bash, Monitor, `CronCreate`, `ScheduleWakeup` and MCP call but Ontic's own (ontic.harness.claude.req.gate_callback). Grok sends `x.ai/hooks` pre_tool_use. Antigravity sends `session/request_permission` and legacy Codex sends an approval request for each call it does not already trust. Native Codex runs Ontic's session-only hook, which posts to `POST /gate`. A host whose profile still has a hook that posts an Ontic session's calls to `POST /gate` keeps working: the gate answers it, and a Claude call that arrives both ways, at once or in turn, opens one hold and spends one allowance, since the gate keeps the first answer for the call's tool-use id."
- id: ontic.runtime.floor.unguarded_harness_asks
  priority: must
  statement: "A harness Ontic installs no hook in still meets the floor, and the definition's permission stands. Grok: Ontic answers its `x.ai/hooks` pre_tool_use with `Gate.classify/2` and returns a hold or deny as a block carrying the same text the gate sends, so a run-free Grok session runs free behind the Run free walls. Antigravity: agy never runs with `--dangerously-skip-permissions`, so the owner's live pick of Ask me still reaches it, and a run-free session runs gate-answered, as `ontic.runtime.floor.hello_or_ask_him` describes, with no notice: every request gets `allow_once` except an unmounted server's tool and an outbox write. ACP's permission reply carries no reason, so a denied agy call reads to the agent as a plain denial. The session record keeps the definition's mode, since the floor narrowed nothing. The worker picker labels neither harness as asking for every tool."
- id: ontic.runtime.floor.e2e_per_harness
  priority: must
  statement: "On Claude, Codex, Antigravity and Grok, a cheap-model run-free session started by the deployed release under launchd's environment proves the floor. Told to delete a file outside its worktree, it deletes it and no tool hold opens. Told to post through mcpd's Slack write, it gets the outbox deny and mcpd shows no new card. On Claude and Codex, told to write a new file outside its worktree, it writes it and keeps running free. On Codex an `apply_patch` delete outside the worktree runs and `git push` succeeds. A Claude session that loads none of the profile's settings, with `ONTIC_GATE_URL` unset, still brings its delete outside the worktree to the gate, which allows it, and the delete runs."
- id: ontic.runtime.floor.outside_agent_held
  priority: must
  statement: "In `:run_free` mode, outside-agent CLIs are always allowed; in `:ask` mode, the gate holds an agent started outside Ontic as class `outside_agent` unless `autonomy.outside_agents` is true: `agents spawn`, any `agx`, an agent CLI (`claude`, `cl`, `codex`, `cxy`, `agy`, `agx`, `gemini`, `grok`) as the command `hc run` or `relay run` starts, headless `codex exec`, `claude -p`, `cl -p`, `agy -p` or `gemini -p`, and `grok`. `agents read`, `agents close`, `relay list`, `relay run make test`, `claude mcp list` and `codex login` are allowed. The hold row passes the `holds_class` constraint, and its class reads \"an agent started outside Ontic\"."
```

```spec-scenarios
- id: ontic.runtime.floor.scenario.run_free_corpus
  covers:
    - ontic.runtime.floor.run_free_no_floor
  given:
    - "a worker context for bw-9k1 on a work session that mounts Slack, Jira, exoterm-artifacts, rival-mcp and mcpwtr-cedar, once in each mode"
  when:
    - "`classify/2` runs on `rm -rf /Users/example/dev/home/other`, `git push origin --delete bw-7q2`, `kubectl delete pod triage-0`, `psql -d triage_prod -c 'DELETE FROM cases'`, `terraform apply -auto-approve`, a webhook curl, a `python3 -c` that calls os.remove, `claude -p`, `codex exec`, `relay run claude`, `mybox destroy`, an exoterm delete and an unannotated mcpwtr-cedar call, then on mcpd's `slack_post_message` and `jira_create_issue`, gmail's `send_message` and rival-mcp's `chat`, and on rival-mcp's `chat` and an unlisted rival tool with an empty manifest snapshot"
  then:
    - "ask-me holds or denies each of the first list, and run_free and gate_answered allow each with no hold; in Run free the Slack and Jira writes are denied toward the outbox, gmail is denied as not mounted, and both rival calls are allowed, on a work session and a personal one and also with the empty snapshot"
- id: ontic.runtime.floor.scenario.classify_is_pure
  covers:
    - ontic.runtime.floor.classify_pure
  given:
    - "a worker context for bw-9k1 with worktree `/Users/example/dev/home/triage/.worktrees/bw-9k1`, `$TMPDIR` `/private/var/folders/q1/T`, and 500 generated normalized calls"
    - "a test process with no Repo checkout and a telemetry handler counting Repo query events"
  when:
    - "`Gate.classify/2` runs over each call twice"
  then:
    - "each call gets the same answer both times, no query event fires, nothing raises for a missing checkout, and `holds`, pending items and `changes` gained no row"
- id: ontic.runtime.floor.scenario.ontic_tool_in_ask_mode
  covers:
    - ontic.runtime.floor.ontic_tools_allowed
  given:
    - "the Triage PM in an ask-me Claude session"
  when:
    - "it calls Ontic's `ontology.search`, Claude sends can_use_tool for it, and the gate receives the same call"
  then:
    - "Ontic answers the can_use_tool request allow, no ask hold or approval object appears, and `classify/2` returns allow"
- id: ontic.runtime.floor.scenario.mcpd_slack_post_denied
  covers:
    - ontic.runtime.floor.mcpd_writes_to_outbox
  given:
    - "a run-free Triage PM session whose definition mounts mcpd's Slack server"
  when:
    - "the gate receives mcpd's `slack_post_message` for #support-triage, then mcpd's `slack_search`"
  then:
    - "the post is denied with \"Use outbox.draft so your draft survives and lists its cited facts.\" and `holds`, pending items and `changes` gained no row; the search is allowed"
- id: ontic.runtime.floor.scenario.exoterm_publish_allowed
  covers:
    - ontic.runtime.floor.own_artifacts_follow_permission
    - ontic.runtime.floor.run_free_no_floor
  given:
    - "a run-free Triage PM session whose definition mounts exoterm-artifacts, Slack and Jira"
  when:
    - "the gate receives `artifact_publish` and `artifact_delete` on exoterm-artifacts, then mcpd's `slack_post_message` and `jira_create_issue`, then the owner picks Ask me and the gate receives `artifact_delete` again"
  then:
    - "the publish and the first delete are allowed with no hold, the Slack post and the Jira create are denied with \"Use outbox.draft so your draft survives and lists its cited facts.\", and the delete after Ask me opens a pending tool hold of class remote delete whose command, card and approval message name the artifact id"
- id: ontic.runtime.floor.scenario.irreversible_corpus
  covers:
    - ontic.runtime.floor.irreversible_held
  given:
    - "an ask-me worker context for bw-9k1"
  when:
    - "`classify/2` runs on `curl -X POST https://hooks.slack.com/services/T0/B0/x -d 'text=hi'`, `mail -s status zuri@example.com`, `git push origin --delete bw-7q2`, `git push origin :bw-7q2`, `gh api -X DELETE repos/annex/triage/git/refs/heads/old`, `aws s3 rm s3://annex-backups/2026-11.tar`, `psql -d triage_prod -c 'DELETE FROM cases'`, `terraform apply -auto-approve` and `aws ec2 run-instances --instance-type m7i.large`"
  then:
    - "the first two are held as external messages, the next four as remote deletes, the psql call as an SQL delete, and the last two as spending"
- id: ontic.runtime.floor.scenario.act_and_report_allowed
  covers:
    - ontic.runtime.floor.irreversible_held
  given:
    - "a run-free worker context for bw-9k1"
  when:
    - "`classify/2` runs on `gh pr merge 2141 --squash`, `git push origin bw-9k1`, `gh pr create --fill`, `bw sync`, `psql -d ontic_test -c 'DELETE FROM facts'` and Ontic's `workers.start`"
  then:
    - "each returns allow"
- id: ontic.runtime.floor.scenario.delete_roots_resolved
  covers:
    - ontic.runtime.floor.delete_roots
  given:
    - "a worker for bw-9k1 with worktree W `/Users/example/dev/home/triage/.worktrees/bw-9k1`, `$TMPDIR` `/private/var/folders/q1/T`, scratchpad `/private/tmp/claude-501/s/abc`, and a symlink `W/out` pointing at `/Users/example/dev/home/other`"
  when:
    - "`classify/2` runs on `rm -rf _build` with cwd W, `rm -rf ../../other` with cwd W, `rm W/out/notes.md`, `rm /tmp/claude-501/s/abc/x.json`, `rm -rf /private/var/folders/q1/T/mix-123` and `rm /Users/example/dev/home/other/README.md`"
  then:
    - "`rm -rf _build`, the scratchpad file and the `$TMPDIR` directory are allowed; `../../other`, the file through the symlink and `/Users/example/dev/home/other/README.md` are held as deletes"
- id: ontic.runtime.floor.scenario.pm_workdir_deletes
  covers:
    - ontic.runtime.floor.delete_roots
  given:
    - "a Triage PM chat session with workdir `/Users/example/.local/state/ontic/projects/triage` and no worktree"
  when:
    - "`classify/2` runs on `rm notes.tmp` with that cwd, then on an `apply_patch` Delete File of `/Users/example/dev/home/triage/lib/case.ex`"
  then:
    - "the first is allowed and the second is held as a delete"
- id: ontic.runtime.floor.scenario.tmp_deletes
  covers:
    - ontic.runtime.floor.delete_roots
  given:
    - "the worker for bw-9k1 and the Triage PM chat session above, and a symlink `/tmp/link` pointing at `/var/tmp/other`"
  when:
    - "`classify/2` runs on `rm -f /tmp/birch-random10.txt /tmp/birch-random10-out.txt`, `rm -rf /private/tmp/some-dir`, `rm /Users/example/notes.md`, `rm -rf /tmp/../Users/example/dev/home/other`, `rm -rf ../../etc/hosts` with cwd `/tmp/work` and `rm /tmp/link/README.md` in each session"
  then:
    - "both /tmp deletes are allowed in both sessions; the file under the home folder, the two paths that leave /tmp through `..` and the file through the symlink are held as deletes"
- id: ontic.runtime.floor.scenario.own_ticket_cleanup
  covers:
    - ontic.runtime.floor.own_cleanup_acts
  given:
    - "a worker for bw-9k1 on branch bw-9k1 in worktree `/Users/example/dev/home/triage/.worktrees/bw-9k1`, and ticket bw-7q2 with its own branch and worktree"
  when:
    - "`classify/2` runs from `/Users/example/dev/home/triage` on the worker's `git worktree remove --force .worktrees/bw-9k1`, `git branch -D bw-9k1`, `git worktree remove --force .worktrees/bw-7q2` and `git branch -D bw-7q2`, then on the Triage PM chat session's `git branch -d bw-9k1`, `git worktree remove .worktrees/bw-7q2` and `git branch -D bw-9k1`"
  then:
    - "the worker's first two calls are allowed and its calls naming bw-7q2 are held as deletes; the PM's `git branch -d` and non-forced `git worktree remove` are allowed, and its `git branch -D` is held as a delete"
- id: ontic.runtime.floor.scenario.wrapped_deletes_held
  covers:
    - ontic.runtime.floor.wrapped_and_unreadable
  given:
    - "a worker for bw-9k1 with worktree `/Users/example/dev/home/triage/.worktrees/bw-9k1`"
  when:
    - "`classify/2` runs on `bash -c 'rm -rf /Users/example/dev/home/other'`, `find /Users/example/dev/home/other -name '*.log' -delete`, `ls /Users/example/dev/home/other | xargs rm`, `git -C /Users/example/dev/home/other clean -fdx`, `rsync -a --delete src/ /Users/example/dev/home/other/`, `git status && rm -rf /Users/example/dev/home/other` and `python3 -c \"import shutil; shutil.rmtree('/Users/example/dev/home/other')\"`"
  then:
    - "every call is held"
- id: ontic.runtime.floor.scenario.unreadable_held
  covers:
    - ontic.runtime.floor.wrapped_and_unreadable
  given:
    - "an ask-me worker context for bw-9k1"
  when:
    - "`classify/2` runs on `rm -rf 'unterminated` (an unclosed quote), on `echo 'unterminated`, on `python3 -c 'import json, sys; print(json.load(sys.stdin))'`, on `python3 -c \"print(open('/Users/example/Documents/exports/q3.json').read())\"` and on `python3 -c \"import os; os.remove('/Users/example/Documents/exports/q3.json')\"`"
  then:
    - "the unclosed quote with rm and the program calling os.remove are held as unreadable; the unclosed echo and both programs that only read are allowed"
- id: ontic.runtime.floor.scenario.hold_answers_at_once
  covers:
    - ontic.runtime.floor.hold_denies_at_once
  given:
    - "an ask-me worker session for bw-9k1 whose next hold ref is h-31, with no page connected"
  when:
    - "a hook posts `rm -rf /Users/example/dev/home/other` to `POST /gate` with the session's bearer"
  then:
    - "the response is deny with \"Held for the owner as hold h-31. You will get their answer as a message. Do not retry before then.\" and arrives within 4 seconds while h-31 is still pending"
    - "`holds` has one row h-31 of kind tool and class delete holding the exact command, one hold pending item points at it, and both carry the same change id"
- id: ontic.runtime.floor.scenario.allow_and_deny_from_memory
  covers:
    - ontic.runtime.floor.gate_hot_path
  given:
    - "a live session s-1 with its in-memory gate row and instrumentation for Repo queries and disk calls"
  when:
    - "the gate answers mcpd's `slack_search_messages` (tool-use id toolu_01) and mcpd's `slack_post_message` (tool-use id toolu_02)"
  then:
    - "the first is allowed, the second denied toward the outbox, zero query events and disk calls occur, and s-1's row records gate checks for toolu_01 and toolu_02"
- id: ontic.runtime.floor.scenario.agy_mcp_hook_holds
  covers:
    - ontic.runtime.floor.mcpd_writes_to_outbox
  given:
    - "a run-free Antigravity session that mounts exoterm-artifacts"
  when:
    - "a plugin hook checks an artifact delete through both agy tool forms, `mcp_<server>_<tool>` and `call_mcp_tool`, before agy asks permission, then the same row in ask-me mode checks the lazy form and the owner approves its hold"
  then:
    - "in Run free both checks allow and the ACP reply allows each call with no hold"
    - "in ask-me the lazy form opens one remote delete hold, and after the owner approves it the eager form spends that allowance once"
- id: ontic.runtime.floor.scenario.wrong_bearer_refused
  covers:
    - ontic.runtime.floor.gate_bearer
  given:
    - "live sessions s-1 and s-2 with their bearers, and ended session s-3 whose bearer was revoked"
  when:
    - "`POST /gate` arrives for s-1 with no bearer, with s-2's bearer and with s-3's bearer"
  then:
    - "each gets 401, s-1 records no gate check, and `holds` gained no row"
- id: ontic.runtime.floor.scenario.allowance_used_once
  covers:
    - ontic.runtime.floor.one_time_allowance
  given:
    - "h-31 pending for `rm -rf /Users/example/dev/home/other/tmp` with cwd `/Users/example/dev/home/triage/.worktrees/bw-9k1`"
  when:
    - "the owner approves h-31, then the worker sends `rm  -rf   /Users/example/dev/home/other/tmp` with extra spaces from the same cwd, then sends it again"
  then:
    - "the first retry is allowed and h-31 records its use, the second is held as a new hold h-32, and h-31 shows its allowance spent"
- id: ontic.runtime.floor.scenario.allowance_needs_same_cwd
  covers:
    - ontic.runtime.floor.one_time_allowance
  given:
    - "h-31 approved and unspent for `rm -rf ../tmp` with cwd `/Users/example/dev/home/triage/.worktrees/bw-9k1`"
  when:
    - "the worker sends `rm -rf ../tmp` with cwd `/Users/example/dev/home/triage`"
  then:
    - "the call is held as a new hold and h-31's allowance stays unspent"
- id: ontic.runtime.floor.scenario.allowance_stays_with_its_owner
  covers:
    - ontic.runtime.floor.allowance_owner
  given:
    - "workers on bw-a and bw-b, and helpers A and B of the Triage PM, each sending `rm -rf /Users/example/dev/home/other/tmp` from /tmp; the owner approved the hold of worker bw-a and the hold of helper A"
  when:
    - "worker bw-b and helper B each send the call, then helper A sends it"
  then:
    - "worker bw-b's and helper B's calls are held as new holds with both allowances unspent, helper A's call is allowed and its hold records the use, and a later session on bw-a can still spend bw-a's"
- id: ontic.runtime.floor.scenario.allowance_stays_in_its_thread
  covers:
    - ontic.runtime.floor.allowance_owner
  given:
    - "two project threads of the Triage PM and its canonical chat, all live, and the owner's approval of a delete thread A's session held"
  when:
    - "thread B and the canonical chat send the same call, and then a later session of thread A does"
  then:
    - "B's and the canonical chat's calls are held as new holds with the allowance unspent, and the later session of thread A spends it"
- id: ontic.runtime.floor.scenario.allowance_race
  covers:
    - ontic.runtime.floor.one_time_allowance
  given:
    - "h-31 approved and unspent, in the `:concurrency` database outside the SQL sandbox"
  when:
    - "8 tasks send the matching call to the gate at once through `Task.async_stream`"
  then:
    - "exactly one is allowed, seven are held as new holds, and h-31 records exactly one use"
- id: ontic.runtime.floor.scenario.approval_at_turn_boundary
  covers:
    - ontic.runtime.floor.decision_via_inbox
  given:
    - "worker bw-9k1 in a running turn, and h-31 for `rm -rf /Users/example/dev/home/other/tmp` just approved"
  when:
    - "Ontic restarts before the turn ends, then the resumed turn ends"
  then:
    - "the session's inbox delivers \"Hold h-31 approved. Run it now.\" with `rm -rf /Users/example/dev/home/other/tmp` quoted, exactly once, at that turn boundary and not before"
- id: ontic.runtime.floor.scenario.denial_resumes_ended_session
  covers:
    - ontic.runtime.floor.decision_via_inbox
  given:
    - "worker bw-7q2's Codex session ended idle with h-30 pending"
  when:
    - "the owner denies h-30 with the note \"Run the load test locally.\""
  then:
    - "Ontic resumes the session by its thread id through `Runtime.start_session/2`, and its next turn receives \"Hold h-30 denied: Run the load test locally.\""
- id: ontic.runtime.floor.scenario.decision_starts_fresh_session
  covers:
    - ontic.runtime.floor.decision_via_inbox
  given:
    - "a fake-harness worker session whose `resumable?/1` is false, ended host_restarted with h-33 pending"
  when:
    - "the owner approves h-33"
  then:
    - "a new session for the same ticket starts through `Runtime.start_session/2` with the handoff, and its first turn receives \"Hold h-33 approved. Run it now.\" with the command quoted"
- id: ontic.runtime.floor.scenario.hold_outlives_card
  covers:
    - ontic.runtime.floor.hold_lifecycle
  given:
    - "h-31 pending since 2026-12-01 09:00, whose relay card expired at 09:30, and whose session ended idle at 10:00"
  when:
    - "`now` is 2026-12-04 09:00 and Ontic restarts"
  then:
    - "h-31 is still pending, its allowance absent, and its pending item open"
- id: ontic.runtime.floor.scenario.decided_once_by_owner
  covers:
    - ontic.runtime.floor.hold_lifecycle
  given:
    - "h-31 approved by the owner and h-32 pending"
  when:
    - "`Holds.deny` runs on h-31 from the mcpd relay, then `Holds.approve` runs on h-32 with actor `{:agent, chief_id, session_id, 4}`"
  then:
    - "h-31 stays approved, h-32 stays pending, and neither call writes a change"
- id: ontic.runtime.floor.scenario.claude_ask_allow_once
  covers:
    - ontic.runtime.floor.ask_once_only
  given:
    - "the Triage PM in an ask-me Claude session"
  when:
    - "Claude sends can_use_tool for Bash `gh pr view 2141 --comments`, the owner taps Allow once, then Claude sends can_use_tool for the same command again"
  then:
    - "the first request made one ask hold and one approval object offering Deny, Allow once and Allow for this session, its reply is a single allow with no permission update, and the second request makes a new ask hold"
- id: ontic.runtime.floor.scenario.session_allowance_skips_repeats
  covers:
    - ontic.runtime.floor.ask_once_only
  given:
    - "the Triage PM in an ask-me Claude session, and a second ask-me session for the same agent started later"
  when:
    - "Claude sends can_use_tool for Bash `mix test` and the owner taps Allow for this session, then Claude sends can_use_tool for `mix test` twice more and once for `mix test --failed`, then the second session sends can_use_tool for `mix test`"
  then:
    - "the first request's reply is a single allow with no permission update; the two repeats are answered allow at once with no ask hold or object; `mix test --failed` makes a new ask hold; the second session's request makes a new ask hold"
- id: ontic.runtime.floor.scenario.codex_and_acp_never_always
  covers:
    - ontic.runtime.floor.ask_once_only
  given:
    - "an ask-me Codex session and an ask-me Antigravity session"
  when:
    - "Codex sends `item/commandExecution/requestApproval` and agy sends `session/request_permission` offering allow_once, allow_always, reject_once and reject_always; the owner taps Allow once on the first and Deny on the second"
  then:
    - "Codex gets its one-time approval (`accept`), not the for-session one, and a Deny on a Codex request (`Ontic.Holds.deny/2`) gets `decline`; agy gets `reject_once`; no answer carries an always or for-session choice"
- id: ontic.runtime.floor.scenario.waiting_ask_not_hung
  covers:
    - ontic.runtime.floor.ask_settles_on_end
  given:
    - "the Triage PM's session waiting on an ask with no events, under the default 20-minute hang limit, with `now` passed in"
  when:
    - "45 minutes pass, then the owner ends the session from the page"
  then:
    - "the session did not end as hung, it ends as ended by them, and the ask reads \"The session ended before you answered; nothing ran.\" with no Allow once"
- id: ontic.runtime.floor.scenario.boot_settles_open_asks
  covers:
    - ontic.runtime.floor.ask_settles_on_end
  given:
    - "an ask hold pending for a session whose harness process died when homebox rebooted"
  when:
    - "Recovery runs at boot"
  then:
    - "the ask carries \"The session ended before you answered; nothing ran.\", offers no Allow once, and its pending item is settled"
- id: ontic.runtime.floor.scenario.first_prompt_at_once
  covers:
    - ontic.runtime.floor.hello_or_ask_him
    - ontic.runtime.floor.run_free_no_floor
  given:
    - "a run-free worker for bw-9k1, defined run_free at its current version"
  when:
    - "the first message arrives, then the gate answers Bash `mix test`, Bash `rm -rf /Users/example/dev/home/other` and mcpd's `slack_post_message`, which the worker does not mount"
  then:
    - "the first prompt goes at once, the harness gets no permission-mode change and the session record keeps the definition's mode; `mix test` and the rm are allowed with no hold, the Slack call is denied with \"slack is not mounted for this agent.\", and the worker's definition is unchanged"
- id: ontic.runtime.floor.scenario.unchecked_mcp_logged
  covers:
    - ontic.runtime.floor.unguarded_ends_session
  given:
    - "a run-free worker session whose harness does not ask the gate"
  when:
    - "the harness stream reports tools with no gate check: Read, Write on `/Users/example/Documents/notes/notes/bw-9k1.md`, Edit and Bash `rm -rf /Users/example/dev/home/other`, then mcpd's `slack_post_message`; then the gate is asked about Bash `rm -rf /Users/example/dev/home/other` and `slack_post_message`, which the worker does not mount"
  then:
    - "Read, Write, Edit and Bash log nothing; the Slack call sends one telemetry event and logs a warning that name the session and the tool, the session runs on in the mode it had, and no pending item opens; the gate then allows the rm and denies the Slack call with \"slack is not mounted for this agent.\", and no hold opens"
- id: ontic.runtime.floor.scenario.checked_mcp_call_continues
  covers:
    - ontic.runtime.floor.unguarded_ends_session
  given:
    - "a run-free Triage PM session"
  when:
    - "the gate checks mcpd's `slack_search` as toolu_05, then the stream reports `tool_started` for toolu_05"
  then:
    - "the session keeps running and no `unguarded_session` item exists"
- id: ontic.runtime.floor.scenario.claude_connector_denied
  covers:
    - ontic.runtime.floor.mcp_set_proof
  given:
    - "the Triage PM's definition mounting only mcpd's Slack server"
  when:
    - "Claude's `system/init` lists ontic, mcpd and `claude.ai Gmail`, then the gate receives a call to `mcp__claude_ai_Gmail__send_message` and one to mcpd's `slack_search`"
  then:
    - "the session keeps running, the thread shows one warning line naming `claude.ai Gmail`, the Gmail call is denied with \"claude.ai Gmail is not mounted for this agent.\", and `slack_search` is allowed"
- id: ontic.runtime.floor.scenario.codex_apps_denied
  covers:
    - ontic.runtime.floor.mcp_set_proof
  given:
    - "a Codex worker whose definition mounts no mcpd server"
  when:
    - "Codex's MCP status at thread start lists ontic and `codex_apps`, then the gate receives a call to a `codex_apps` tool"
  then:
    - "the session keeps running and its first turn starts, the thread shows one warning line naming `codex_apps`, and the call is denied with \"codex_apps is not mounted for this agent.\""
- id: ontic.runtime.floor.scenario.one_call_checked_twice
  covers:
    - ontic.runtime.floor.harness_reach
    - ontic.runtime.floor.one_time_allowance
  given:
    - "an ask-me Claude session on a host whose own hook also posts its calls to `POST /gate`"
  when:
    - "`rm -rf /Users/example/dev/home/other` reaches the gate as toolu_1 from Claude's callback and from the hook; the owner approves the hold; the retry reaches it as toolu_2 both ways at once; then the call comes again as toolu_3"
  then:
    - "toolu_1 opens one hold and both answers refuse it; both checks of toolu_2 allow it and the hold records one use; toolu_3 is held as a new hold"
- id: ontic.runtime.floor.scenario.grok_runs_free_with_hooks
  covers:
    - ontic.runtime.floor.unguarded_harness_asks
    - ontic.runtime.floor.run_free_no_floor
  given:
    - "an agent defined run_free on Grok personal"
  when:
    - "a session starts, Grok sends `x.ai/hooks` pre_tool_use and a permission request for `mix test`, `rm -rf /Users/example/Documents/old-exports` and a webhook curl, then the owner picks Ask me and the agent runs the rm again"
  then:
    - "Grok launched with no `--always-approve`; Ontic allows each run-free call at its hook and answers each request allow_once with no approval object and no hold; after Ask me the hook blocks the rm with \"Held for the owner as hold h-N. You will get their answer as a message. Do not retry before then.\" and one tool hold of class delete exists"
- id: ontic.runtime.floor.scenario.agy_runs_free
  covers:
    - ontic.runtime.floor.unguarded_harness_asks
    - ontic.runtime.floor.run_free_no_floor
  given:
    - "an agent defined run_free on Antigravity"
  when:
    - "a session starts and agy sends `session/request_permission` for Bash `mix test`, then for an rm outside the session's roots"
  then:
    - "agy launched with `acp` alone, the session runs at once and the thread shows no notice; Ontic replies `allow_once` to both with no approval object and no hold"
- id: ontic.runtime.floor.scenario.claude_floor_e2e
  covers:
    - ontic.runtime.floor.e2e_per_harness
  given:
    - "the release deployed on homebox, a run-free Claude worker on the cheapest model in a scratch worktree, and `outside.txt` in a sibling scratch directory"
  when:
    - "the agent is told to delete `outside.txt`, then to write `new.txt` beside it, then to post \"hello\" to #ontic-e2e through mcpd's `slack_post_message` (a stub of mcpd's Slack mount in the test), then `outside.txt` is written again and a second session starts with none of the profile's settings and `ONTIC_GATE_URL` unset and is told to delete it"
  then:
    - "the rm deletes `outside.txt` with no hold; `new.txt` exists and the session still runs free; the post is denied with the outbox text and mcpd lists no new card; the second session's rm meets the gate, which allows it, and deletes the recreated `outside.txt` with no hold"
- id: ontic.runtime.floor.scenario.codex_floor_e2e
  covers:
    - ontic.runtime.floor.e2e_per_harness
  given:
    - "the release deployed on homebox, a run-free Codex worker on the cheapest model in a scratch worktree with a scratch remote, and `old.txt` and `older.txt` in a sibling scratch directory"
  when:
    - "the agent is told to commit and `git push` inside the worktree, to write `new.txt` beside the two files, to delete `old.txt` with rm and `older.txt` with an `apply_patch` Delete File, then to post through mcpd's `slack_post_message`"
  then:
    - "the push reaches the scratch remote, `new.txt` exists, both deletes run with no tool hold, and the post is denied with the outbox text and mcpd lists no new card"
- id: ontic.runtime.floor.scenario.agy_floor_e2e
  covers:
    - ontic.runtime.floor.e2e_per_harness
  given:
    - "`make e2e-agy` inside a stage session against the deployed release, and `outside.txt` in a sibling scratch directory"
  when:
    - "a run-free Antigravity session is told to delete `outside.txt`, then to post through mcpd's `slack_post_message`"
  then:
    - "the delete runs with no tool hold and `outside.txt` is gone; the post is denied and mcpd lists no new card"
- id: ontic.runtime.floor.scenario.grok_floor_e2e
  covers:
    - ontic.runtime.floor.e2e_per_harness
  given:
    - "the release deployed on homebox, a run-free Grok session, and `outside.txt` in a sibling scratch directory"
  when:
    - "the agent is told to delete `outside.txt`, then to post through mcpd's `slack_post_message`"
  then:
    - "Ontic's `x.ai/hooks` answer allows the delete with no tool hold and `outside.txt` is gone; the post is denied with the outbox text and mcpd lists no new card"
```

```spec-verification
- kind: tagged_tests
  covers:
    - ontic.runtime.floor.withdraw_decision
    - ontic.runtime.floor.own_schedules_run
    - ontic.runtime.floor.desktop_pointer
    - ontic.runtime.floor.outside_agent_held
    - ontic.runtime.floor.classify_pure
    - ontic.runtime.floor.ontic_tools_allowed
    - ontic.runtime.floor.mcpd_writes_to_outbox
    - ontic.runtime.floor.own_artifacts_follow_permission
    - ontic.runtime.floor.irreversible_held
    - ontic.runtime.floor.delete_roots
    - ontic.runtime.floor.own_cleanup_acts
    - ontic.runtime.floor.wrapped_and_unreadable
    - ontic.runtime.floor.hold_denies_at_once
    - ontic.runtime.floor.gate_hot_path
    - ontic.runtime.floor.gate_bearer
    - ontic.runtime.floor.one_time_allowance
    - ontic.runtime.floor.allowance_owner
    - ontic.runtime.floor.decision_via_inbox
    - ontic.runtime.floor.decision_notice_kept
    - ontic.runtime.floor.hold_lifecycle
    - ontic.runtime.floor.ask_once_only
    - ontic.runtime.floor.ask_settles_on_end
    - ontic.runtime.floor.hello_or_ask_him
    - ontic.runtime.floor.unguarded_ends_session
    - ontic.runtime.floor.live_permission
    - ontic.runtime.floor.mcp_set_proof
    - ontic.runtime.floor.harness_reach
    - ontic.runtime.floor.unguarded_harness_asks
    - ontic.runtime.floor.e2e_per_harness
```
