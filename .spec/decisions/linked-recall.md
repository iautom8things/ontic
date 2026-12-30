---
id: ontic.decision.linked_recall
status: accepted
date: 2026-12-27
affects:
  - ontic.ontology
  - ontic.tools
  - ontic.platform
  - ontic.access
  - ontic.domains
---

# recall asks the linked machines too, and copies nothing

ontic.decision.fact_sync replaces one point of this: facts of a project do travel between linked machines. What stands here about asking still holds.

## Context

Each machine remembers what was decided and learned on it. The same project can live on two machines, and an agent that starts on one of them knows nothing of what the other holds. It then asks the owner again, or decides something that was decided before, and differently.

Copying what is remembered from machine to machine would need rules for two versions of one fact, for what was taken back, and for what may leave a machine at all. Asking when a question comes up needs none of them.

## Decision

**recall asks, it never copies.** When an agent asks about one project, Ontic asks this machine's memory and the linked machines at the same time. What comes back goes into that one answer and is stored nowhere.

**The machine that answers finds the project itself.** It gets the repository's key, or the slug when neither side has a repository. Ids are never sent. When nothing matches, it says so and searches nothing. A question without a project is not sent at all.

**One domain.** Ontic asks only when the agent reads the project's own domain, and only machines whose link has that domain. The machine that answers checks this again.

**One second.** Ontic asks the linked machines and searches here at the same time, and waits for a linked machine no longer than a second from the start. The search here is never cut short. The machine that answers has the same limit of a second for itself. One sentence names each machine that is offline, late or runs an older release, so that silence never reads as "nothing is known". An unreachable machine is not waited for.

**Each machine has its own block.** It gives at most three sentences, and only when they fit the question. They say who said it and when, and whether anybody confirmed it. Ontic never ranks sentences of two machines against each other. A word is rare or common only within one memory, so their scores do not compare.

**No writes elsewhere.** An agent remembers on its own machine. It cannot replace a sentence that another machine holds, and a ref from there opens nothing here.

## Decided against

- **Keeping the memories in sync.** It is the larger answer to a question that may not come up. First we see whether asking is enough.
- **One ranked list.** It would favor the machine that knows least, because every word is rare there.
- **Waiting for a machine that sleeps.** An agent would stand still for an answer that may never come.
- **Asking about all projects.** One question would then read everything the link may see.

## Consequences

What a machine knows cannot be used while it is offline. The answer says so, and the agent can ask again later.

A fact can stand on two machines in two versions. Each block says where it comes from and when it was said, and the agent or the owner decides.

With one machine nothing is asked, waited for or said.
