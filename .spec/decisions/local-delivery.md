---
id: ontic.decision.local_delivery
status: accepted
date: 2026-12-12
affects:
  - ontic.outbox
---

# Bind local drafts before approval

## Context

An operator can run an MCP server locally without mcpd. A caller can die
after the server accepts a message but before Ontic records success.

## Decision

For explicitly configured local writes this supersedes the mcpd-only rule
in ontic.decision.drafts_in_ontic. Shared credentials and remote cards stay
on mcpd. Ontic binds each new local draft to the mount configuration.
Only the process that commits the approval and unique intent can write.
The recipient must support read-only lookup by delivery ID.

## Consequences

A missing receipt leaves an approved draft unresolved. Ontic never guesses
whether the recipient accepted the write. Restoring a changed mount allows
receipt lookup to resume. The operator grants model reads separately.

The previous sender can submit any pending draft on a tap. A pending local
draft therefore stores the legacy withdrawn status without a result.
The current reader treats that combination as pending only on a local
backend. A real withdrawal always writes a result. Approval claims the
same row and creates the intent in one transaction.
