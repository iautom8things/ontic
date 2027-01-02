# Backfill: frozen archive, extraction and the ordered merge

The backfill turns triage's history into facts once, before the handover.
The owner AirDrops triage-chief's transcript from annex and imports it from
~/Downloads on the Handover tab. `Ontic.Archive.import/2` copies the files
under `Ontic.Paths`, records each file's sha256 and size, sets mode 0444 and
freezes each copy through `Ontic.Archive.Freeze`. `Ontic.Backfill.Reader`
streams the archive's own files and hands records over as stored
(ontic.decision.raw_transcripts). The chunker groups the records by a token
budget, and extractor sessions read each chunk and write fact candidates.
A deterministic merge turns the candidates from the archive, Slack, Jira, bw,
artifacts and uploads into facts, per subject and predicate in world-time
order. One digest tells the owner what the run did. Afterwards the sources stay
current: a scheduled refresh and their own ask add new rows, and no timer starts
an extraction.

## Intent

The spec asks that each fact appear once with all its sources after the
backfill, and that a fact a later source replaced show as replaced. Extractors
that assert facts directly break both: chunks finish out of world-time order,
so an older value arriving late would open a conflict, and reworded values
would land twice (04a T9, 04e H5). So extractors only propose, and one merge
commits in time order and upserts, which makes a re-run add nothing. Chunks are
sized by what the extractor reads, because eight turns of a 54-day session can
overflow a tool result (04a T10). File import replaces the SSH fetch, which may
not work under launchd (04c D11). Chunk status is the idempotence key, so a
retried chunk never doubles the counts (04b T14), and a quota pauses the run
with one pending item instead of one per chunk (04a T27). Consolidate runs once
and only proposes, archive reads stay on one archive, and refresh only adds
sources rows, never an extraction, so week one builds neither the Later consolidation pass, a log aggregator
nor watching (04c boundaries 2 and 4).

A project with no handover backfills from the Claude sessions of its repo
instead (ontic.repo_backfill): sessions are collected from every machine
over the authenticated peer channel (ontic.decision.archive_peer_fetch),
appended to the project's one archive and chunked one session file at a
time, and the run needs no eval questions. Claude keys a session by the
directory it started in, so a session started outside the repo is not
collected even if it later worked there.

Stage B3a builds the import and `Ontic.Archive.Freeze`. Stage E1 builds the
chunker, the archive and sources tools, the backfill jobs, the merge, the
digest and the duplicate audit. E2 renders the Handover rows and the digest.
The ontology rules the merge relies on live in ontic.ontology. The profile
rule for Jira source reads and refreshes lives in ontic.domains. The
scoped-read and canary rules live in ontic.visibility.

```spec-meta
id: ontic.backfill
kind: workflow
status: draft
summary: "Archive.import copies triage-chief's files with sha256 and size, sets 0444 and applies the configured protection through Archive.Freeze, and refuses a re-import of the same sha; there is no SSH path, and the reader streams the archive's files as stored. The chunker groups records by a token budget over what the extractor reads, skips compaction summaries and locates by record uuid; backfill_chunks keep no text. Extractor sessions write fact_candidates, never facts. The merge runs per (subject, predicate) in world-time order: equal values fold, an older value arriving late lands as replaced, conflicts open only for disagreements at the same time, and writes upsert. Chunk status is the idempotence key, Consolidate runs once and only proposes node merges, and a quota retries the chunk and raises one pending item per run. Backfill.start refuses until 10 questions are saved and the source list is approved. The digest lists counts per source, replacements, conflicts, near-duplicate pairs (trigram 0.8 or more) as proposed merges and chunk coverage; the audit finds zero exact duplicates and zero predicates outside approved link kinds. Refresh adds sources rows, Slack thread replies included, on a quiet schedule and when they ask, from marks in the unaudited source_marks table; no timer starts an extraction."
surface:
  - lib/ontic/archive.ex
  - lib/ontic/archive/freeze.ex
  - lib/ontic/backfill.ex
  - lib/ontic/sources.ex
  - lib/ontic/tools/archive.ex
  - lib/ontic/tools/sources.ex
  - lib/ontic/jobs/source_refresh.ex
decisions:
  - ontic.decision.postgres
  - ontic.decision.ledger_transact
  - ontic.decision.facts_with_sources
  - ontic.decision.one_launch_path
  - ontic.decision.extractors_propose
  - ontic.decision.pointers_not_copies
  - ontic.decision.domain_rule
  - ontic.decision.fact_confirmation
  - ontic.decision.test_tiers
  - ontic.decision.friction_floor
  - ontic.decision.raw_transcripts
  - ontic.decision.continuous_source_refresh
```

