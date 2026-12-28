---
id: ontic.decision.one_lead
status: accepted
date: 2026-12-27
affects:
  - ontic.agents
  - ontic.access
---

# One conversation on one machine leads a project, by a number that only the owner's tap raises

## Context

A project can be on several linked machines, and each of them has a lead conversation for it. Two leads give the same work out twice. The machines are not always connected, and a laptop sleeps for hours.

## Decision

- Each machine keeps a pin for the project: which machine leads, and a number.
- The owner's tap makes a machine the lead. It writes the highest number that machine knows, plus one. Setting a project up on another machine does the same for the machine that asks, when no machine leads yet. The other machine then has the project without a lead of its own, as a place for workers. The other machine then has the project without a lead of its own, as a place for workers.
- A machine that hears of a higher number copies it. It never lowers one.
- There is no election, no timeout and no clock. A lead that is asleep stays the lead. Work for it waits, or the owner taps another machine.
- Another conversation that leads on the same machine keeps the number. Only that machine says which conversation it is, since a copy may be old.
- With no pin each machine keeps its own lead, as with one machine.

An election was turned down. With two machines there is no majority, and a sleeping laptop would lose the lead each night.

## Two machines that were apart

- One was made the lead while the other could not hear it: the higher number wins on both when they connect again. The owner does nothing.
- Both were made the lead while apart, with the same number: neither gives way. Each keeps itself as the lead and notes the other one as tied. The owner's next tap on either machine writes a higher number, and both follow it.

## Consequences

- While two machines are apart they can name different leads. It ends when they connect, or with one tap.
- An older Ontic knows no pin. It keeps its own lead until it is updated.
