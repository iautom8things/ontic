---
id: ontic.decision.temporary_machine_copies
status: accepted
date: 2027-01-01
affects:
  - ontic.runtime.session
  - ontic.web.threads
  - ontic.visibility
  - ontic.domains
---

# A temporary machine gets a full copy of its conversations on a machine that stays; every other machine keeps pointers

Nothing in this decision is built yet. The specs describe what runs today. Each step changes them when it lands.

## Context

ontic.decision.pointers_not_copies keeps a pointer to each conversation and leaves the text in the harness's own storage. When that storage goes, Ontic keeps the record and loses the text. That is fine on a machine that stays.

A rented or short-lived machine is deleted on purpose, and its harness storage goes with it. Every pointer to it then points at nothing.

## Decision

This record amends ontic.decision.pointers_not_copies for temporary machines alone. The rest of that record stays in force.

- **It rests since 2027-01-01.** It was open whether the end of a machine belongs in Ontic at all, and the pages showed more than that question deserved. The code stays, switched off (ontic.platform.temporary_machines_rest). What follows counts once it is on.
- **Who is copied.** Only a machine its owner marks as temporary. Machines that stay keep pointers and copy nothing to each other.
- **Who keeps the copy.** A linked machine that stays and that its owner opted in. It takes only the domains its link allows. A domain no such machine covers counts as not copied.
- **What is copied.** The files as the harness wrote them, byte for byte, save for the one database below:
  - Claude: the session file, its subagent files and the tool results it saved beside it.
  - Codex: the rollout file.
  - Antigravity: `transcript_full.jsonl` while it works. Its conversation database is copied once, when the machine is prepared for its end, as a clean copy made with SQLite's own backup.
  - Grok: `updates.jsonl`.
  - The thread's attachments and the local artifacts it made, up to 32 MiB each. Ontic names every larger file as not copied.
- **What is not copied as a whole.** The folders of threads, helpers and projects, where agents keep files of their own. The check before the machine ends names each such folder that holds files, with its size, so nothing in them is lost without a word.
- **Where it lives.** In files under Ontic's state folder on the machine that stays. The database still holds no message bodies and no tool traces. It holds the records of the copy and those of the temporary machine: threads with their titles and descriptions, sessions and the summaries kept of them, turns, decided holds, workers, swarms with their posts, and the names of artifacts. A title can be the start of the first message. The transcript with all of it goes to the same machine, under the same domains.
- **When a file counts as copied.** The keeping machine has checked its sha256, flushed it to disk and written a receipt. A file that grew since its receipt is not copied yet.
- **What may be deleted after the copy.** Nothing by itself. Ontic never deletes, trims or rewrites a transcript on the temporary machine, with a receipt or without one. It never drops a copy to make room either. When the keeping machine runs low on disk, copying pauses and the owner is told. The copy may be stored compressed, since that gives back the same bytes.
- **Who ends the machine.** The owner. Ontic says whether everything is copied and names what would be lost. It never destroys the machine.

## Decided against

- **Copies between all machines.** Each conversation would take space everywhere, and the text, with any secret in it, would spread for no gain.
- **Object storage or a network drive.** It adds an account, a key and a second place to protect. The link between the machines exists already.
- **Copying Antigravity's database all the time.** Antigravity changes it in place, so each change would mean a new copy. The transcript file has the steps Ontic shows, and one copy of the database at the end is enough for the resume.

## Consequences

- After the temporary machine is gone, the copy is the only one. It needs the same care as harness storage and the keeping machine's own backup.
- Transcripts are copied unredacted (ontic.decision.raw_transcripts), so a secret in one is now on two machines.
- Claude goes on from the copied session file. Codex does too, on the account that made the conversation when its reasoning is sealed. Antigravity and Grok start a new conversation from a summary, as when a thread moves today. The copied database is there so that Antigravity can resume by itself. Nobody has tried that resume yet.
- A temporary machine that dies before it was prepared leaves no copy of Antigravity's database, only the transcripts copied so far.
- Code is not part of the copy. Work that was never pushed is lost with the machine, so the check before it ends has to name it.
