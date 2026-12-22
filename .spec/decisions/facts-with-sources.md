---
id: ontic.decision.facts_with_sources
status: accepted
date: 2026-12-04
affects:
  - ontic.ontology
  - ontic.visibility
  - ontic.web.project
  - ontic.backfill
---

# Facts are statements with sources; corrections retire rows; agents never read retired values

## Context

The spec's ontology rules: every fact links to its source, and the source stays where it lives. The app records each change over time with when and why. Two sources that disagree, with neither clearly replacing the other, stay as a flagged conflict. A fact whose only source is deleted keeps a "source gone" mark. An agent may change a fact the owner confirmed or corrected only with evidence that it is stale. A target says each fact appears once with all its sources. Open Question 8 adds that agents' ontology tools never return a corrected value from a fact's history, so warden's rule that agents never see old secrets still holds.

Architecture 03 §4.2 models facts as statements in the Wikidata sense, with Graphiti's world and system time, and planned an EXCLUDE constraint with btree_gist against overlapping current values. The red team changed several parts.

- 04a T9: two concurrent asserts of one triple both see no current fact. The EXCLUDE constraint cannot read another row's conflict state or a link kind's cardinality, and a NULL `valid_from` overlaps everything. 04c D13 replaced it with an advisory lock in `assert`.
- 04b T16: `correct` did not say whether the new row keeps the old row's sources. If not, a correction between two eval runs changes what an answer can cite.
- 04b T14: predicates could drift away from the approved link kinds.
- 04a T31: a failed read could mark a source gone.
- 04a T23: four-character refs collide at 1,500 facts, and a mistyped ref silently cites another real fact.

Stage B1 names this record as its ADR.

## Decision

- A fact is a statement: subject, predicate, and an object node or a value. Several values may coexist, each with its own sources, status (current, replaced, conflict) and review (unreviewed, confirmed, corrected, overridden). Facts carry world time (`valid_from`, `valid_to`) and system time (`recorded_at`, `retired_at`).
- `facts.ref` is "f-" plus 6 characters plus a check character, unique, retried on collision. Answers cite facts with `[[f-...]]` markers.
- `facts.predicate` references `link_kinds.key`. `facts.object_key` holds the normalized object, and a partial unique index on (subject, predicate, object_key) covers current rows.
- A source is a pointer, one row per (kind, locator_key). `fact_sources` links a fact to a source with an excerpt of at most 280 characters, screened by secret-scan.
- Nodes are unique per kind and normalized name, with aliases and a trigram index for near matches.
- `Ontic.Ontology.assert/2` takes `pg_advisory_xact_lock` on (subject, predicate). It adds sources to an equal current fact. For a single-valued predicate with a different current value and no `replaces:`, it keeps both and opens a conflict with a pending item. There is no EXCLUDE constraint and no btree_gist.
- `replace/4` marks the old fact replaced, with `valid_to` and `replaced_by_id` set, and it stays visible, struck. Replacing a fact the owner confirmed or corrected needs evidence, marks the new fact `agent_changed_confirmed` and raises a pending item that offers Override.
- `correct/3` is the owner's. It writes a confirmed row that carries the old row's sources and retires the old row with `review: corrected`. History keeps the old row with their name.
- Every agent read drops retired rows: the ontology tools, the context block, the handoff and the eval tools. A session on a work profile also drops personal rows (ontic.decision.domain_rule).
- `source_gone/2` sets `gone_at` only on a definite not-found from the origin. A failed read, such as mcpd restarting or an expired Slack session, never marks a source gone.
- Agents may propose kinds and link kinds. No fact uses a proposed kind until the owner approves it.

## Consequences

- Exact duplicates cannot exist, so "each fact once with all its sources" holds for equal values by construction. Near duplicates are the backfill's job (ontic.decision.extractors_propose).
- A corrected value, which may hold a leaked secret, stays in history for the owner and never reaches an agent. B2's visibility sweep seeds CANARY-CORRECTED and fails on any tool response that carries it.
- A correction keeps the sources an answer can cite, so a fix between the Claude run and the Codex run does not change the grade.
- gates-host proves the lock: N concurrent asserts of one triple give one fact with N sources, and overlapping single-valued asserts give one conflict.
- Only `assert` keeps two current values of a single-valued predicate from overlapping. The database has no constraint for it.
- The page needs a chip state for each case: unreviewed, retired ("Corrected, now: <value>"), replaced, unknown ref and source gone.
- A mistyped ref fails its check character and reads as an unknown fact instead of citing a different one.