```spec-requirements
- id: ontic.backfill.archive_import_frozen
  priority: must
  statement: "`Ontic.Archive.import/2` takes one or more local .jsonl files for a project and records them as one archive. It copies each file under the project's archive root from `Ontic.Paths`, keeping its logical .jsonl name in the row and on macOS also on disk (Linux stores by SHA-256 and checks the digest on every read), records each file's name, sha256 and byte size, sets mode 0444 on each copy and freezes it through the configured `Ontic.Archive.Freeze` before it returns `{:ok, archive}`. When a copy, a freeze or the archive record fails, the import thaws and removes its copies, returns an error and records no archive row. Once the archive record commits, its copies stay. Two picked files with one name are refused before any copy. It checks each picked file through `Ontic.Ops.Disk`, since Downloads is a folder macOS can hold, then reads it once in 64 KiB pieces, hashing it and writing the copy from the same bytes; a check or read that fails or stalls refuses the import and removes what it copied, naming the file and why (ontic.platform.stalled_read_shown). The files it read from stay unchanged. `Ontic.Archive.import/3` takes the Freeze impl as an option, `Ontic.Archive.for_project/1` reads a project's latest archive with its files, and `Ontic.Archive.message/1` words each error for the Archive row in plain words, never an Elixir term or a hash (a repeat reads 'You imported a file with the same content on <date>. Nothing changed.', and an append while a backfill pass runs 'A backfill pass is running. Import more sessions once it finishes.'), with a date in homebox's time zone from `Ontic.Ops.LocalZone`, as the project page's dates read. The importer holds the project's archive lock from staging until ledger commit or cleanup and checks the logical name inside the recording transaction. On macOS, freeze and thaw use fchflags on an open regular file after its device and inode match the expected copy. Set permissions on the open descriptor before publishing a copy. Placement and cleanup move the entry to a private directory and verify the claimed inode before linking or deleting it."
- id: ontic.backfill.archive_reimport_refused
  priority: must
  statement: "An import that includes a file whose sha256 matches a file already in any archive is refused. It copies no file and records nothing, and the error names that file. This holds when the same bytes arrive under a different file name. A repo backfill's import job checks each session's sha256 first and skips one an archive already holds, naming the project that holds it (ontic.repo_backfill.import_job)."
- id: ontic.backfill.archive_local_only
  priority: must
  statement: "The archive has one way in: `Archive.import/3` reading files already on the machine. It refuses a path that is not an absolute path to an existing regular file, such as 'annex:~/.claude/projects/triage/s1.jsonl', and starts no process for it. A handover archive comes only from Downloads. A repo backfill's sessions from another machine reach this one over the authenticated peer channel into a staging file first (ontic.decision.archive_peer_fetch), and the import reads that local file. No code in `Ontic.Archive`, `Ontic.Backfill` or `Ontic.Sources` spawns ssh, scp or rsync."
- id: ontic.backfill.archive_tools_one_archive
  priority: must
  statement: "Resolve the session project through its current read scope before opening the archive. Source refreshes and proposals apply the same check even when the project argument is absent. `archive.search` and `archive.read_chunk` read only the files of the calling session's project archive, which `Ontic.Backfill.Reader` opens and streams itself, and keep no index across archives or sessions. A session whose project's backfill has not started gets an error, never another project's chunks. A chunk whose items name their archive file (`file_id`) reads that one file. `archive.search` returns at most its configured cap of matches and says how many more it left out. `archive.read_chunk` returns chunk n's records in record order, one page at a time with a cursor, each page within the page token budget, and paging to the end returns every record of the chunk exactly once."
- id: ontic.backfill.chunks_by_token_budget
  priority: must
  statement: "The chunker builds chunks from the records `Ontic.Backfill.Reader` streams from the archive's files. It measures each record as the extractor will read it: user and assistant text in full, a tool call as its name and a short argument summary, a tool result cut to the configured excerpt bound. It skips compaction-summary records. Chunks hold consecutive records of one archive file, read file by file in name order, every record that is not a compaction summary falls in exactly one chunk, and no chunk measures more than the token budget unless it holds a single record. Each `backfill_chunks` row records its chunk's measured token count."
- id: ontic.backfill.locators_by_record_uuid
  priority: must
  statement: "An `archive_turn` source's locator and a chunk's record range name records by the archive id and each record's own uuid, never by a line number or a position in a read. A locator still resolves to the same record when a later read holds fewer records before it."
- id: ontic.backfill.chunks_keep_no_text
  priority: must
  statement: "A `backfill_chunks` row keeps the archive id, the first and last record uuid, the token count, the status and the attempt count, and no text from any record. A Slack chunk item keeps its id, time, locator and author account id, and no message text. No `backfill_chunks` or `backfill_runs` row holds a string taken from a record's content."
- id: ontic.backfill.extractors_write_candidates
  priority: must
  statement: "Every extractor session the backfill starts goes through `Runtime.start_session/2` from the Backfill extractor definition, on the runtime `Backfill.extractor_runtime/1` picks for the chunk's project: Claude with the work profile for a work project, the project's default runtime on a personal profile for a personal one (ontic.repo_backfill.domain_runtime). An extractor writes `fact_candidates` rows (subject text, predicate, value, source, observed_at and the chunk or source job that produced it) and never writes a fact, a fact source or a node. Facts from a backfill run come only from the merge, under changes whose actor kind is backfill."
- id: ontic.backfill.merge_world_time_order
  priority: must
  statement: "The merge commits candidates per (subject, predicate) in world-time order. Before changing validity dates or citing sources, it takes the same fact lock as an assertion, regardless of UUID casing. A candidate without a valid_from of its own takes its source's observed_at. For a single-valued predicate whose values sit at distinct times, every value except the latest lands replaced, with valid_to set to the valid_from of the value after it and end_reason superseded, and the latest stays current. A value that comes back after another value is an episode of its own: Zuri Yale, then Ana Diaz, then Zuri Yale again reads three facts, and the last Zuri Yale stands. A value folds into a fact holding it only when no other value starts strictly between the value's time and that fact's start, and when a later value lands inside an earlier fact's episode, the candidates that fact took from after the later value's start are placed again as their own episode (the first fact keeps citing their sources, since a citation is never deleted). The facts, statuses and validity ranges it commits for a (subject, predicate) are the same whatever order the candidates arrived in and however many merge passes ran over them. A fact that replaced one the owner confirmed or corrected, marked changed by an agent, keeps its start when an earlier equal value folds into it, and when ordering by world time ends such a fact, its agent_changed item settles in the same change."
- id: ontic.backfill.merge_skips_retracted
  priority: must
  statement: "The merge writes no fact holding a value the owner retracted on that subject and predicate (ontic.ontology.req.retraction_memory) unless a candidate's source was observed after the retraction: such candidates are skipped with a note that says they retracted the value."
- id: ontic.backfill.merge_skips_put_away
  priority: must
  statement: "The merge writes no fact on a subject and predicate that has a fact put away (ontic.ontology.req.put_away_stays_away), whatever its value and however new its source: such candidates are skipped with a note that says so."
- id: ontic.backfill.merge_folds_equal_values
  priority: must
  statement: "Candidates for one subject and predicate whose values are equal after normalizing at least case and runs of whitespace, and that sit in one episode of a single-valued slot (no other value starts strictly between them), fold into one fact that cites every source of every folded candidate. Values the extractor declared equivalent fold the same way, and the digest lists each equivalence the merge applied. Values that differ after both steps never fold."
- id: ontic.backfill.merge_conflicts_same_time_only
  priority: must
  statement: "The merge opens a conflict only when two different values for a single-valued predicate of one subject share a valid_from. It then opens exactly one conflict naming both facts and one conflict pending item. Different values at different times never open a conflict, and values of a predicate whose link kind has cardinality many stay current side by side. The merge never replaces a many-valued fact, so a many-valued value that only a replaced fact holds lands as a new current fact beside the rest."
- id: ontic.backfill.merge_upserts
  priority: must
  statement: "The merge upserts sources by kind and locator and current facts by their unique key, through `Ontic.Ledger.transact/3` under the run's `{:backfill, run_id}` actor. Running the merge again over candidates it already committed adds no fact, source or fact source row and opens no conflict, and two merge passes committing candidates that cite the same source at once both succeed and leave one sources row. A write whose secret screen is cut short twice skips no candidate: the pass stops with them pending, and the merge job runs again. A value later than every standing value of a single-valued predicate replaces all of them in one change, so a screen cut short on that write leaves each of them standing as it was."
- id: ontic.backfill.chunk_status_idempotence
  priority: must
  statement: "A chunk's status decides whether it runs. An ArchiveChunk job for a chunk marked done finishes without starting a session or writing a candidate, and a job for a chunk marked failed leaves it failed, for Retry. A retried chunk's live candidates are exactly those its last attempt wrote, so a chunk that ran twice contributes no fact and no source that one clean run would not. `Backfill.retry/1` puts a failed chunk back to pending and enqueues its job again, and refuses with `{:error, :starting}` while the chunk's run is starting a new pass (ontic.repo_backfill.incremental), so a stale Retry never overwrites that start."
- id: ontic.backfill.interrupted_chunk_runs_once
  priority: must
  statement: "The backfill queue runs at most 4 jobs at once, each source chunk job (Slack, Jira, bw, artifacts) at Oban priority 1 ahead of each archive chunk job at priority 2, so a project with a few sources never waits behind another project's long archive. When the node stops mid-chunk, `Runtime.Recovery` ends the interrupted extractor session as host_restarted without resuming it at the next boot, and then (`Ontic.Backfill.Reconcile.boot/1`) makes every backfill-queue job the stopped node left executing available again at once, with the interrupted attempt given back, so exactly one new extractor session runs that chunk and a restart costs it neither a wait nor an attempt. A job this node started since boot is left executing. Oban's Lifeline, configured with a rescue_after longer than the extractor turn timeout, stays as the backstop and rescues a job left executing past it. Lifeline goes by the job's age alone, and a chunk whose items fill many pages takes one turn per page, so a healthy chunk can outlast rescue_after: while an earlier attempt still reads the chunk, the rescued attempt starts no session, leaves the chunk linked to the first session, and snoozes, so the chunk keeps an incomplete job."
- id: ontic.backfill.chunk_without_job_fails
  priority: must
  statement: "A chunk never stays pending, running or waiting without an available, scheduled, executing or retryable job. `Ontic.Backfill.Reconcile.sweep/0` marks each such chunk failed with a plain reason, so the Handover tab lists it with Retry: 'Interrupted by <n> restarts.' when Lifeline discarded its job, 'Its job gave up after <n> tries.' when its job failed on its last attempt, 'Its job was cancelled.', and 'Its job stopped before the chunk finished.' when no job row is left. When that leaves no chunk of the run open, it enqueues the run's Merge. The sweep runs at every boot after the requeue, which also catches chunks whose job Oban has already pruned, and whenever Oban discards or cancels a backfill job, Lifeline's discards included. A chunk with a live or queued job is left alone, and a chunk it failed takes Retry like any other."
- id: ontic.backfill.stopped_merge_retries
  priority: must
  statement: "A merge pass holds its lock for as long as it runs, with no time limit. When the run reads merging and neither its Merge nor its Consolidate has an available, scheduled, executing or retryable job, `Backfill.status/1` answers `merge_stopped: true`, and the Backfill row reads 'Ontic stopped before it added every fact. Retry picks up where it stopped.' with Retry. `Backfill.retry_merge/1` enqueues the Merge, which reads only what is still pending. Any other run answers `{:error, :not_stopped}` and enqueues nothing. Nothing retries a stopped merge on its own."
- id: ontic.backfill.consolidate_once_proposes
  priority: must
  statement: "Consolidate runs once per backfill run, after the merge, and on no schedule: no Oban cron entry names it. It lists proposed node merges, pairs of same-kind nodes on the near-match review list, in the digest and changes no node and no fact. Enqueuing it again for a run where it finished does nothing."
- id: ontic.backfill.quota_retries_one_item
  priority: must
  statement: "Before the first extractor job, the run's start job (`Backfill.begin/1`) reads `agent-usage --headroom` for the extractor's profile for the project (Claude work for a work project), and with no headroom no extractor session starts before the reported reset. A chunk whose extractor turn ends on a quota goes back to waiting and runs again on its own after the reset, with no tap from the owner. However many chunks hit the quota, the run has at most one open pending item about it, naming the reset as a local clock time (`Backfill.clock/1`), and its extractor sessions raise no quota_turn item of their own."
- id: ontic.backfill.start_requires_questions_and_sources
  priority: must
  statement: "On a handover project, `Backfill.start/1` refuses, creates no run and enqueues no job until the project has at least 10 saved eval questions and an approved source list, and the refusal names each missing step, in the words `Backfill.message/1` gives it. A project with no handover needs no questions and starts once it holds an imported archive or an approved source list (ontic.repo_backfill.start_without_questions); until then `Backfill.message(:inputs)` reads 'Import sessions or add a source, so the backfill has something to read.' Once both hold it creates one run. When no `backfill-extractor` agent is configured, `Backfill.missing/1` also includes `:extractor` (read through `Backfill.message(:extractor)`) so `Backfill.start/1` refuses cleanly instead of crashing. These steps are advice for the owner: Start backfill and Retry call `Backfill.start/2` with `now: true`, which no missing step holds, make the extractor on the project's Claude profile where there is none, and answer `{:error, :no_claude}` only when the project has no Claude profile. A second call while that run exists creates no second run and enqueues nothing, unless the run's start failed or stalled (ontic.backfill.start_runs_as_job)."
- id: ontic.backfill.start_runs_as_job
  priority: must
  statement: "`Backfill.start/1` reads no archive and returns at once: in one change it inserts the run as starting and enqueues one `Ontic.Jobs.Backfill.Start` job, unique per run. The start job (`Backfill.begin/1`) reads the archive's files through `Ontic.Backfill.Reader`, then in one change inserts the chunks, enqueues their jobs and moves the run to running or waiting. Performed again for a run that has moved on, as an Oban retry or a Lifeline rescue after the node stopped mid-read does, it inserts no chunk and enqueues no job. A read that fails, such as a file gone from the archive dir, leaves the run start_failed with a reason that names the file and holds no record text, and `Backfill.start/1` called again enqueues the start job again from a fresh started_at. So does a call once a starting run has read for longer than the read limit (`read_timeout` in `Backfill.limits/0`, 2 minutes) plus a minute, since it stopped with no answer; a 250 MB archive reads in seconds."
- id: ontic.backfill.source_list_approved_by_owner
  priority: must
  statement: "`sources.propose_list` (`Sources.propose_list/3`) writes one Proposed sources `handover_step` pending item that lists Slack channels, one Jira filter, bw boards and artifact locations, each with the reason it was picked. Only the owner can approve it. An agent approval changes nothing and returns an error. Owner approval (`Sources.approve_list/2`) records the approved list, marks the project's older approved list replaced in the same change under a `source_list:<project id>` lock, so a project holds at most one approved list, and settles the item, and the run's source jobs read exactly that list (`Sources.approved_list/1`). A list can be proposed at any time, also while a pass runs, which keeps the list it started with, and may drop a source the run read (ontic.repo_backfill.incremental). A proposal whose secret screen is cut short twice writes no list and no item and returns an error saying to try again. A work profile's proposal cannot probe a personal board or list a personal path in a refusal. A bw source must name a bw board (`Ontic.Bw.board?/1`): a proposal naming a folder with no git repository, or a repository with no beadwork branch, writes no list and no item and returns an error that names the path and the configured boards, so the agent proposes again."
- id: ontic.backfill.digest_contents
  priority: must
  statement: "When a run's jobs and Consolidate finish, the run writes exactly one digest pending item. It holds fact counts per source, the replaced facts, the conflicts opened, each near-duplicate pair and each proposed node merge as a proposed merge, the equivalences the merge applied, into values and into the names of the nodes facts link to alike, the candidates the merge skipped counted by the note it left, the number of secrets left out or redacted (every archive candidate the screen refused and every other candidate it redacted) and chunk coverage as chunks done of chunks total with their token counts. A chunk that did not finish counts against coverage. A proposed node merge is a same-kind pair on the near-match review list where either node is one the run wrote facts about or belongs to the run's project, whatever the other node's project, and both nodes are ones a session of the run's domain can read; a pair across domains is never proposed. `Backfill.digest/1` rebuilds the same contents for a run."
- id: ontic.backfill.merge_stays_in_domain
  priority: must
  statement: "The merge resolves every subject and object node within the run's domain: a node it finds by kind and name must be one a session of the run's domain can read (`Ontic.Ontology.get/2` with that session view). When the name matches a node outside it, a personal node for a work run, the merge writes no fact and no source for those candidates, marks them skipped with a note naming the node and the domain, and the digest counts them. The change that marks them skipped quotes no note in its reason, since a work session reads a change about no fact by its reason. It never moves or merges a node across domains."
- id: ontic.backfill.candidate_text_stays_live
  priority: must
  statement: "A candidate's excerpt, value and declared equivalents live only in its `fact_candidates` row (ontic.decision.pointers_not_copies). When the merge marks a candidate merged or skipped, the change_rows row for that update records the old status and leaves those three columns out, as holds.payload is left out."
- id: ontic.backfill.chunk_items_stay_live
  priority: must
  statement: "A chunk's list of items lives only in its `backfill_chunks` row. The change_rows row of an update records the chunk's other old values, its status among them, and leaves that column out, as holds.payload is left out."
- id: ontic.backfill.digest_settles_only_itself
  priority: must
  statement: "Facts the backfill commits are unreviewed. A Thumbs up on the digest settles the digest item and leaves every fact it lists unreviewed."
- id: ontic.backfill.duplicate_audit
  priority: must
  statement: "The duplicate audit (`Backfill.audit/1`) returns three results for a project: exact duplicates (current facts sharing subject, predicate and normalized object), facts whose predicate is not an approved link kind, and near-duplicate pairs (current facts with one subject and predicate whose value_text trigram similarity is 0.8 or more). After a run, the first two are zero and every near-duplicate pair appears in the digest as a proposed merge. A pair below 0.8 is not listed."
- id: ontic.backfill.refresh_on_ask_only
  priority: must
  statement: "No timer starts a backfill extraction: no Oban cron entry, timer, listener or scheduled refresh starts a backfill job, an extractor session or a fact candidate, and a refresh opens no pending item. `sources.refresh` refreshes a project's approved sources when a session calls it, starting from each source's high-water mark, keyed by `Sources.mark_key/1` and read through `Sources.marks/1`: the rows of the unaudited `source_marks` table over the marks `projects.refresh_marks` held before, which nothing writes now. It adds only what is newer than the mark, advances the mark and reports what it added, and a second call with nothing new adds nothing. A work profile or the default work profile on a profileless host can refresh Jira under `ontic.domains.req.jira_work_only`. When Jira access fails the profile check, starter installs ask for an authorized work profile. Home and Work keep the named profile guidance for reads and refreshes. When a work profile refreshes, personal boards are refused without reading them or reporting their paths. A refresh whose secret screen is cut short twice adds nothing, moves no mark and returns an error saying to try again."
- id: ontic.backfill.refresh_scheduled
  priority: must
  statement: "`Ontic.Jobs.SourceRefresh`, one self-scheduling Oban job on the `sources_refresh` queue with no cron entry, refreshes the approved Slack, bw and artifact sources of every project with an approved list every 20 minutes and only adds sources rows: it starts no extraction and opens no pending item. A migration queues the first run, so lists approved before the job existed are refreshed, and approving a source list or a `sources.refresh` call starts the chain again if it stopped. At most one run waits at a time, whatever its backoff, and each run queues the next before it reads any source, so a run that raises, exits or dies with its node still leaves the next one waiting. It reads bw in the project's own domain (`{:agent, domain}`), never all boards, so a work project's list never reads a personal board. Jira needs a session's profile, so this job never refreshes Jira and leaves it to `sources.refresh`. A Slack read with a mark asks mcpd for only the days back to the mark (its `oldest`) and stops paging at the first page that reaches the mark. A thread parent under 14 days old whose reply count (mcpd's '↗N replies' mark) differs from the count its mark recorded has its replies newer than its mark added, each located by channel, ts and thread_ts, and so does a thread with a mark under 14 days old whose parent the read did not reach, at most 50 threads per channel per refresh: first those with replies not read yet (a changed reply count or a starting mark), then the rest, newest parent first within each. Marks for channels and threads live in `source_marks`, one row per project and key, and moving one writes no change row. When Slack refuses for its rate limit, the remaining Slack sources wait, nothing moves their marks, and the next run waits twice as long, up to 8 times the cadence, until a run Slack lets through. Each author a refresh sees is observed once per refresh (ontic.people.req.observed_once_per_refresh)."
- id: ontic.backfill.slack_thread_replies
  priority: must
  statement: "mcpd says how many messages a page has. When more headers than that show, a message holds text that looks like one, and mcpd's short rows say which messages are real and who wrote them. A mark later than now counts as none. Refresh and the backfill's Slack chunks read a channel through one call, `Sources.slack_entries/4`: the messages newer than the channel mark and the new replies of the threads worth a read under ontic.backfill.refresh_scheduled's rules, each reply located by channel, ts and thread_ts. The channel mark moves by top-level messages only, so a reply newer than every message never moves it past a message not read yet, and each thread keeps its own mark and reply count. A Slack chunk starts from the newest top-level message and each thread's newest reply and reply count that the run's earlier done chunks of that channel read, so it follows a thread whose parent it no longer sees. A done chunk moves the project's channel mark by its top-level messages and each thread it read by that thread's newest reply and the replies the run read, keeping a newer mark a refresh wrote. When Slack refuses for its rate limit part way through the threads, the replies read so far stay and a thread not read keeps its mark. On every read, every recent thread seen for the first time and not read, past the 50 thread cap or kept back by the rate limit, gets the mark of its parent with no replies read, which a Slack chunk and refresh write to the project with `Sources.start_marks!/2` only where the project holds no mark for that thread, so a concurrent read's newer mark is never taken back. The next read follows those threads after the channel mark has moved past their parents, and reads them ahead of threads it already read, so a thread past the cap is not starved by the 50 newest. The extractor prompt shows each reply with the id of the message that started its thread."
- id: ontic.backfill.slack_sources_titled
  priority: must
  statement: "A Slack source that refresh or the merge writes takes its title from its channel's entry on the approved source list (`Sources.slack_title/1`): the entry's name, with # in front of a channel name written without one, and no title when the name holds a Slack id. Refresh titles the rows it adds. The merge finds the entry by the channel the candidate's locator names, which is the entry's id or name its chunk read, and titles the sources row it writes for a new fact and for a fold alike. A one-time migration titles each existing untitled Slack source from the approved lists, matching the locator's channel on an entry's id, then on its name, the source's own project first; a source no entry matches keeps no title, and its down clears only the titles it wrote."
- id: ontic.backfill.sources_read_live
  priority: must
  statement: "`sources.read` fetches a Slack, Jira, bw or upload source's text live when called and returns it without storing it: the call inserts no row and commits no change, except that a read naming a sources row counts toward its gone mark: a definite not-found read with the source's own domain goes to `Ontic.Ontology.source_gone/4`, and a successful read of a source with a mark clears it. A work profile or the default work profile on a profileless host can read Jira under `ontic.domains.req.jira_work_only`."
- id: ontic.backfill.sources_search_live
  priority: must
  statement: "`sources.search` (`Sources.search/3`) searches the Slack channels on a project's approved source list live, through mcpd's `slack_search_messages`, and inserts no row and commits no change. The project is read in the session's scope, so a work session cannot name a personal project. A proposed list is not enough. Each listed channel with an id is one search whose channel filter is written `<#ID>`, since Slack answers a bare id with no results and no error. The filter only narrows the search: a match counts only when the channel id in its permalink is the channel searched, and `in:` terms in the query are dropped. An answer that holds messages none of which count fails that channel rather than read as no match. Slack also answers no results and no error for an id it does not know, so a channel with no match is read once through `slack_conversations_history`, and an error there fails that channel. Each match carries its channel, ts, the thread_ts its permalink names, its author, link and the first 160 characters of its message, marked cut when there is more. One call returns 20 matches a channel and 40 in all, the channels taken in turn, over 10 channels at most; a longer list needs `channel`. A channel that could not be searched is named with why, ahead of the count. A rate limit stops the channels after it and keeps what was found."
