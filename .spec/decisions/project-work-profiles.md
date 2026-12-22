---
id: ontic.decision.project_work_profiles
status: accepted
date: 2026-12-14
affects:
  - ontic.domains
  - ontic.web.project
  - ontic.ontology
  - ontic.tools
  - ontic.workers
  - ontic.runtime.session
---

# The owner may share one personal project with work profiles

## Context

Shared tooling can live on a personal board. Moving the project to Work would expose it to unrelated work sessions.

## Decision

This supersedes the blanket refusal in ontic.decision.domain_rule for personal projects the owner explicitly shares. Store the switch on the project and record changes in the ledger. Keep the project's domain and the session's profile domain intact. Check the stored grant at launch and on each tool call. Work-only hosts still refuse personal projects.

## Consequences

A work session can see its shared project alongside work data. Every personal node a fact touches must belong to that same project. Existing sessions lose the exception on their next tool call after revocation. Revocation cannot recall content already sent to a model.
