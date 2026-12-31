---
id: ontic.decision.sentry_triage
status: superseded
superseded_by: ontic.decision.sentry_triage_on_board
date: 2026-12-31
affects:
  - ontic.sentry
  - ontic.events
---

# One row for each Sentry issue, one Home, held by a ticket on a board

ontic.decision.sentry_triage_on_board supersedes this record. The specs describe the code of this one until it is removed.

## Context

An agent can hear of a new Sentry issue. It then knows one event, and forgets it with its context. Whether somebody works on the issue, whether the fix is live and whether it helped is looked up each time, by a model, and two agents can do it twice.

## Decision

**Plain code keeps the state.** Each issue has one durable row that goes from new to closed and back. No model reads Sentry. The project's PM gets facts and one question, and decides.

**One machine writes.** The rows of a Sentry project live on its Home alone. The machine with the login may be another one. It reads and sends how things stand.

**A ticket decides who is Home.** Two machines can each have a login, and two projects can name the same Sentry project, so neither a neighbor nor the project's own board can tell. A push to the remote of one shared board is atomic: the second machine has to fetch before it can push, and sees the first one then. The ticket needs no new service, and a person can read it.

**Two setups at once may both be refused.** They never both go on. Trying again is cheap, and two Homes would file each ticket twice.

**No timer moves Home.** A machine that is silent may be asleep, and would write again when it wakes. Only its own stop frees the place, and only for the same rows, so no history is lost and no old copy goes on.

**A number guards every write.** An ownership has a number that only grows. The rows, the wishes at the reader and the claim carry it, so a Home that was replaced changes nothing, wherever it wakes.

**What Sentry names is not trusted.** Whoever can send an error can choose its type, file and title. A name stands in Ontic's own lines only when the project's repo has it. The title stands nowhere.

## Decided against

- **An agent for triage.** It would read what a stranger wrote and spend a turn on each issue.
- **A list of all claims at the reader alone.** Two logins are two readers, and neither knows the other.
- **Choosing Home by election or silence.** It is right only while every clock and link works.

## Consequences

A watch needs a board with a remote that all machines of the organization reach. While the remote is away no watch starts or stops. One that runs goes on.

The first watch of a machine waits for every linked machine for work. One that is off has to be started or unlinked first.

A setup that is cut off between the push and the save leaves its claim. The next setup on the same machine sees that no link has its number, gives it back and goes on. A machine that lost its database looks the same when its watch was never stopped, and then starts without the old rows.
