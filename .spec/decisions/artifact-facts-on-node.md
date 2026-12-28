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

Keep the facts in the node's props, written at the turn's end through the ledger and merged when a later turn makes the artifact again. Keep at most 280 characters of its words for search, screened like every agent text (ontic.decision.pointers_not_copies). Store no page, widget or chart as a record: a preview reads Exoterm, the file or the harness's own storage when the owner picks the row, and holds an Exoterm answer in memory for two minutes. Frame only HTML Ontic can hand to the sandbox itself; a Claude or Codex page opens in the browser.

One copy is allowed, a small picture of a page, widget or large image for the /artifacts page (amended 2026-12-28). It is a cache and never a source: it is drawn from the artifact when someone looks, kept on this machine alone under the cache folder and its domain, capped at 256 MB with the least recently used deleted first, and served only while the artifact stands in that domain. No fact, search, agent tool or linked machine reads it, and the folder can be deleted at any time.

## Consequences

Agents read the same facts through the ontology tools. An artifact whose file, page or session is gone keeps its row and says so on a pick. Each shown widget adds a node and its links. Work from before this reads its facts from its URL or path. The library filters and sorts in the database, so a migration of 2026-12-28 stored the provider, content type and time that older nodes lacked, and every new artifact node starts with them. A picture of an artifact that was put away can stay on this disk until the cache needs its room, but nothing serves it.
