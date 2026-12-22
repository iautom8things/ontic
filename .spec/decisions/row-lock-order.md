---
id: ontic.decision.row_lock_order
status: accepted
date: 2026-12-13
affects:
  - ontic.platform
---

# Acquire row locks in a consistent order

## Context

Two transactions can deadlock when they lock overlapping rows in different
orders. The hold and thread queries already sort by primary key to agree on
which row to lock first.

## Decision

This supersedes the ID ordering ban in `ontic.decision.postgres` only for
queries that use `FOR UPDATE` or `FOR SHARE` to acquire locks in ID order.
Display lists still use `inserted_at` or a sequence column.

## Consequences

The ordering check inspects each query separately. A lock on one query
cannot excuse an ID sort in a neighboring query.
