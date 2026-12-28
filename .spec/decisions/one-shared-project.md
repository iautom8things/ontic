---
id: ontic.decision.one_shared_project
status: accepted
date: 2026-12-28
affects:
  - ontic.access
  - ontic.domains
  - ontic.tools
  - ontic.workers
  - ontic.web.threads
---

# The owner may open one personal project to a work machine

## Context

A link can serve one domain. A machine that is only for work then sees nothing personal, not even that it exists. That is right for nearly everything.

But one personal project can be about work on both machines. Its lead is on one of them, and agents and workers on the other need it. Before this decision the owner could open the project to messages, and still not see it from the work machine. So the owner could not send a message there to the lead.

## Decision

- **One switch for each project.** It is off by default, only the owner sets it, and it is read on the machine that has the project. It opens the project to reading and writing, not only to messages.
- **Nothing is relabelled.** The project stays personal and the link stays for work only. The rows carry their own domain and a mark that says they are shared.
- **One function decides.** The snapshot, the routes, the streams, the lists and the messages ask the same question, and the answer is no unless the owner opened the project.
- **A thing of two projects takes the stricter one.** A thread that came from a closed project, or whose agent leads one, stays closed.
- **What was not asked for stays closed.** Starting and stopping, approvals, tickets, memory, files and settings do not open, and the other machine draws no button for them.

## Decided against

- **Allowing personal on the link.** It would open every personal project at once.
- **Marking the project as work.** Its repository, logins and memory would change sides with it.
- **Hiding on the reading machine.** What reaches a machine can be read there, so the sending machine leaves it out.

## Consequences

The words in the project's threads can be read on the work machine, also where they speak of another project. No code can tell. The switch says so.

Every new route, act or list for a linked machine is closed for such a project until somebody opens it by name.
