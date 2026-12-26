---
id: ontic.decision.raw_transcripts
status: accepted
date: 2026-12-06
affects:
  - ontic.visibility
  - ontic.tools
  - ontic.backfill
  - ontic.harness.codex
  - ontic.harness.claude
  - ontic.handover
  - ontic.platform
  - ontic.runtime.session
retires:
  - ontic.visibility.transcripts_through_guarded
  - ontic.visibility.guarded_refuses_bad_paths
  - ontic.visibility.transcript_secrets_redacted
  - ontic.tools.conversations_read_guarded
  - ontic.tools.guarded_refuses_bad_paths
  - ontic.harness.codex.agent_reads_guarded
---

# Readers open transcripts and the archive themselves; nothing redacts what agents read

## Context

Ontic read harness transcripts, the frozen triage-chief archive and logs for agents only through `Ontic.Guarded`, which ran transcript-grep over an explicit list of absolute paths so secrets were redacted before an agent saw text. That came from the spec's Technical Constraints, warden's transcript guard and the floor line "Agents never see old secrets".

It cost three things:

- Speed. A full read of triage-chief's 250 MB archive took 185 s on homebox, almost all of it redaction, and that broke the backfill's start.
- Complexity. Guarded, its path rules, its timeouts and its exit-status handling sat in every reader, and the start job scaled its timeout to the archive's size only because of transcript-grep.
- Spec. Visibility, tools, backfill, handover, harness-codex and platform carried requirements and scenarios for the redactor and its fake.

The owner ruled on 2026-12-06: "i think im going to hate the secret redactor design. i want it gone. its overengineering."

## Decision

This record replaces the parts of earlier records named below. The rest of each record stays in force.

- `Ontic.Guarded` and every use of transcript-grep leave Ontic. The readers open the files themselves: `Ontic.Backfill.Reader` (records, chunk records, pages and search for the archive tools and the start job), `conversations.read` for Claude and Codex, and the session and archive pages. They parse JSONL with Jason and stream each file a line at a time. The archive reader decodes in batches across the schedulers, so a 250 MB archive reads in about two seconds. Output shapes, caps and paging stay as they were.
- Text from transcripts and the archive reaches agents as stored, unredacted, and through them reaches their model providers. This replaces "Agents read harness storage only through transcript-grep, redacted" and the transcript-grep reads of the context block in ontic.decision.pointers_not_copies, and "Ontic reads it only through transcript-grep (`Ontic.Guarded`), which redacts" and "agents see only redacted chunks" in ontic.decision.extractors_propose. For Ontic's readers it also replaces "Agents never see old secrets" in ontic.decision.friction_floor.
- The rules about scope stay, since they are about access, not secrets. An archive tool reads only the calling session's project archive. `conversations.read` opens only the one file the named session's pointer resolves to under the pointer's home, named for that session's own id, and a work session is still refused a personal one outside its own project. `sources.read` opens no transcript and no archive file, and the work-domain rules stay as they are.
- The start job's read keeps one plain limit, 2 minutes, after which the Backfill row takes a start as stopped and offers Retry. The timeout that scaled with the archive's size goes.
- transcript-grep leaves the list of outside systems behind a behaviour with a fake on PATH, which replaces its place in ontic.decision.test_tiers.
- Write-side screening does not change. Agent and backfill writes still pass secret-scan before the ledger opens its transaction, a finding is stored as [redacted], and a backfill candidate drawn from the archive still fails closed, so an old secret does not land in the append-only ontology.

## Consequences

- An agent that reads a transcript or the archive can see any secret it holds, and so can the agent's model provider. The owner accepts that for speed and simplicity.
- The backfill's start reads a 250 MB archive in seconds instead of minutes, and `archive.read_chunk` and `archive.search` answer in well under two seconds on it.
- An archive candidate that quotes a secret is refused at the ledger, so an extractor that copies one sees the write fail and goes on.
- warden and the dotfiles transcript guards on the owner's machine are outside Ontic. Whether they change is their separate call.
