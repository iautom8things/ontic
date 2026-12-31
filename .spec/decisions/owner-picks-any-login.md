---
id: ontic.decision.owner_picks_any_login
status: accepted
date: 2026-12-26
affects:
  - ontic.domains
  - ontic.agents
  - ontic.web.project
  - ontic.web.threads
  - ontic.tools
  - ontic.workers
  - ontic.helpers
  - ontic.house
  - ontic.runtime.session
---

# Work and personal marks pick a default and refuse the owner nothing

## Context

ontic.decision.domain_rule refused a personal project, and an agent with no project, on a work login. On a machine with one login marked Work the chief of staff could not start, and the thread said only that Ontic could not start a session. A project setting opened the rule for one project. The owner had to know it was there.

## Decision

Ontic may choose a sensible default, but it never refuses what its owner chose. This supersedes the refusals of ontic.decision.domain_rule at launch, in pickers and on saves, and the project setting that opened them.

- The owner runs any agent, thread, worker or project on any signed-in login, from this machine or a linked one. Nothing asks them to confirm or to mark a login first.
- The marks pick where something starts: a login of the project's domain, else an unmarked one, else the one that is there.
- One rule stays, for agents. An agent may not send a personal project to a work login the owner did not pick for it, while the machine has another login of the same tool. On a machine with both domains a login that nobody marked is no better for this (2026-12-31). An agent that starts something there asks in the chat first, also when it is the only login.
- A session on a work login still reads work and its own project, and no other personal one. The chief of staff reads both on any login.
- A session hears its own wakes and keeps its conversation on any login.

The column `projects.allow_work_profiles` stays in the database, unread, so an older release can still run on it.

## Consequences

A personal project's text can reach a work account when the owner puts the project there. That is their choice to make. An agent cannot make it for them. Peer keys, the holds on messages between domains, the secret scan and the sign-in are unchanged, since those keep another machine or person out or ask the owner.
