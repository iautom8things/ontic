---
id: ontic.decision.extractors_propose
status: accepted
date: 2026-12-04
affects:
  - ontic.backfill
  - ontic.ontology
  - ontic.handover
  - ontic.visibility
---

# Extractors propose candidates and an ordered merge commits facts; the archive arrives by import only

## Context

The spec asks for a one-time backfill of triage into ontology facts: triage-chief's 54-day conversation, triage's Slack channels and threads, its Jira tickets and bw boards, and links to its artifacts. Nothing is summarized. The backfill must read triage-chief's transcript without breaking warden's transcript guard and without copying old secrets into the ontology. A target says each fact appears once with all its sources.

Architecture 03 §10.1 and §10.2 fetched the archive from annex over SSH with an AirDrop fallback, and had extractors assert facts directly from chunks of about 8 typed turns. The red team found:

- 04a T9: chunks and sources run in parallel, so an older value arriving after a newer one opens a conflict. Extractors word one value differently across chunks. Concurrent asserts race, and node creation had no unique key.
- 04a T10: eight typed turns of a long session carry megabytes of tool output past the MCP tool-result cap, the transcript holds 28 compaction summaries, and record-range locators shift when transcript-grep changes.
- 04c D11: the SSH path may not work from launchd, which sets no `SSH_AUTH_SOCK`. Import from Downloads meets "copies once" by itself.
- 04e H5: nothing measured "each fact once".

05's changes table took the fixes, and stage E1 names this record as its ADR.

## Decision

- The archive arrives by import only. The owner copies triage-chief's session file or files from annex to homebox (AirDrop to Downloads, or any copy) and taps Import on the Handover tab. `Ontic.Archive.import` copies them into the archive dir under `Ontic.Paths`, records sha256 and size, sets 0444 and the immutable flag through the `Ontic.Archive.Freeze` behaviour, and refuses a re-import of the same sha. There is no SSH path.
- Agents never read the archive file. Ontic reads it only through transcript-grep (`Ontic.Guarded`), which redacts. Agents get redacted text through `archive.search` (capped) and `archive.read_chunk` (cursor paging).
- Chunks follow a token budget over what the extractor reads: user and assistant text in full, each tool call as its name and a short argument summary, and tool results cut to a bounded excerpt. Compaction summaries are skipped. Locators use each record's own uuid. `backfill_chunks` keeps the record range, token count and status, never text.
- Extractor sessions run the Backfill extractor definition: system kind, Claude on claude-work, built-in tools off, archive and candidate tools only. They write `fact_candidates` (subject text, predicate, value, source, observed_at) and never write facts.
- A merge job per (subject, predicate), in world-time order, commits facts. It resolves entities with trigram matching and a review list. It folds equal values by normalized text, then by equivalences the extractor proposed, which the digest lists. It writes replacements in order with `valid_to` set, opens conflicts only for disagreements at the same time, and takes `valid_from` from the source's `observed_at` when the text gives none. Sources and current facts upsert with `INSERT ... ON CONFLICT`.
- Jobs run on the `backfill` queue with concurrency 2: ArchiveChunk, SlackChannel, JiraFilter, BwBoard, Artifacts, Merge and Consolidate. Consolidate runs once and only proposes node merges. Chunk status is the idempotence key, and a retried chunk replaces its own candidates. Oban's Lifeline rescues orphaned jobs.
- `Backfill.start/1` refuses until the 10 questions are saved and the source list is approved. No tool an extractor holds returns the questions.
- The duplicate audit runs before the digest: zero exact duplicates, every predicate an approved link kind, and each near-duplicate pair (trigram similarity of `value_text` at 0.8 or more for one subject and predicate) proposed as a merge in the digest. E2's gate requires none left open after the owner's review.
- Every candidate and fact write passes secret-scan. The run checks claude-work headroom before it starts, retries a quota-hit chunk later on its own, and raises one pending item per run.

## Consequences

- No model writes a fact during the backfill. Ordering and folding are deterministic code, tested in CI with a fake extractor.
- An older value that arrives late lands as replaced, not as a conflict. A re-run adds nothing twice.
- The digest's conflicts are real same-time disagreements, and its near-duplicate list is bounded and reviewable.
- The owner picks and copies the archive file themselves. Ontic lists nothing on annex.
- The archive stays frozen, agents see only redacted chunks, and the owner reads it unredacted at /projects/:slug/archive.
- `fact_candidates` is one more table that holds extracted text, and it passes the same secret-scan as facts.
- The backfill spends claude-work quota, so build lanes run on personal profiles.