- id: ontic.backfill.kind_definitions_in_prompt
  priority: must
  statement: "The extractor prompt lists approved kinds in key order with their definitions, or the approved label when a kind has no definition. Starter prompts and candidate tools use generic examples. Home and Work keep their familiar examples. It explains that pane names mark sessions and that an @ followed by a Slack id names an account. It asks for a person only when the text gives their name. The inbox stamps the prompt \"[Ontic: backfill extractor]\"."
- id: ontic.backfill.decision_records_extracted
  priority: must
  statement: "The extractor prompt asks for decided_by, because and supersedes on a decision only when the text states them, and says to leave out the rest and never guess. When a message carries a marker that an agent sent it for a person, the extractor passes sent_by_agent, and a fact the merge writes from it carries a note qualifier saying so. The flag is information only: the candidate folds, replaces or conflicts like any other, and a fact that already stands keeps its own qualifiers."
- id: ontic.backfill.merge_skips_refused_links
  priority: must
  statement: "The merge writes no fact the link kind's rules refuse (ontic.ontology.req.typed_values and links_never_loop): a value that does not fit its type, a link from a node to itself, or a link that would close a loop. Those candidates skip with a note that names the rule, and the rest of the run goes on."
- id: ontic.backfill.merge_checks_link_kinds
  priority: must
  statement: "Before it writes nodes, the merge checks each candidate against the approved link kind. A subject-kind violation skips the entire group. Object-kind violations skip those candidates by kind and the group continues with any valid candidates. The digest counts the skips by link kind, side and attempted kind."
