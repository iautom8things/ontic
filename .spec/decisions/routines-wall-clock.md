---
id: ontic.decision.routines_wall_clock
status: accepted
date: 2026-12-10
affects:
  - ontic.schedules
  - ontic.web.shell
---

# Routines are cron on this Mac's wall clock, one tick each, written by the owner only

## Context

The owner wants prompts of their own to go out on a cadence: a weekday brief, a weekly digest, a daily sweep. Oban's cron plugin reads config/runtime.exs, which is code, not data they edit. `Oban.Cron.Expression.next_at/2` keeps a DateTime's UTC offset when it moves the wall-clock fields, so across a daylight saving change it answers an hour off, and outside prod it raises for any zone but UTC. `Ontic.Ops.LocalZone` knows only Etc/UTC and the host's zone. A prompt an agent could schedule for itself would be a new injection path.

## Decision

Keep routines in two unaudited tables, as watches are: schedules (the cron expression is the only record of the cadence, with no preset or zone column) and schedule_runs (the newest 20 per routine, one scheduled run per slot by a partial unique index). Compute the next slot on the naive wall time and read it back through LocalZone, taking the first instant of a repeated hour and the first minute after a skipped one. Run each routine through one Oban job waiting for its next slot on the watches queue, moved in the same transaction as every save, pause, resume, delete and restore. Deliver through the watches' delivery path, stamped as the owner's routine. Only the owner writes routines in version 1; agents get no tool for them.

## Consequences

A routine keeps 08:30 across DST without a tz dependency, and a zone other than the host's can't be picked. A slot runs at most once even if two ticks race. Routines leave no ledger history; Delete is a soft delete Undo can take back for a day. A Mac that was off runs a slot missed by two hours or less once at boot and records an older one as skipped, never a burst of catch-ups.
