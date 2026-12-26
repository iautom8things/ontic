---
id: ontic.decision.one_launch_path
status: accepted
date: 2026-12-04
affects:
  - ontic.runtime.session
  - ontic.domains
  - ontic.workers
  - ontic.evals
  - ontic.backfill
  - ontic.attention
  - ontic.helpers
---

# One launch path, start_session/2; a pure Session.Core; harness processes start when a turn needs them

## Context

The spec's inputs from the Managed Agents talk asked for one normalized event shape across the four harnesses, and for harness processes that start on homebox only when a turn needs them and stop when idle. The talk's one hard claim was that the work around an agent (session state, recovery, credentials, approvals) takes weeks, and week one commits to that work for four harnesses.

Architecture 03 §5.3 and §5.4 designed one Session GenServer per live session under erlexec with `:kill_group`, registered as `{:agent, agent_id}` or `{:worker, ticket_ref}`. The red team found:

- 04a T11: the domain rule did not cover every launch, and Recovery relaunched a session on its stored profile without checking it again.
- 04b T5: the GenServer owned timers, the erlexec port, the reattach ring and the approvals map, with no pure core and no fake harness. Crash, hang, idle, cancel, resume and restart could be tested only against real harnesses.
- 04a T16: extractor and eval sessions had no registry key that could not collide.
- 04a T17: Recovery and Oban would both restart an interrupted extractor.
- 04a T8: the hang timer would end a session that was waiting on the owner.

Stage C1 names this record as its ADR.

## Decision

- `Ontic.Runtime.start_session/2` is the only launch path. It checks that the profile is on, issues the session's MCP bearer, builds the launch and starts the process. Its callers are a chat's first message, workers, evals, backfill extractors, quota Retry and Recovery. A property test enumerates them.
- `Ontic.Runtime.Session.Core` is a pure reducer, `(state, input) -> {state, [effect]}`, over events, commands, exits and timer messages. It owns status transitions, end reasons, seq stamps, ring trimming and approval bookkeeping. Timers are effects, and `now` is passed in. Idle is 30 minutes, re-armed after each turn. Hang is 20 minutes, or 60 during a tool call, and it pauses while the session waits on the owner.
- `Ontic.Runtime.Session` is the GenServer around the core. It runs the harness under erlexec with `:kill_group` and splits stream output on newlines with a 32 MB line cap. A longer line ends the session as `:error`.
- An idle firing checks the reducer for holds before reading the database or scanning processes. The session runs the remaining check in an unlinked task. It acts on the result only if the idle token still matches and the session is idle with no turn or queued message. Consecutive busy results recheck after five, ten, then fifteen minutes until a normal idle timer starts again.
- Sessions run under a DynamicSupervisor with `restart: :temporary` and a Registry keyed `{:chat, agent_id}` (at most one), `{:worker, ticket_ref}`, and `{:session, id}` for extractor and eval sessions.
- `Ontic.Runtime.Launch.build/3` is pure. It picks the agent shim by absolute path, never `cl` or `gx`, reads profile env from the dotfiles registries, adds the `ONTIC_*` variables, and sets the cwd and the write fences. argv and env are never logged.
- A harness process starts when a turn needs it. Opening a thread renders the since card from Ontic's records and starts nothing. An idle session stops its process.
- Every harness module emits one `Ontic.Harness.Event` shape.
- `Ontic.Runtime.Recovery.run(rows, launcher)` resumes chat and worker sessions by id where the harness can, and otherwise ends them as `host_restarted` so the next session gets the handoff. It ends extractor and eval sessions as `host_restarted` and leaves their retries to Oban's Lifeline. It settles open asks with a receipt and launches through `start_session/2`.
- `test/support/fake_harness` is a fake harness executable. It replays a fixture and takes directives: emit N events, hang, exit with a status, print a quota line with a reset time, ignore cancel, print a 2 MB line.

## Consequences

- No caller, Recovery included, can launch on a profile the owner turned off.
- The session logic is tested as tables and properties: every path ends in exactly one end reason, seq strictly increases, and the hang timer stays paused while the session waits.
- gates-host runs the GenServer, erlexec stdin, large lines and `:kill_group` against the fake harness with no model call. A SIGKILLed node leaves no harness process group and no child tagged with its `ONTIC_SESSION`.
- Two extractors and an eval beside a live chat get distinct keys, and an interrupted extractor has one retry path.
- Opening a thread starts nothing. The first message pays the harness start-up time, while the since card is already on the page.
- A harness swap or a crash loses the harness's context. The next session rebuilds from the context block and, when needed, the handoff.
