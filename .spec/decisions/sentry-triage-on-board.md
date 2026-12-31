---
id: ontic.decision.sentry_triage_on_board
status: accepted
supersedes: ontic.decision.sentry_triage
date: 2026-12-31
affects:
  - ontic.sentry
  - ontic.command_routines
---

# A scheduled command files Sentry issues as tickets, and the tickets are its only memory

Nothing in this decision is built yet. The specs describe what runs today. Each step changes them when it lands.

## Context

ontic.decision.sentry_triage gave each Sentry issue a row in Ontic's database, with states, a Home machine, a claim on a board and a clock. The merged part has about 3,000 lines and three tables. No page or tool starts a watch, so nobody uses it yet. The page, the questions to the PM and the proof that a fix is live were still to come.

What the owner needs is smaller. A new error that matters should become a ticket that a person can read, once. An error that comes back should open its ticket again. The ticket board can already remember that.

## Decision

**Ontic's core gets no Sentry engine.** Nothing more is added to the merged one, and it goes when this way has proved itself. An agent's own subscription to Sentry (ontic.decision.event_subscriptions) is not part of it and stays.

**A command routine does the work.** It runs every 15 minutes on the machine of the project's lead (ontic.decision.command_routines). It reads Sentry and the board, compares them and ends. A run that finds nothing new wakes no agent and uses no tokens.

**The tickets are the only state.** Each ticket names its issues in lines that start with `sentry-issue:`. A run finds what is already filed by these lines. There is no table, no cursor and no file beside them.

**Not every issue becomes a ticket.** Errors and fatal errors have a threshold, and warnings have a higher one. Small bursts whose titles begin with the same `[Tag]` share one ticket. So do issues that were first seen within 60 seconds of each other.

**The ticket has the title of the issue.** Without it a person sees only a number. Whoever can send an error can write that title. So it is cleaned and stands in a fence, as data and never as an instruction. It cannot pass for a `sentry-issue:` line.

**An issue that comes back opens its ticket again.** This happens by itself when an event arrives more than one hour after the ticket's `closed_at`. In the first hour the old release may still be running somewhere.

**A ticket with the label `sentry-mute` is noise.** It stays closed and never opens again by itself. The seed of the first live day files the issues that already stand in Sentry on such a ticket.

**It proves itself before the old code goes.**

1. For 7 days it runs in shadow. It says what it would file and changes no ticket.
2. On its first live day it is seeded once with the issues that are already there, on a muted ticket, so they do not count as new.
3. It runs live for 14 days without a fault.
4. Then the engine is removed. The tables `sentry_project_links`, `sentry_incidents` and `sentry_asks` are dropped only after a check on every machine that `sentry_project_links` is empty.

## Decided against

- **Finishing the engine.** It would prove more, and all of it has to be kept working for a job that a small command does.
- **Waiting for 24 quiet hours after a deploy.** It needs releases, clocks and a state for each issue. A ticket that opens again says the same later, and with much less.
- **A second machine that takes over while the first one sleeps.** Two machines could file the same issue, and to prevent it brings back the claims and the Home of the old record.
- **An agent that reads Sentry.** It would spend a turn on each look, and most looks find nothing.

## Consequences

This takes about a twentieth of the code, and its tickets can be read by anybody. The price is proof. Ontic no longer says that a fix was live and quiet for 24 hours. A closed ticket means that somebody closed it, and a fix that did not help shows only when the error comes back.

An event in the first hour after the close opens nothing. If the error goes on, the next event after that hour does.

It is made for a laptop that is awake while its owner works. While the machine sleeps nothing is filed. Each run looks back 14 days, so the first one after it wakes catches up. What happened before that window is missed.

A title can hold what a visitor typed. It now stays in the history of the board, and everybody who reads the board can read it.

The machine of the lead needs a login for Sentry. When the lead moves, the routine has to move too. Its state is on the board already.
