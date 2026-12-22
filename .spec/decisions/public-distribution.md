---
id: ontic.decision.public_distribution
status: accepted
date: 2026-12-13
affects:
  - ontic.platform
---

# Publish a source snapshot

## Context

Operator history contains private paths and identities. Deployment scripts
and their tests describe hosts that a new installation does not have.

## Decision

Track neutral host defaults, tests and specs. Export committed source without
the files on the reviewed list. Audit the candidate and verify a disposable copy before handing it off.
Measure the signed download through the authenticated browser flow.

## Consequences

Publishing requires a separate decision. Keep private history and the
operator deployment commands out of the public repository.
