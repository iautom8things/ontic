---
id: ontic.decision.public_distribution
status: accepted
date: 2026-12-13
affects:
  - ontic.platform
---

# Develop in the public repository

## Context

Operator history contains private paths and identities. Deployment scripts
and their tests describe hosts that a new installation does not have.

## Decision

Track neutral host defaults, tests and specs, and develop in the public
repository. It began as an audited export of the private one, and no export
step remains. Operator files live outside it, and their owner checks each push
for private text.
Measure the signed download through the authenticated browser flow.

## Consequences

A pushed commit is published for good, even when a later one removes the text.
Keep private history and the operator deployment commands out of the public
repository.