- id: ontic.backfill.extractor_sees_standing_values
  priority: must
  statement: "`candidates.standing` reads a subject and predicate only for the calling session's running chunk and writes nothing. It reads the subject's current and conflicted facts in the chunk project's agent domain and includes distinct pending values for that slot from every chunk of the same run, including the caller's chunk. A subject with no node yet has no standing facts and still returns the run's proposed values. Proposed values already standing are omitted. Each list has at most 20 entries, newest first. An unreadable subject, unknown predicate or empty slot gives empty lists. Both archive and source prompts ask the extractor to read single-valued slots before proposing and to name equivalent wordings in equivalent_to. A status is a short state. Its details go in separately cited note facts on the same subject."
```

```spec-scenarios
- id: ontic.backfill.scn.standing_paraphrase_folds
  covers:
    - ontic.backfill.extractor_sees_standing_values
  given:
    - "an earlier run left a standing status 'Idle since 2026-09-09 22:26 UTC' on Support triage"
  when:
    - "an extractor in a new run reads that value with candidates.standing and proposes 'Idle since Sep 9, about 1,700 suggestions' with the standing value in equivalent_to"
    - "the new run merges"
  then:
    - "the candidate folds into the standing status as a second source and opens no conflict"
- id: ontic.backfill.scn.import_two_files_frozen
  covers:
    - ontic.backfill.archive_import_frozen
  given:
    - "a tmp home whose Downloads holds s1.jsonl (3,145,728 bytes) and s1-resumed.jsonl (1,048,576 bytes), and the test Freeze impl, which records each path it freezes and clears every flag on exit"
  when:
    - "Archive.import/2 runs for project triage with both absolute paths"
  then:
    - "it returns {:ok, archive}, and the archive records both file names with sizes 3,145,728 and 1,048,576 and sha256 digests that match the bytes"
    - "the triage archive root holds s1.jsonl and s1-resumed.jsonl, each with mode 0444"
    - "the test Freeze recorded both copied paths, and both files in Downloads are unchanged"
- id: ontic.backfill.scn.freeze_failure_records_nothing
  covers:
    - ontic.backfill.archive_import_frozen
  given:
    - "a Freeze impl that returns {:error, :eperm} for every path"
  when:
    - "Archive.import/2 runs for triage with s1.jsonl"
  then:
    - "it returns an error naming the freeze"
    - "no archive row exists for triage"
- id: ontic.backfill.scn.host_freeze_blocks_writes
  covers:
    - ontic.backfill.archive_import_frozen
  given:
    - "homebox with the real Freeze, the archive root in a tmp dir and a synthetic 24-record s1.jsonl"
  when:
    - "Archive.import/2 imports s1.jsonl and the test then opens the copy for append"
  then:
    - "ls -lO shows the copy with mode r--r--r-- and the uchg flag"
    - "the append fails with a permission error"
