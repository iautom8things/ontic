---
id: ontic.decision.artifact_facts_on_node
status: accepted
date: 2026-12-11
affects:
  - ontic.artifacts
  - ontic.ontology
---

# An artifact's facts live on its ontology node, and its content stays where it was made

## Context

Every turn already links the artifacts it made as nodes, with a path or a URL alone. The Artifacts pane needs to list, search and preview them by thread, agent and project, with the host, the version and the turn that made each. A table of its own would hold a second copy of what the node names, and could disagree with it.

## Decision

Keep the facts in the node's props, written at the turn's end through the ledger and merged when a later turn makes the artifact again. Keep at most 280 characters of its words for search, screened like every agent text (ontic.decision.pointers_not_copies). Store no page, widget or chart: a preview reads Exoterm, the file or the harness's own storage when the owner picks the row, and holds an Exoterm answer in memory for two minutes. Frame only HTML Ontic can hand to the sandbox itself; a Claude or Codex page opens in the browser.

## Consequences

Agents read the same facts through the ontology tools. An artifact whose file, page or session is gone keeps its row and says so on a pick. Each shown widget adds a node and its links. Work from before this reads its facts from its URL or path. The library filters and sorts in the database, so a migration of 2026-12-28 stored the provider, content type and time that older nodes lacked, and every new artifact node starts with them.
