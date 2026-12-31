---
id: ontic.decision.where_work_starts
status: accepted
date: 2026-12-27
affects:
  - ontic.workers
  - ontic.tools
  - ontic.platform
  - ontic.access
  - ontic.web.shell
---

# Work starts where it was asked for or on the saved Host, and moves by itself only when that machine is full

The specs describe what runs today. For workers this decision is built. A new thread has no Auto yet, and nothing spreads a burst or an evaluation yet. Each step changes the specs when it lands.

## Context

Without this, a worker starts on the machine where somebody asks for it, unless they name another one. When that machine has no place left, the worker waits in line, also while a linked machine has nothing to do.

The load average alone cannot decide this. Some systems count threads that only wait, so a machine can read as overloaded while much of its processor is free. A percentage cannot decide it either. A small computer that is almost idle can have less to give than a large one that is half busy.

## Decision

**Work stays while there is room.** Ontic moves a start by itself only when this machine is full: it has no free place for a worker, or its processor was busy in two readings in a row. Another machine must also suit the work.

**The kind of work counts.** A worker that builds or tests is heavy work. It moves by itself only to a machine with clearly more effective capacity, and with enough memory and disk. A question, a review or a judge mostly waits for a model. For such light work a free place and a usable account are enough, so a small machine is fine.

**Effective capacity is free cores times the measured speed of a core.** The owner can set it by hand, and that wins. A machine with no free place has none. A percentage alone never ranks machines. Memory pressure and free disk are hard limits: a machine that is short of either gets no heavy work that moves by itself or comes to it as the Host, however many cores are free. While a disk of Ontic, its database or its worktrees is almost full, that machine takes no work at all that did not name it. A reading that is missing counts as unknown. Unknown never holds back a start here and never sends one away.

**The machine that gets the work decides.** It checks under its own lock, counts what it has just accepted, and gives one of four answers before it prepares anything:

- **accepted**: the place is taken for this start.
- **existing**: this start, or a worker on the same ticket, is already there.
- **busy**: the work would have to wait.
- **ineligible**: it cannot run there, and the answer says why.

**Work still moves to a second machine when the first one is busy.** A laptop that can build takes work while the usual build machine is full. Three checks keep that safe:

1. **What is missing here does not end the search.** This machine may have no checkout of the repository, or no copy of the ticket board. It still asks the other machine, which looks at its own. When none has it, the start fails here, and the answer names each machine that was asked with its reason. A ticket that only the other domain has here is not named to another machine.
2. **A branch holds work here only when it has something to lose.** Before a local branch keeps work here, Ontic compares it with what the last fetch or push from here knows of origin. A branch that is pushed, or older than the one there, holds nothing back. One with commits that were never pushed does, and the answer says so. A worker that waits or runs here keeps its ticket too. Changes that nobody committed do not count and stay in the worktree here.
3. **The machine that gets heavy work checks its CPU, memory and disk first.** When it is short of one, it answers busy.

After busy or ineligible, Ontic asks the next machine. When none takes the work, it starts here, or waits in line here as today. When no answer comes, the work may have started, and ontic.decision.talk_across_machines applies.

**Spreading on purpose does not wait for a full machine.** The owner can name a machine, pick auto for a new thread, or spread a burst, a swarm or an evaluation. The work then goes out at once. Each machine that gets some still gives one of the four answers. Only work that moves by itself is held to the careful rule above.

**A named machine always wins.** Ontic never moves such a start. If that machine cannot run it, the caller reads why.

**A named machine means only there. A saved Host means there first.** The Host that the owner saved for workers is asked before all others, also while this machine has room. When it cannot take the work, the start goes on as if no Host was saved, and the answer says why.

**Work moves once.** A start that came from another machine is never sent on, also when it was spread on purpose. What such a worker starts stays on its machine too, unless it names another one.

**Each machine says for itself whether work may come by itself.** The owner turns this on for each linked machine, on the machine that would do the work. It is off until then. Being allowed to connect is not this permission. A saved Host needs only the permission to start work there, since the owner chose that machine.

**Quota never makes a machine better.** The same account has the same quota everywhere. A used-up account only rules out the machines that would run on it. It never holds work back.

## Decided against

- **Choosing from the last known state alone.** Several starts in one second would all pick the same quiet machine. Only that machine knows what it has just accepted.
- **Waiting in line on another machine.** It may go to sleep with the work in its line while there is room here.
- **One scheduler for all machines.** Every machine would depend on the one that runs it.
- **Moving work that already runs.** Its worktree and its conversation are on that machine.
- **Keeping all work on one build machine.** Work would wait in line while a second machine that can do it is idle.
- **Asking that a repository was built there before.** A new machine could never take its first work.

## Consequences

This record sets no numbers. `Ontic.Fleet.Scheduler` and `Ontic.Workers.Admission` hold first guesses for how busy is full and how much more capacity is clearly more, until real choices are measured.

Work can start here while a linked machine is a little faster. That is the price for work that does not move without need. The answer to a start names the machine it runs on and why, so the agent can write to the worker there.

Comparing a branch asks nobody over the network. When git cannot compare it, the branch keeps the work here, since nobody can tell what would be lost.

If choosing a machine fails, the work starts as it does today. With one machine there is nothing to choose and nothing to measure for it, and a start costs what it costs now.