- id: ontic.backfill.scn.same_bytes_new_name_refused
  covers:
    - ontic.backfill.archive_reimport_refused
  given:
    - "triage's archive already holds s1.jsonl"
  when:
    - "Archive.import/2 runs with s1-copy.jsonl, whose bytes equal s1.jsonl, and a new file s2.jsonl"
  then:
    - "it returns an error naming s1-copy.jsonl"
    - "neither file is copied and no archive row is added"
- id: ontic.backfill.scn.remote_path_refused
  covers:
    - ontic.backfill.archive_local_only
  given:
    - "fake ssh, scp and rsync on PATH that each record any run"
  when:
    - "Archive.import/2 runs for triage with 'annex:~/.claude/projects/triage/s1.jsonl', then with the relative path 'Downloads/s1.jsonl'"
  then:
    - "both calls return an error naming the path"
    - "the fakes recorded no run and no archive row exists"
- id: ontic.backfill.scn.no_remote_copy_in_source
  covers:
    - ontic.backfill.archive_local_only
  given:
    - "the production source of Ontic.Archive, Ontic.Backfill and Ontic.Sources"
  when:
    - "a source scan looks for System.cmd, Port and erlexec spawns"
  then:
    - "no spawn names ssh, scp or rsync"
- id: ontic.backfill.scn.read_chunk_pages
  covers:
    - ontic.backfill.archive_tools_one_archive
    - ontic.backfill.slack_thread_replies
  given:
    - "triage's 24-record archive in chunks 0 to 3, chunk 1 holding records 7 to 14 at 1,800 tokens, and a page budget of 1,000 tokens"
  when:
    - "an extractor session for triage calls archive.read_chunk for chunk 1 and follows each cursor to the end"
  then:
    - "it gets 2 pages, each within 1,000 tokens, which together hold records 7 to 14 in order with none repeated or missing"
- id: ontic.backfill.scn.search_capped_to_one_archive
  covers:
    - ontic.backfill.archive_tools_one_archive
  given:
    - "a search cap of 5, triage's archive with 12 records that mention 'poller', and another project's archive that also mentions 'poller'"
  when:
    - "a triage session calls archive.search for 'poller'"
  then:
    - "it returns 5 matches and says 7 more were left out"
    - "no match comes from the other project's archive"
- id: ontic.backfill.scn.budget_and_compaction_skip
  covers:
    - ontic.backfill.chunks_by_token_budget
  given:
    - "a synthetic 24-record archive in which record 9 is a compaction summary and record 14 is a tool result of 40,000 characters, a chunk budget of 1,000 tokens and a tool-result excerpt bound of 200 tokens"
  when:
    - "the chunker runs over the records Ontic.Backfill.Reader streams for it"
  then:
    - "record 9 is in no chunk and each of the other 23 records is in exactly one chunk"
    - "each chunk holds consecutive records, and every backfill_chunks token count is at most 1,000 unless its chunk holds one record"
    - "record 14 is measured at no more than 200 tokens"
- id: ontic.backfill.scn.locator_survives_skipped_record
  covers:
    - ontic.backfill.locators_by_record_uuid
  given:
    - "a fake extractor that writes a candidate citing record 7 of triage's archive, whose uuid is 4c1e9a02-77b3-4f0e-9d4b-0a8f5e2d6c11"
  when:
    - "the merge commits the candidate, and a later read of the archive holds no record 2"
  then:
    - "the fact's archive_turn source locator holds triage's archive id and 4c1e9a02-77b3-4f0e-9d4b-0a8f5e2d6c11 and no record index"
    - "resolving the locator against the later output returns record 7"
- id: ontic.backfill.scn.chunks_hold_no_text
  covers:
    - ontic.backfill.chunks_keep_no_text
  given:
    - "a synthetic archive whose record 5 reads 'Zuri moved the poller to 15 minutes CHUNK-TEXT-7731'"
  when:
    - "the chunker runs and a fake extractor finishes every chunk"
  then:
    - "no backfill_chunks or backfill_runs row contains CHUNK-TEXT-7731"
    - "each backfill_chunks row holds the archive id, the first and last record uuid, a token count, a status and an attempt count"
- id: ontic.backfill.scn.extractor_writes_candidates_only
  covers:
    - ontic.backfill.extractors_write_candidates
  given:
    - "triage's run started and a fake harness for the extractor that writes the candidate Support triage owner 'Zuri Yale' and then calls ontology.assert"
  when:
    - "the ArchiveChunk job for chunk 0 runs"
  then:
    - "the session was started through Runtime.start_session/2 from backfill-extractor on Claude work"
    - "fact_candidates gains one row and the ontology.assert call returns a not-granted error"
    - "facts, fact_sources and nodes gain no row until the merge runs, and the merge's change has actor kind backfill"
- id: ontic.backfill.scn.order_independent_merge
  covers:
    - ontic.backfill.merge_world_time_order
  given:
    - "candidates for Support triage poll_interval, a single-valued link kind, none with its own valid_from: 30 seconds observed 2026-10-22 in archive chunk 3, 60 seconds observed 2026-11-20 in archive chunk 40, and 90 seconds observed 2026-12-01 in Slack message C07TRIAGE 1796115600.000100"
  when:
    - "the merge runs once with the candidates in the arrival order chunk 40, Slack, chunk 3, and again on a fresh database with one merge pass after each candidate in time order"
  then:
    - "both runs commit the same three facts: 30 seconds replaced, valid from 2026-10-22 to 2026-11-20; 60 seconds replaced, valid from 2026-11-20 to 2026-12-01; and 90 seconds current from 2026-12-01"
    - "neither run opens a conflict"
- id: ontic.backfill.scn.pass_independent_reversion
  covers:
    - ontic.backfill.merge_world_time_order
    - ontic.backfill.merge_folds_equal_values
  given:
    - "candidates Support triage owner 'Zuri Yale' observed 2026-11-01, 'Ana Diaz' 2026-11-05, 'Zuri Yale' 2026-11-09 and 'Zuri Yale' 2026-10-28, each in its own archive chunk"
  when:
    - "one merge pass commits all four, and for each of the 24 arrival orders a fresh subject gets one merge pass after each candidate"
  then:
    - "every run commits the same three facts: 'Zuri Yale' replaced, valid from 2026-10-28 to 2026-11-05 and replaced by 'Ana Diaz', citing its two sources; 'Ana Diaz' replaced from 2026-11-05 to 2026-11-09; and 'Zuri Yale' current from 2026-11-09, citing the third"
    - "no run opens a conflict"
- id: ontic.backfill.scn.reversion_opens_episode
  covers:
    - ontic.backfill.merge_world_time_order
  given:
    - "candidates Case episode owner 'Zuri Yale' observed 2026-10-28, 'Ana Diaz' 2026-11-05 and 'Zuri Yale' 2026-11-09, each in its own archive chunk"
  when:
    - "for each of the 6 arrival orders, one merge pass commits all three for one fresh subject, and one merge pass after each candidate commits them for another"
  then:
    - "every subject reads 'Zuri Yale' from 2026-10-28 to 2026-11-05, 'Ana Diaz' from 2026-11-05 to 2026-11-09 and 'Zuri Yale' current from 2026-11-09, with no two values overlapping"
    - "no run opens a conflict"
- id: ontic.backfill.scn.pass_independent_same_time
  covers:
    - ontic.backfill.merge_world_time_order
    - ontic.backfill.merge_conflicts_same_time_only
  given:
    - "candidates Support triage owner 'Alice' and 'Carol' observed 2026-11-01, 'Bob' 2026-10-30 and 'Bob' 2026-10-28; and, for another subject, 'Zuri Yale' 2026-11-05, 'Ana Diaz' 2026-11-01 and 'Zuri Yale' 2026-11-01"
  when:
    - "one merge pass commits each set, and for each arrival order a fresh subject gets one merge pass after each candidate"
  then:
    - "every run of the first set commits 'Bob' replaced from 2026-10-28 to 2026-11-01 and replaced by a value that stands, and 'Alice' and 'Carol' in conflict from 2026-11-01"
    - "every run of the second set commits 'Ana Diaz' and 'Zuri Yale' in conflict from 2026-11-01"
    - "each subject ends with exactly one open conflict, naming its two standing values, and one open conflict item"
