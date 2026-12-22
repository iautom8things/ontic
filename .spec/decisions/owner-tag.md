---
id: ontic.decision.owner_tag
status: accepted
date: 2026-12-21
affects:
  - ontic.access
  - ontic.ledger
  - ontic.runtime.session
  - ontic.evals
  - ontic.look
  - ontic.backfill
  - ontic.domains
  - ontic.ontology
  - ontic.tools
---

# Ontic stores the owner as owner

## Context

Releases through 0.1.6 stored the first user's name as the owner's tag: the ledger actor, the sender of a turn or an inbox message, the grader of a marked answer, the author of a Look version, and, as `ended_by_<name>`, a session the owner ended. Peers received the same word, and every new install wrote it. Ontic has one owner, whoever installed it, so the tag named the wrong person on every host but one. Five requirement ids carried the name too.

## Decision

- Ontic stores and sends `owner` and `ended_by_owner`. The five ids become `ontic.backfill.source_list_approved_by_owner`, `ontic.domains.req.owner_only_fields`, `ontic.evals.claude_graded_by_owner`, `ontic.ontology.req.agents_propose_owner_approves` and `ontic.tools.owner_fields_held`, each with the same statement.
- `Ontic.Compat.LegacyOwner` is the only module that knows the old spelling. It reads and writes only the current one on every column that can hold the tag, renames old input from callers, peers, queued jobs and bookmarks, and lets queries match both spellings.
- One migration rewrites stored rows while the previous release serves. The database checks keep accepting the old spellings, so the previous release still writes and reads after a rollback.

## Consequences

A fresh install never stores the name. A host that ran an older release keeps a few rows in the old spelling, written between the migration and the switch or after a rollback, and they read as the owner's. The public audit rejects the name outside `LegacyOwner`. Dropping the old spellings from the checks, and the module with them, waits until no host or peer can run 0.1.6.
