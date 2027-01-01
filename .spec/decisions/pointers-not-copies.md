---
id: ontic.decision.pointers_not_copies
status: accepted
date: 2026-12-04
affects:
  - ontic.runtime.session
  - ontic.web.threads
  - ontic.visibility
  - ontic.ontology
  - ontic.outbox
---

# The database keeps pointers to harness storage, never message bodies or traces; free text is 280-character excerpts and draft payloads

## Context

The spec says the app does not copy conversations or tool traces into its own database. Each harness keeps its sessions in its own storage, the app keeps a pointer (harness, profile, session id), and the page reads past conversations from there. The database holds the ontology, definitions, audit history and small session records. Open Question 6 lists what a session record holds: agent, definition version, harness, model, profile, start and end, why it ended, usage and the pointer, with no bodies or traces.

warden's transcript guard blocks raw transcript reads by agents, because transcripts can hold old secrets. The page may show the owner past conversations unredacted, since only they can log in.

Architecture 03 flag 6 named the two kinds of free text the design does store: fact excerpts of at most 280 characters, screened, and draft payloads in holds. 05 reading 4 confirmed that both fit the rule, since neither copies a conversation.

## Decision

- The database holds no message bodies and no tool traces.
- A `sessions` row holds the agent, definition version, harness, model, profile, binary version, start and end, end reason, usage, and a pointer to the harness session (harness, profile home, harness session id). `turns` hold seq, timing, usage, and served and cited refs, never text.
- The only free text is `fact_sources.excerpt`, at most 280 characters and screened by secret-scan, and draft payloads in `holds`. `change_rows` leaves out `holds.payload`, so draft text lives in one place.
- Amended 2026-12-09 (stage C1, helpers.council): a council member's `sessions` row also holds two short metadata labels, `council_topic` and `council_role`, each one line of at most 120 characters and screened by secret-scan before it is stored. They name the council and the member's angle so the rail and the parent's thread can show them; they are never a brief, a prompt or an answer. A council's answers reach the parent as one inbox message, whose text the inbox clears once the harness takes it, and are read again from each member's harness storage, never stored.
- Amended 2026-12-12 (helpers.ask). Like `council_topic` and `council_role`, `sessions.title` holds only an explicit metadata label. Ontic screens the caller's topic for secrets and limits it to one line of at most 120 Unicode code points. It never derives a title from a brief, prompt or answer. Without a topic, the column stays null and the UI shows the model and effort.
- Amended 2027-01-01 (ontic.attention.left_waiting): a note on Home quotes the one sentence of a reply that says something waits on the owner, at most 280 characters, and at most 5 lines of 200 from the list under it. Both are screened by secret-scan first. Without the words the owner could not tell from Home whether the thread needs them.
- Amended 2027-01-01 (ontic.decision.temporary_machine_copies): a machine its owner marks as temporary gets a full copy of its conversations, as files on a linked machine that stays. Every other machine keeps pointers, and the database still holds no bodies.
- `backfill_chunks` keep record ranges, token counts and status, never text. The frozen triage-chief archive and uploads are files under `Ontic.Paths`, not rows.
- The page reads past conversations through `Harness.history/1` from the pointer, under the pointer's profile home and never a hard-coded ~/.claude. It shows them to the owner unredacted.
- Agents read harness storage only through transcript-grep, redacted: `conversations.read` on Claude and Codex, and the last records the handoff uses.
- The context block, the since card and the handoff are built when needed from Ontic's records plus transcript-grep reads. None of them is stored.
- When harness storage no longer has a session, the reader says so ("Claude no longer has this session in its storage"), and the record stays.
- Retention: Claude's cleanupPeriodDays is already 3650. Spike S0c checks whether Codex expires sessions, and G2 raises agy's `general.sessionRetention.maxAge` if agy honors it.

## Consequences

- The database stays small and holds no transcript that could carry an old secret. Secrets in conversations stay in harness storage behind warden's guard.
- Each harness needs its own reader, and each reader arrives with that harness's stage.
- If a harness deletes a session, Ontic keeps the record and loses the text.
- A searchable log aggregator waits until after week one.
- The fact panel shows a short excerpt and an Open link to the source where it lives, not the source's full text.