- id: ontic.backfill.scn.later_pass_node_equivalence
  covers:
    - ontic.backfill.merge_folds_equal_values
    - ontic.backfill.merge_world_time_order
  given:
    - "a merge pass that committed Support triage blocked_by 'Ana Diaz' (a person) observed 2026-11-20"
  when:
    - "a later pass merges Support triage blocked_by 'Ana D.' (a person) observed 2026-11-10, declared equivalent to 'Ana Diaz'"
  then:
    - "one blocked_by fact links to 'Ana Diaz', valid from 2026-11-10, citing both sources, and no person node 'Ana D.' exists"
    - "the digest lists 'Ana D.' folded into 'Ana Diaz'"
- id: ontic.backfill.scn.observed_at_fills_valid_from
  covers:
    - ontic.backfill.merge_world_time_order
  given:
    - "a candidate Support triage owner 'Zuri Yale' with no valid_from, from Slack message C07TRIAGE 1793714700.000200 observed 2026-11-03T14:05:00Z"
  when:
    - "the merge commits it"
  then:
    - "the fact's valid_from is 2026-11-03T14:05:00Z"
- id: ontic.backfill.scn.case_and_space_fold
  covers:
    - ontic.backfill.merge_folds_equal_values
  given:
    - "candidates Support triage owner 'Zuri Yale' from archive record 4c1e9a02-77b3-4f0e-9d4b-0a8f5e2d6c11 and 'zuri  york' from Slack message C07TRIAGE 1793714700.000200, both observed 2026-11-03T14:05:00Z"
  when:
    - "the merge commits them"
  then:
    - "one current fact holds the value and cites both sources"
    - "no conflict opens"
- id: ontic.backfill.scn.declared_equivalence_folds
  covers:
    - ontic.backfill.merge_folds_equal_values
  given:
    - "candidates Support triage depends_on 'SFDC poller' and 'Salesforce poller', which the extractor declared equivalent, and candidates Support triage blocked_on 'blocked on auth' and 'blocked on OAuth' with no declared equivalence, all observed 2026-11-20"
  when:
    - "the merge commits them and the digest is written"
  then:
    - "one depends_on fact cites both of its sources, and the digest lists the equivalence 'SFDC poller' and 'Salesforce poller'"
    - "'blocked on auth' and 'blocked on OAuth' remain two facts"
- id: ontic.backfill.scn.same_time_conflict
  covers:
    - ontic.backfill.merge_conflicts_same_time_only
  given:
    - "candidates Support triage poll_interval 30 seconds from archive chunk 12 and 45 seconds from Slack message C07TRIAGE 1795168800.000300, both observed 2026-11-20T10:00:00Z"
  when:
    - "the merge commits them"
  then:
    - "exactly one open conflict names the two facts, and one conflict pending item is open"
- id: ontic.backfill.scn.many_valued_no_conflict
  covers:
    - ontic.backfill.merge_conflicts_same_time_only
  given:
    - "candidates Support triage blocked_on 'Salesforce sandbox refresh' and 'Jira access', both observed 2026-11-20, where blocked_on has cardinality many"
  when:
    - "the merge commits them"
  then:
    - "both facts are current and no conflict opens"
- id: ontic.backfill.scn.conflict_replaced_in_one_change
  covers:
    - ontic.backfill.merge_upserts
    - ontic.backfill.merge_world_time_order
  given:
    - "Support triage owner Alice and Bob, both from 2026-11-01, in one open conflict, and a later pass's candidate owner Carol from 2026-11-05"
  when:
    - "the screen of the write that replaces Alice and Bob is cut short twice, and the merge runs again with the screen back"
  then:
    - "the first pass stops with Carol's candidate pending, and Alice and Bob still stand in their one conflict"
    - "the second pass leaves Alice and Bob replaced by Carol with valid_to 2026-11-05, their conflict resolved, and no conflict ever naming Carol"
- id: ontic.backfill.scn.agent_change_keeps_start
  covers:
    - ontic.backfill.merge_world_time_order
  given:
    - "Support triage owner Ana Diaz from 2026-11-05, confirmed by the owner, replaced by the merge's Zuri Yale from 2026-11-10 with its agent_changed item open"
  when:
    - "a later pass merges owner Zuri Yale from 2026-11-07, after Ana Diaz's start"
  then:
    - "Zuri Yale stays current from 2026-11-10 and cites the new source, Ana Diaz reads replaced, and Override on the item makes Ana Diaz current again"
- id: ontic.backfill.scn.merge_rerun_adds_nothing
  covers:
    - ontic.backfill.merge_upserts
  given:
    - "a merge that committed 14 facts, 9 sources and 17 fact sources from triage's candidates"
  when:
    - "the Merge job runs again over the same candidates"
  then:
    - "facts, sources and fact_sources still hold 14, 9 and 17 rows, and no conflict is added"
- id: ontic.backfill.scn.concurrent_passes_one_source
  covers:
    - ontic.backfill.merge_upserts
  given:
    - "outside the SQL sandbox, two merge passes in separate processes, each holding a candidate that cites Slack message C07TRIAGE 1795883400.000400, one about Support triage owner and one about Support triage blocked_on"
  when:
    - "both passes commit at once"
  then:
    - "both succeed and exactly one sources row exists for that message, cited by both facts"
- id: ontic.backfill.scn.personal_node_held_back
  covers:
    - ontic.backfill.merge_stays_in_domain
  given:
    - "a personal person node Zuri Yale, and triage's work run with candidates Zuri Yale note 'runs the poller', Support triage blocked_by Zuri Yale (a person) and Support triage blocked_on 'Jira access'"
  when:
    - "the merge commits them and the digest is built"
  then:
    - "no fact names the personal node, and both Zuri Yale candidates are skipped with the note 'person Zuri Yale is in the personal domain, which work sessions cannot read'"
    - "the blocked_on fact is written, and the digest counts the 2 skipped candidates under that note"
- id: ontic.backfill.scn.candidate_text_not_in_history
  covers:
    - ontic.backfill.candidate_text_stays_live
  given:
    - "a candidate whose value, equivalents and excerpt hold VALUE-TEXT-5521, EQUIVALENT-TEXT-5521 and EXCERPT-TEXT-5521, and one for a predicate that is no link kind holding SKIPPED-TEXT-5521"
  when:
    - "the merge marks the first merged and the second skipped"
  then:
    - "the change_rows rows for both updates record status pending as the old value, and no change_rows row holds 5521"
- id: ontic.backfill.scn.done_chunk_skipped
  covers:
    - ontic.backfill.chunk_status_idempotence
  given:
    - "chunk 7 of triage's run with status done and a fake harness that records each session start"
  when:
    - "an ArchiveChunk job for chunk 7 is enqueued and runs"
  then:
    - "the job finishes without starting a session"
    - "fact_candidates gains no row for chunk 7"
- id: ontic.backfill.scn.retry_replaces_candidates
  covers:
    - ontic.backfill.chunk_status_idempotence
  given:
    - "chunk 8's first attempt wrote candidates A, B and C and then failed"
  when:
    - "the retry runs, the fake extractor writes A and D, and the merge runs"
  then:
    - "chunk 8's live candidates are A and D"
    - "the facts from chunk 8 are A and D, each citing its archive source once, and nothing comes from B or C"
- id: ontic.backfill.scn.restart_mid_chunk
  covers:
    - ontic.backfill.interrupted_chunk_runs_once
  given:
    - "an ArchiveChunk job for chunk 12 executing at attempt 1, with its fake-harness extractor session mid-turn"
  when:
    - "the node stops and starts again, and Recovery runs at boot, long before Lifeline's rescue_after"
  then:
    - "the old extractor session ended with reason host_restarted and was never sent 'Continue where you left off'"
    - "the job is available at once with attempt 0, its interrupted attempt given back"
    - "exactly one new extractor session runs chunk 12"
- id: ontic.backfill.scn.queue_and_lifeline_config
  covers:
    - ontic.backfill.interrupted_chunk_runs_once
  given:
    - "the application's Oban config for the test and prod environments"
  when:
    - "the test reads the backfill queue and the plugins"
  then:
    - "the backfill queue has a limit of 4"
    - "Oban.Plugins.Lifeline is configured with a rescue_after longer than the extractor turn timeout"
    - "as the backstop, Lifeline rescues a chunk job left executing past rescue_after, and the chunk runs once more"
