---
id: ontic.decision.friction_floor
status: accepted
date: 2026-12-04
affects:
  - ontic.runtime.floor
  - ontic.runtime.session
  - ontic.harness.claude
  - ontic.harness.codex
  - ontic.harness.acp
  - ontic.ledger
  - ontic.visibility
  - ontic.outbox
  - ontic.backfill
  - ontic.web.threads
  - ontic.web.project
  - ontic.agents
  - ontic.domains
  - ontic.tools
  - ontic.look
  - ontic.attention
  - ontic.workers
retires:
  - ontic.runtime.floor.write_fences
  - ontic.agents.one_winner_under_race
---

# Lockdown stops at the floor: no write fences, narrow a session instead of ending it, act and report outside the floor

## Context

The spec's floor is short. External messages, deletes outside the allowed roots and spending wait for the owner. Only they log in. Work accounts never run personal projects. Agents never see old secrets.

The week-one specs held much more than that. A friction audit of the 25 open stage tickets on 2026-12-04 found rules beyond the floor that would hurt daily use, and two that would break the product as written. The cross-check gated Write and Edit, which warden never routes on Claude, so every run-free Claude session that edited a file would have ended as unguarded. The OS write fences failed vault field notes, package caches and dotfile edits, and no approval could get such a write through.

The owner ruled the same day: "irreversible floor should not gate file write/edit", and "Do not be overly locked down and paranoid... UI/UX/DevX is paramount... I need it to be awesome." This record applies every recommendation of that audit except one: the typed short name on prod-target mcpd cards stays, as they approved in 07. Amended 2026-12-28 (ontic.decision.one_tap_target): it stays only for a command on a production machine or database, and a draft takes one tap.

## Decision

This record replaces the parts of earlier records named below. The rest of each record stays in force.

- No harness runs inside an OS write fence. Codex runs with sandbox danger-full-access, Claude gets no sandbox settings, and agy starts without `--sandbox`. This replaces the fence bullet of ontic.decision.deny_and_hold and the fences in the `Launch.build/3` bullet of ontic.decision.one_launch_path. Deletes stay held through the classifier's allowed roots. Amended 2026-12-27 (ontic.decision.evals): a session in an eval room may run inside a write and read fence, and never a normal thread, worker or helper.
- File writes and edits are never gated. The cross-check covers Bash, `apply_patch` and MCP tools that are not Ontic's. A gated call with no gate check switches the session to ask-me and raises `unguarded_session`, and no longer ends the session.
- A run-free session without the gate hello runs gate-answered: Ontic answers the harness's own permission requests from `Gate.classify/2`, and only holds reach the owner. Antigravity without plugin hooks runs the same way. Grok runs with the definition's permission behind Ontic's `x.ai/hooks` answer. This replaces reading 13's week-one ask-me in ontic.decision.deny_and_hold and ontic.decision.harness_transports.
- An MCP server the definition does not mount, a claude.ai connector or `codex_apps` included, keeps the session running. The gate denies its tools and the thread shows a warning line.
- An ask for a call `classify/2` allows also offers Allow for this session. The allowance lives in Ontic, every later call still passes `classify/2`, and the harness never gets an always choice. Held calls stay once-only.
- An unreadable or inline-interpreter command is held only when it carries a floor token. `git branch -d` and a non-forced `git worktree remove` are allowed in every session.
- Secret screening runs only on agent and backfill writes. A finding is stored redacted and flags the change, a failed screen writes the text and flags it, and only text drawn from the triage-chief archive fails closed. A draft is never refused; its sign-off object shows the finding. This replaces the refusal bullet of ontic.decision.ledger_transact and the screening in ontic.decision.drafts_in_ontic.
- An agent's change to an agent's permission, profile, tools or mcpd mounts, or a project's move from work to personal, applies at once and reaches the owner as an `agent_changed` item with Restore. Only a project moving from personal to work and a change to a profile's domain wait as `field_change` holds. This replaces the list of fields only the owner changes in ontic.decision.domain_rule and the grant hold in ontic.decision.look_as_data.
- Look bounds, contrast and hue gaps are warnings on the change card. The grammar check stays a refusal. This replaces the contrast and hue refusal in ontic.decision.look_as_data.
- The 30-minute idle reap stays, and the next message after an idle end resumes the session by id where the harness can. The hang timer ends a chat or worker session only when the cancel fails. Focusing the composer starts a session with no prompt, and the chief's thread at / starts on mount. This replaces "Opening a thread starts nothing" in ontic.decision.one_launch_path.
- /tmp, which Normalize reads as /private/tmp, is an allowed root in every session, beside the worktree or workdir and `$TMPDIR`, and the Claude scratchpad lives under it. On a single-user Mac /tmp is scratch, and agents write their own files there all the time. On 2026-12-07 a Triage PM's `rm -f` of its own scratch files in /tmp waited on the owner as a hold. This replaces the list of roots in ontic.decision.deny_and_hold. Since 2026-12-31 each session has a `$TMPDIR` of its own under /tmp, which goes when it ends. The machine's temporary folder stays an allowed root, since some programs of macOS use it whatever `$TMPDIR` says.
- One-tap controls: Send now on a queued message, Confirm these N on a filtered review list with one Undo, Start now anyway on a queued worker, Add this board on an unlisted board's refusal, and Resume in the session reader. The digest thumbs up still confirms nothing, as ontic.decision.fact_confirmation says.
- The backlog tripwire files no ticket. MCP tokens have no expiry before their session ends. `/healthz` gates a deploy only on the database, migrations, Oban and the look cache; shims, secret-scan and the protocol canary read degraded. `ontic-ship` refuses changed tracked files and only warns on untracked ones, which replaces "a dirty tree" in ontic.decision.detached_ship.
- No `:concurrency` suite proves agent versions or look `expected_version`, and no stage carries the standing check "Every conditional clause covered by a test". The floor allowance race, the visibility sweep and the per-harness floor e2e stay.

## Consequences

- The floor holds as the spec states it. Every irreversible kind still meets `Gate.classify/2` on every harness, in every mode.
- An agent can overwrite or create files outside its worktree. The floor left writes out on purpose, and deletes outside the roots are still held.
- An agent can delete anything under /tmp without a hold, another session's scratch files included. Nothing of the owner's lives there.
- An agent can grant itself tools or set itself to run free. The owner sees each such change as an `agent_changed` item and restores it with one tap.
- A secret an agent writes while secret-scan is down lands in history, flagged. The agent already held that text, and archive text still fails closed.
- A harness shim or protocol drift no longer rolls back a deploy. It shows as degraded on `/healthz` and as a `protocol_drift` item.
- More harness processes start: a composer focus or a home visit launches one, and the idle reap stops it after 30 minutes.
- Fewer taps. A blocked file write, a dead session from a stray connector and a tap for each repeat of `mix test` are gone.
