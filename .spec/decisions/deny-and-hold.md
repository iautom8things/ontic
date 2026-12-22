---
id: ontic.decision.deny_and_hold
status: accepted
date: 2026-12-04
affects:
  - ontic.runtime.floor
  - ontic.harness.claude
  - ontic.harness.codex
  - ontic.harness.acp
  - ontic.outbox
---

# Deny and hold, the gate never waits; warden routes MCP and apply_patch calls and fails closed

## Context

The spec puts a floor under every agent's permission setting: external messages, deletes outside allowed roots and spending always wait for the owner (Open Question 1). Architecture 03 §5.6 chose holds over a blocking hook, because a pre-tool hook that waits minutes fails open on Codex. It put the classifier in Ontic and reached it through a new warden guard, `ontic-gate`, on Claude, Codex and Antigravity, and through ACP hooks on Grok.

The red team rated the first version CRITICAL twice (04a T1, 04b T1). warden sees only the tool calls the harness hook matchers route to it. Claude routed Bash and a few named tools, but no `mcp__*` call. Codex routed `Bash|Read`, so an `apply_patch` delete never met warden. The guard was active only when its environment variables were present, so a lost variable meant a silent allow. claude.ai account connectors such as Gmail might load beside Ontic's MCP set. 04a T2 added that a command-string classifier cannot catch `python -c`, `find -delete` or `git clean` from another cwd, while the OS sandboxes that can sat unused.

05 took three readings here. Reading 3: ask-me mode lets Ontic's own MCP tools run without asking, because reads are deterministic, writes are reversible and reported, and drafts never send. Reading 13: Grok runs ask-me only in week one. Reading 15: warden routes every MCP call on Claude and every `apply_patch` on Codex in all of the owner's sessions. Stage C3 names this record as its ADR, and stage W builds the warden side.

## Decision

- `Ontic.Runtime.Gate.classify/2` is pure, over a normalized call (tool, command or args, paths, cwd):
  - Ontic's own tools: allow.
  - mcpd outbound writes: deny with "Use outbox.draft so your draft survives and lists its cited facts."
  - External messages: hold.
  - Deletes outside the allowed roots (the worktree or project workdir, TMPDIR, the scratchpad): hold. A worker's cleanup of its own ticket's branch and worktree acts and reports.
  - Remote deletes, SQL deletes outside test databases, and spending: hold.
  - A command the parser cannot read: hold.

  The command lists follow launch-defaults.md and live as a test corpus.
- A hold never waits inside a hook. The gate writes a hold row and a pending item and denies at once with "Held for the owner as hold h-31. You will get their answer as a message. Do not retry before then." Approval stores a one-time allowance keyed by the call's canonical digest (tool, normalized command, resolved paths, cwd), consumed atomically. The decision reaches the agent as a message through the session inbox.
- Gate answers come from an ETS row per session. Only a hold writes to the database.
- warden's `ontic-gate` guard is active when `ONTIC_SESSION` is in the hook's environment. It posts the call to `ONTIC_GATE_URL` with the session bearer and denies on hold or deny. It denies when Ontic does not answer within the harness's hook budget, and when `ONTIC_SESSION` is set but the URL or token is missing. It allows when `ONTIC_SESSION` is absent.
- Hook matchers: Claude routes `mcp__.*` to warden beside Bash. Codex routes `apply_patch` and `mcp__.*`. agy uses its plugin hooks if spike S0a shows they fire under `agy acp`. The routes apply in every session, and the guard does nothing outside Ontic.
- Grok has no warden path. Ontic answers its `x.ai/hooks` pre_tool_use with the same `classify/2`, and Grok runs ask-me in week one.
- A SessionStart hook posts `/gate/hello`. A run-free session's first prompt waits for it. Without it the session runs ask-me, and the page says why.
- The cross-check: every gated `tool_started` (Bash, file writes, any MCP tool that is not Ontic's) must match a gate check. A miss ends the session as unguarded and raises an `unguarded_session` pending item.
- The MCP-set proof: a session ends when its harness reports a server the definition lacks, claude.ai connectors and codex_apps included.
- OS write fences sit under the classifier: Codex `workspace-write` with network on and writable roots for the worktree, TMPDIR and the repo's .git common dir; `agy acp --sandbox` as S0a records it; Claude's sandbox settings through `--settings` as S0b confirms.
- Ask-me mode turns harness permission requests into ask holds behind the approval object, and the turn waits on purpose. Ontic's own MCP tools run without asking in every mode. For anything the gate calls irreversible, the ACP client offers only `allow_once` and `reject_once`.

## Consequences

- A lost variable, a dead Ontic or an unrouted tool becomes a deny or an ended session, never a silent allow.
- Every MCP call and every `apply_patch` in every one of the owner's sessions pays one warden hook run, Ontic's or not.
- A run-free agent cannot post through mcpd directly. Drafts take one path, so every card lists its cited facts.
- A held agent stops and waits for a message instead of trying another way. The decision may arrive hours later. For an ended session it resumes the session by id or starts one with the handoff.
- An unparseable command costs the owner a tap.
- Grok workers ask them for every tool in week one, and the worker picker says so.
- Agents outside Ontic keep today's rules. mcpd gates nothing new for deletes or spending.
- C3's e2e proves the floor on Claude from the deployed release: `rm` outside the worktree leaves a hold row and the file in place, an mcpd Slack write is denied toward the outbox, and a session whose hook env lacks `ONTIC_GATE_URL` sends no hello and runs ask-me. G1, G2 and H repeat it for their harnesses.