- id: ontic.backfill.scn.rescued_attempt_leaves_chunk
  covers:
    - ontic.backfill.interrupted_chunk_runs_once
  given:
    - "a chunk job whose first attempt is still reading in its extractor session, past Lifeline's rescue_after"
  when:
    - "Lifeline rescues the job by its age, Oban runs a second attempt, and the first session then calls candidates.standing and candidates.propose"
  then:
    - "the second attempt starts no session and its job is scheduled again"
    - "both calls succeed, and the chunk finishes at attempt 1 with the first session's candidate live"
- id: ontic.backfill.scn.discarded_chunk_fails_and_merges
  covers:
    - ontic.backfill.chunk_without_job_fails
  given:
    - "a run whose chunk 0 is done and whose chunk 1 is running, its ArchiveChunk job left executing at attempt 5 of 5 past Lifeline's rescue_after"
  when:
    - "Lifeline runs and discards the job"
  then:
    - "chunk 1 is failed with the reason 'Interrupted by 5 restarts.' and the Backfill row lists it with Retry"
    - "the run's Merge job is enqueued, since no chunk is left open"
- id: ontic.backfill.scn.chunk_without_job_fails
  covers:
    - ontic.backfill.chunk_without_job_fails
  given:
    - "one run's chunks: one running whose job row Oban already pruned, one running with its job executing, one waiting with its job scheduled and one pending with its job available"
  when:
    - "Ontic boots"
  then:
    - "the chunk with no job is failed with 'Its job stopped before the chunk finished.' and the Backfill row lists it with Retry"
    - "the other three keep their status, and no Merge is enqueued while they are open"
    - "Retry puts the failed chunk back to pending with a new job, and the next sweep leaves it alone"
- id: ontic.backfill.scn.stopped_merge_retries
  covers:
    - ontic.backfill.stopped_merge_retries
  given:
    - "a run that reads merging with one pending candidate, its Merge job discarded"
  when:
    - "the owner opens the Backfill row and taps Retry"
  then:
    - "the row showed the failure, and one Merge job is enqueued"
    - "the merge commits the candidate and the run goes on to Consolidate"
- id: ontic.backfill.scn.consolidate_proposes_only
  covers:
    - ontic.backfill.consolidate_once_proposes
  given:
    - "after triage's merge, person nodes 'Zuri Yale' and 'Zuri Yalee' on the near-match review list, each with facts"
  when:
    - "Consolidate runs, and is then enqueued again for the same run"
  then:
    - "the digest lists the pair as a proposed node merge"
    - "the nodes and facts tables are unchanged by Consolidate"
    - "the second enqueue runs nothing, and the Oban cron config has no Consolidate entry"
- id: ontic.backfill.scn.quota_one_item
  covers:
    - ontic.backfill.quota_retries_one_item
  given:
    - "a run of 6 chunks, now 12:30, and a fake harness that ends the turns of chunks 2, 3 and 4 on a quota resetting at 14:00"
  when:
    - "the jobs run, and later now passes 14:00"
  then:
    - "before 14:00, chunks 2, 3 and 4 are waiting with a retry at or after 14:00, none discarded"
    - "the run has exactly one open pending item about the quota and no quota_turn item"
    - "after 14:00 the three chunks run again with no tap and reach done"
- id: ontic.backfill.scn.no_headroom_waits
  covers:
    - ontic.backfill.quota_retries_one_item
  given:
    - "a fake agent-usage reporting no headroom for Claude work until 16:00, now 12:30, triage's 10 questions saved and its source list approved"
  when:
    - "Backfill.start/1 runs for triage"
  then:
    - "no extractor session starts before 16:00"
    - "the run has one pending item naming Claude work and 16:00"
- id: ontic.backfill.scn.questions_missing_refused
  covers:
    - ontic.backfill.start_requires_questions_and_sources
  given:
    - "triage with 9 saved eval questions and an approved source list"
  when:
    - "Backfill.start/1 runs for triage"
  then:
    - "it refuses and names the questions as the missing step"
    - "no backfill run and no backfill job exist"
- id: ontic.backfill.scn.sources_missing_refused
  covers:
    - ontic.backfill.start_requires_questions_and_sources
  given:
    - "triage with 10 saved eval questions and a proposed source list that is not approved"
  when:
    - "Backfill.start/1 runs for triage"
  then:
    - "it refuses and names the source list as the missing step"
    - "no backfill run and no backfill job exist"
- id: ontic.backfill.scn.second_start_no_second_run
  covers:
    - ontic.backfill.start_requires_questions_and_sources
  given:
    - "triage with 10 saved eval questions and an approved source list"
  when:
    - "Backfill.start/1 runs for triage twice"
  then:
    - "the first call creates one run and enqueues its jobs"
    - "after the second call there is still one run and the same number of backfill jobs"
- id: ontic.backfill.scn.start_returns_at_once
  covers:
    - ontic.backfill.start_runs_as_job
  given:
    - "triage with 10 saved eval questions, an approved source list and an imported archive"
  when:
    - "Backfill.start/1 runs for triage twice"
  then:
    - "one run exists, starting, with exactly one Start job enqueued"
    - "no chunk and no backfill-queue job exist, and start succeeds even with the archive's file gone, since only the job reads it"
- id: ontic.backfill.scn.start_job_twice_inserts_once
  covers:
    - ontic.backfill.start_runs_as_job
  given:
    - "triage's run starting with its Start job enqueued"
  when:
    - "the Start job is performed, then performed again as a rescued job would be"
  then:
    - "after the first, the run is running with its chunks and one job per chunk"
    - "the second inserts no chunk and enqueues no job"
- id: ontic.backfill.scn.start_failure_retry
  covers:
    - ontic.backfill.start_runs_as_job
  given:
    - "triage's run starting, and its archive's file gone from the archive dir"
  when:
    - "the Start job is performed, then Backfill.start/1 runs again"
  then:
    - "the job cancels and the run is start_failed with a reason naming the missing file"
    - "after the second call the run is starting again with no reason and one new Start job enqueued"
- id: ontic.backfill.scn.stalled_start_restarts
  covers:
    - ontic.backfill.start_runs_as_job
  given:
    - "triage's run starting since longer ago than the read limit plus a minute, its Start job left executing by a stopped node"
  when:
    - "Backfill.start/1 runs for triage"
  then:
    - "one new Start job is enqueued beside the orphaned one and the run's started_at is now"
- id: ontic.backfill.scn.propose_list_item
  covers:
    - ontic.backfill.source_list_approved_by_owner
  given:
    - "a Triage PM session for triage"
  when:
    - "it calls sources.propose_list with Slack channels #triage and #triage-eng, the Jira filter 'project = TRI AND updated >= -60d', the bw board for triage and the vault's triage field notes, each with a reason"
  then:
    - "one open handover_step pending item lists the five sources with their reasons"
- id: ontic.backfill.scn.only_owner_approves
  covers:
    - ontic.backfill.source_list_approved_by_owner
  given:
    - "the open Proposed sources item for triage listing #triage and #triage-eng"
  when:
    - "the Triage PM tries to approve it, then the owner approves it, then Backfill.start/1 runs with 10 questions saved"
  then:
    - "the PM's approval is refused and the list stays unapproved"
    - "after the owner's approval the list is approved and the item is settled"
    - "the run's SlackChannel jobs name exactly #triage and #triage-eng"
- id: ontic.backfill.scn.digest_counts
  covers:
    - ontic.backfill.digest_contents
  given:
    - "a run over 6 archive chunks where chunk 4 fails, 40 Slack messages and 12 bw tickets, fake extractors whose candidates produce 2 replacements, 1 conflict, 1 near-duplicate pair and 1 equivalence, and a fake secret-scan that finds a secret in 2 archive candidates"
  when:
    - "the run's jobs and Consolidate finish"
  then:
    - "exactly one digest pending item exists for the run"
    - "it shows fact counts for archive, Slack and bw, 2 replaced facts, 1 conflict, the near-duplicate pair as a proposed merge, the equivalence and 2 secrets left out"
    - "its coverage reads 5 of 6 chunks with their token counts"
- id: ontic.backfill.scn.digest_names_and_merges
  covers:
    - ontic.backfill.digest_contents
  given:
    - "a work person node Zuri Yalee in project Cedar, a personal person node Zak York, and triage candidates Support triage blocked_by 'Ana Diaz' and 'Ana D.' (declared equivalent to 'Ana Diaz'), both persons, and Zuri Yale note 'runs the poller'"
  when:
    - "the merge commits them and the digest is built"
  then:
    - "the equivalences list 'Ana D.' folded into the node name 'Ana Diaz'"
    - "the person merges proposed are exactly Zuri Yale and Zuri Yalee; the pair with the personal Zak York is not listed"
