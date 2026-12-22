---
id: ontic.decision.linux_platform
status: accepted
date: 2026-12-13
affects:
  - ontic.platform
  - ontic.access
  - ontic.backfill
  - ontic.runtime.session
---

# Linux archive guarantees and authenticated browser ingress

## Context

Linux lacks the macOS user immutable flag. A detached process can also leave its
original process group. Phone users need a browser route without exposing agent
operations.

## Decision

For Linux only, replace the immutable flag in ontic.decision.extractors_propose
with a digest-addressed file and verification against its database row on read.
Label it tamper-evident and refuse mandatory immutability. Use procfs for process
identity and confine directory matching to managed workdirs.

Extend the origin list in ontic.decision.split_endpoints only when the owner
configures authenticated HTTPS ingress. Keep both listeners on loopback.
Retain the exact Tailscale login check and owner sign-in.

## Consequences

Verified reads need temporary disk space. The database must remain trusted.
The proxy operator must strip incoming forwarding headers and protect the
shared credential. Setup and agent operations stay local.
