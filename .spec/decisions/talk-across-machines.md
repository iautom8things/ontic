---
id: ontic.decision.talk_across_machines
status: accepted
date: 2026-12-27
affects:
  - ontic.tools
  - ontic.workers
  - ontic.runtime.session
  - ontic.domains
  - ontic.access
---

# A start on a linked machine happens once, and a message finds the work where it is now

Nothing in this decision is built yet. The specs describe what runs today. Each step changes them when it lands.

## Context

An agent can start a worker on a linked machine and write to agents there. But every machine keeps its own records, and each can be asleep at any time. So these things go wrong:

- The answer to a start gets lost, and a second try makes a second worker.
- A message to a worker that is still being set up is refused.
- A wake goes to a session that was replaced, or to a thread that has moved away.
- A worker the owner stopped runs again because another agent wrote to it.
- Two workers cannot reach each other when their machines are not linked.

## Decision

**Names stay as they are.** An agent, a thread, a worker's ticket or a session has its plain name on its own machine, and is `machine/name` from another one. A worker's name takes messages as soon as its start is accepted. The worker reads them after its brief.

**A worker knows its team.** Its first message says who started it and which workers of the same starter run beside it, each with a name that works from its own machine.

**A start has an id of its own.** The machine that asks makes the id. The machine that gets it remembers the id, also after a later run of the same ticket. A repeat with the same id answers with the same worker, whether it waits, runs, was stopped or has ended. No answer is never a no. Ontic then says that the work may have started, starts nothing in its place and asks again by the id. An agent can still choose to start it elsewhere.

**One path wakes an agent.** Messages, timers, pull request notices and finished workers all take it. Each wake has a fixed id, so a repeat of it does nothing, and each new event has a new one. It resumes a worker or thread whose session has ended or was put to sleep. Until a wake comes, an idle one runs no model and costs nothing. A wake meant for an earlier session of a worker or thread goes to the session that runs now. When the thread has moved to another machine, the wake goes on to that machine under the same id. It never starts the old copy.

**A stop holds against other agents.** Their message does not start a stopped worker. The sender reads that it was stopped and whom to ask. The owner, the agent that started it and the lead of its project can still wake it.

**Code travels as a pushed branch.** A message names the branch and the commit. Files go with a message only for what git should not hold, such as logs and pictures.

**One machine may pass a message on.** When one agent started two workers and their machines are not linked, the machine of that agent passes their messages on. Ontic does it without waking the agent. It is one hop, inside one domain that both links allow. The recipient sees who wrote, and the sender learns what became of the message. Machines that are linked talk directly.

**An older release is told only what it knows.** Each machine says which of these things it understands. Ontic never sends the others as if they were understood, and tells the agent what does not work there.

## Decided against

- **Starting again after a timeout.** Two workers would do one job and push to one branch.
- **Recognizing a start by its ticket.** The ticket may have run there before, and its old worker would pass for the new one.
- **Sending patches through Ontic.** It would be a second way to move code. The check for secrets can also change a patch, so that it no longer applies.
- **A shared folder on all machines.** Two agents who edit one file would lose one version.
- **Passing messages on for everybody.** A machine could then wake work on one that never linked to it. Having started both workers is the permission.

## Consequences

A lost answer or a sleeping machine delays work and does not double it. No code can stop a worker on a machine that is out of reach, so a second worker for the same job is always somebody's choice, never Ontic's.

A message that has to be passed on waits while the machine in the middle sleeps. Work that was never pushed cannot be seen from another machine.

With one machine there is no link, no hop and nothing new to set up. Messages to a worker that is still starting and stops that hold help there too.