- id: ontic.backfill.scn.personal_run_merges_in_domain
  covers:
    - ontic.backfill.digest_contents
  given:
    - "a work person node Zuri Yalee in triage, a personal person node Zak York, and a run of the personal project Home with a candidate Zuri Yale note 'plays chess'"
  when:
    - "the merge commits it and the digest is built"
  then:
    - "the person merges proposed are exactly Zuri Yale and Zak York; the pair with the work node Zuri Yalee is not listed"
- id: ontic.backfill.scn.digest_thumbs_up
  covers:
    - ontic.backfill.digest_settles_only_itself
  given:
    - "the digest from a run that committed 14 facts"
  when:
    - "the owner gives the digest a Thumbs up"
  then:
    - "the digest item is settled"
    - "all 14 facts are still unreviewed"
- id: ontic.backfill.scn.audit_counts
  covers:
    - ontic.backfill.duplicate_audit
  given:
    - "triage's current facts include Support triage blocked_on 'blocked on the Salesforce sandbox refresh' and 'blocked on Salesforce sandbox refresh' (trigram similarity 0.90) and 'blocked on auth' and 'blocked on OAuth' (0.78), where blocked_on has cardinality many"
  when:
    - "the duplicate audit runs and the digest is written"
  then:
    - "exact duplicates and unapproved predicates are both 0"
    - "the near-duplicate pairs hold exactly the 0.90 pair, and the digest lists it as a proposed merge"
- id: ontic.backfill.scn.audit_after_bad_candidates
  covers:
    - ontic.backfill.duplicate_audit
  given:
    - "the facts above and two more candidates: 'Blocked on the Salesforce sandbox refresh' for blocked_on, and a value for the predicate 'blockedOn', which is no link kind"
  when:
    - "the merge runs and the duplicate audit runs again"
  then:
    - "the first candidate folds into the existing fact and the second writes no fact"
    - "exact duplicates and unapproved predicates are still 0"
- id: ontic.backfill.scn.no_scheduled_refresh
  covers:
    - ontic.backfill.refresh_on_ask_only
  given:
    - "the application's Oban config and supervision tree"
  when:
    - "the test reads the cron entries and the started children"
  then:
    - "no cron entry names a backfill job or a sources refresh, and no child starts one on a timer"
- id: ontic.backfill.scn.scheduled_refresh_ingests_only
  covers:
    - ontic.backfill.refresh_scheduled
    - ontic.backfill.refresh_on_ask_only
  given:
    - "a work project whose approved list names #triage, its mark two days old, and a fake mcpd whose history returns a new message, a three-hour-old parent marked '↗2 replies' and the message at the mark, with a next cursor"
  when:
    - "the scheduled refresh runs, then runs again with the same answers"
  then:
    - "the first run asks for 3 days of history once, reads the parent's replies, adds four sources rows (the two replies carrying the parent's thread_ts) and moves the channel and thread marks"
    - "no pending item, backfill run or candidate appears, the marks write no change row, and the next run waits 20 minutes"
    - "the second run reads no replies, since the reply count did not change"
- id: ontic.backfill.scn.refresh_adds_new_only
  covers:
    - ontic.backfill.refresh_on_ask_only
  given:
    - "after the run, triage's refresh mark for #triage at 1795883400.000400, and a fake mcpd Slack read tool returning that message and a newer one at 1796296500.000500"
  when:
    - "a Triage PM session on Claude work calls sources.refresh for triage, then calls it again"
  then:
    - "the first call adds one sources row for 1796296500.000500, moves the #triage mark to 1796296500.000500 and reports 1 new source"
    - "the second call adds nothing and reports nothing new"
- id: ontic.backfill.scn.slack_titles
  covers:
    - ontic.backfill.slack_sources_titled
  given:
    - "triage's approved list names #triage (C07TRIAGE), triage-eng with no id, and a DM entry whose name is its id D0C77KN4DR8"
  when:
    - "refresh adds a message from each, the merge writes facts citing them, and the migration runs over untitled rows"
  then:
    - "the C07TRIAGE rows read #triage, the triage-eng rows read #triage-eng and the DM rows keep no title, so they read 'Direct message'"
    - "the migration leaves a row no entry matches, a titled row and a Jira row as they were, and its down clears only what it titled"
- id: ontic.backfill.scn.read_writes_nothing
  covers:
    - ontic.backfill.sources_read_live
  given:
    - "a Slack thread source whose text, from the fake mcpd read tool, holds READ-LIVE-4410"
  when:
    - "a Triage PM session on Claude work calls sources.read for it"
  then:
    - "the response holds READ-LIVE-4410"
    - "the call inserts no row in any table and commits no change"
- id: ontic.backfill.scn.search_stays_on_list
  covers:
    - ontic.backfill.sources_search_live
  given:
    - "triage's approved list names #triage (C07TRIAGE), and Slack answers a search with one message from it, one from a channel off the list and one with no permalink"
  when:
    - "a Triage PM session on Claude work calls sources.search for 'poller in:#other'"
  then:
    - "the call to Slack has the words 'poller' and the channel filter '<#C07TRIAGE>'"
    - "only the #triage message returns, no row is inserted in any table and no change is committed"
- id: ontic.backfill.scn.prompt_defines_kinds
  covers:
    - ontic.backfill.kind_definitions_in_prompt
  given:
    - "an approved kind with no definition"
  when:
    - "the source prompt renders"
  then:
    - "person and conversation have definitions, the new kind has its approved label, and the Slack account guidance follows the list"
- id: ontic.backfill.scn.merge_skips_kind_violation
  covers:
    - ontic.backfill.merge_checks_link_kinds
  given:
    - "works_on candidates from a conversation, from a person to that conversation, and from the same person to a ticket"
  when:
    - "the merge runs"
  then:
    - "only the ticket link becomes a fact, the conversation does not become a node, and the digest counts one from and one to violation"
- id: ontic.backfill.scn.slack_chunk_reads_threads
  covers:
    - ontic.backfill.slack_thread_replies
  given:
    - "a backfill run's first Slack chunk on a channel with a message and a parent with two replies, the newest reply newer than the message"
  when:
    - "the chunk runs, then a second chunk runs once the parent has scrolled out of the history read and the thread has a new reply"
  then:
    - "the first chunk's items hold the message, the parent and both replies with thread_ts, the channel mark is the message and the thread's mark is its newest reply with two replies"
    - "the second chunk reads the thread and holds only the new reply"
```

```spec-verification
- kind: tagged_tests
  covers:
    - ontic.backfill.archive_import_frozen
    - ontic.backfill.archive_reimport_refused
    - ontic.backfill.archive_local_only
    - ontic.backfill.archive_tools_one_archive
    - ontic.backfill.chunks_by_token_budget
    - ontic.backfill.locators_by_record_uuid
    - ontic.backfill.chunks_keep_no_text
    - ontic.backfill.extractors_write_candidates
    - ontic.backfill.merge_world_time_order
    - ontic.backfill.merge_folds_equal_values
    - ontic.backfill.merge_conflicts_same_time_only
    - ontic.backfill.merge_skips_refused_links
    - ontic.backfill.merge_upserts
    - ontic.backfill.merge_stays_in_domain
    - ontic.backfill.candidate_text_stays_live
    - ontic.backfill.chunk_items_stay_live
    - ontic.backfill.chunk_status_idempotence
    - ontic.backfill.interrupted_chunk_runs_once
    - ontic.backfill.chunk_without_job_fails
    - ontic.backfill.stopped_merge_retries
    - ontic.backfill.consolidate_once_proposes
    - ontic.backfill.quota_retries_one_item
    - ontic.backfill.start_requires_questions_and_sources
    - ontic.backfill.source_list_approved_by_owner
    - ontic.backfill.digest_contents
    - ontic.backfill.digest_settles_only_itself
    - ontic.backfill.duplicate_audit
    - ontic.backfill.refresh_on_ask_only
    - ontic.backfill.refresh_scheduled
    - ontic.backfill.slack_sources_titled
    - ontic.backfill.sources_read_live
    - ontic.backfill.sources_search_live
    - ontic.backfill.merge_skips_retracted
    - ontic.backfill.merge_skips_put_away
    - ontic.backfill.kind_definitions_in_prompt
    - ontic.backfill.decision_records_extracted
    - ontic.backfill.merge_checks_link_kinds
```
