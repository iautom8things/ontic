---
id: ontic.decision.worker_marks
status: accepted
date: 2026-12-15
affects:
  - ontic.web.shell
  - ontic.workers
---

# Workers share their starter's mark

## Context

The fleet groups workers by project. A distinct mark for each worker hid which agent started it. Helpers already show the parent.

## Decision

Copy the starter's shape and hue into the worker row when it starts or queues. Read a remote starter from the named peer's cached snapshot. Use the neutral worker tile when the starter has no known pick. Keep unique picks for chat agents.

## Consequences

Every reader can keep using the worker row without looking up a parent. Reusing a worker for a new start replaces its mark for all sessions under that ref. Existing rows take their local starter's pick during migration. Historical remote starts lack a local parent and become neutral.
