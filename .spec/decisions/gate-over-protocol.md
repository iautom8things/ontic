---
id: ontic.decision.gate_over_protocol
status: accepted
date: 2026-12-23
affects:
  - ontic.runtime.floor
  - ontic.harness.claude
  - ontic.harness.codex
  - ontic.harness.acp
  - ontic.access
retires:
  - ontic.runtime.floor.warden_guard
  - ontic.deploy.req.release_pins
---

# Calls reach the gate over each harness's own protocol, with nothing installed on the host

## Context

Ontic reached its gate on Claude, Codex and Antigravity through warden, a hook binary on the owner's machine. The harness settings named the binary for every session on the host, Ontic's or not, and refused a tool call when the binary could not run. On 2026-12-23 the settings named it, the binary was not installed, and every tool call on that machine was refused, the calls that could have repaired it included. The owner ordered warden removed.

Each harness can already ask Ontic itself. Claude's stream-json `initialize` request takes hook callbacks, and Claude then sends each matching call as a `control_request` and waits for the reply. A probe on Claude Code 2.1.357 recorded it for direct calls, Code Mode scripts and subagents, in ask-me and in Run free (test/fixtures/claude/probe_hook_callback.jsonl and probe_hook_callback_cm.jsonl). Codex and Antigravity ask permission for each call, Grok sends its `x.ai/hooks` request, and native Codex already ran a session-only hook from Ontic's release.

## Decision

This record replaces the parts of earlier records named below. The rest of each record stays in force.

- Claude's calls reach the gate through one PreToolUse callback Ontic registers at `initialize` and answers in the session's own process. Legacy Codex's and Antigravity's reach it through their permission requests. This replaces the warden guard, its hook matchers and its deny when Ontic does not answer in ontic.decision.deny_and_hold, warden's plugin hooks for Antigravity in ontic.decision.harness_transports, and warden as a client of `ONTIC_GATE_URL` in ontic.decision.split_endpoints.
- A gate that fails never leaves a call waiting. Run free goes on, and ask-me denies with a reason.
- `POST /gate/hello` is gone, and so is the signed run-free mark in a session's environment. `POST /gate` stays for native Codex's hook. It also answers a hook a host still has, and one Claude call that arrives both ways opens one hold and spends one allowance.
- An MCP call that ran with no gate check logs a warning and sends telemetry. It never ends or narrows the session. This replaces the switch to gate-answered in ontic.decision.no_floor_run_free and the `unguarded_session` item it raised.
- A release names no host tool it needs from the owner's dotfiles, so `rel/release_pins.json` and the follower's warden check are gone.
- Ontic replaces none of warden's other checks. Nothing on the host now keeps an agent's command away from ~/.config/ontic, the `/tmp/ontic-` sockets or the name ontic_prod, which ontic.decision.postgres, ontic.decision.drafts_in_ontic and ontic.decision.fleet_transport counted on. File modes, database passwords and pg_hba stay. The threat model is still cooperative, fallible agents.

## Consequences

- An Ontic session works on a host with no hook at all, and a missing binary refuses nothing.
- On legacy Codex and Antigravity a refused call reads to the agent as a plain refusal. Neither permission reply carries the gate's reason, so the agent does not read "Use outbox.draft" there.
- On legacy Codex and Antigravity in ask-me, an irreversible call waits on the owner as an ask, where warden's hook denied it at once as a hold. A command the owner's own Codex rules or Antigravity settings allow is not asked about, so the gate does not see it.
- The callback rests on a Claude protocol with no published contract. If a new Claude stops sending it, Run free loses the outbox and mount checks until the cross-check's warning is read. Ask-me still asks.
