---
id: ontic.decision.no_floor_run_free
status: accepted
date: 2026-12-11
affects:
  - ontic.runtime.floor
  - ontic.runtime.session
  - ontic.harness.claude
  - ontic.harness.codex
  - ontic.harness.acp
  - ontic.tools
---

# Run free has no shell or tool floor

## Context

Run free still held deletes outside the session's roots, remote and SQL deletes, spending, external-message commands, agents started outside Ontic, inline programs with a floor token and harness schedules. A run-free session also held its first prompt for the gate hello, and a Bash or `apply_patch` call with no gate check dropped it to ask-me. Each of those stopped a session the owner had told to run free.

The owner ruled on 2026-12-11: "I want to do away with this permission floor. This is getting in the way." They kept three things: the work and personal domain rules, Slack and Jira writes drafted through the outbox, and today's defaults (Ask on new threads, Run free on Diagnose and workers).

## Decision

This record replaces the parts of earlier records named below. The rest of each record stays in force.

- The gate row carries the session's mode. In Run free (run_free or gate_answered) `Gate.classify/2` allows every shell, file and native call and every mounted MCP tool. It keeps three walls: an unmounted server's tool is denied, a Slack, Jira or mcpd-questions write is denied toward the outbox, and a rival call from a work session is denied, also when the mcpd manifest lacks the tool or could not be read. This replaces "Whatever an agent's permission, the irreversible kinds wait for the owner" in ontic.decision.friction_floor and ontic.decision.deny_and_hold.
- Ask-me keeps the irreversible floor, its holds, its one-time allowances and its once-only asks, unchanged. Since 2026-12-27 it no longer denies a program's own schedule: the owner wants to see that work, not to have it refused.
- No session waits for the gate hello. The cross-check covers only MCP tools that are not Ontic's, and runs from the session's first tool call, so a Claude session whose hooks never start is caught at its first unchecked MCP call. A miss raises the `unguarded_session` item and takes the session gate-answered, never ask-me: the harness asks before each call and the gate answers at once, so the three walls hold and nothing waits for the owner. This replaces the hello bullet and the cross-check bullet's Bash and `apply_patch` part and its switch to ask-me in ontic.decision.friction_floor.
- Antigravity still never passes `--dangerously-skip-permissions`, Grok never gets `--always-approve`, and Codex keeps `approvalPolicy: untrusted`, so the owner's live pick of Ask me still reaches every harness. In Run free each harness's requests are answered at once from the gate. The Antigravity hookless notice is gone.
- Switching an ask-me session to Run free answers each waiting ask the Run free gate allows, a call the ask-me floor held included.
- The house lines no longer tell agents never to start an agent from a shell or never to use a harness schedule.

## Consequences

- A run-free agent can delete, spend, message from the shell and start agents outside Ontic with no hold. The owner's protection in Run free is the domain rule, the outbox for Slack and Jira, mcpd's own approval of the writes it holds, and Ask me.
- A run-free Claude session whose hooks never start can make one MCP call before the cross-check takes it gate-answered. mcpd still holds every Slack write it receives for their approval.
- A harness schedule in Run free keeps an idle process alive and dies with it. `watches_create` stays the tool that wakes a session from Ontic.
