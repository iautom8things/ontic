# Handover from triage-chief

The Handover tab on a project page holds every step of moving triage off
triage-chief's 54-day conversation and onto the Triage PM. It shows only when
`projects.handover_from` is set, which the seed sets to "triage-chief" for triage. Its
rows run in order: the owner's 10 questions, the archive import with Open archive,
the PM's proposed sources with Approve, the backfill with its lamp and Retry,
the digest with links to the review filters, the acceptance runs, and "I went
back to triage-chief". Each step that waits on them is also a pending item on
home that opens the tab at its row. The archive reader at
/projects/:slug/archive shows them the frozen archive unredacted, with an anchor
on every record.

The spec's acceptance has them write 10 questions before the backfill, then get
answers from the ontology without going back to triage-chief (spec Acceptance,
Scenario 3). The UX review found a tab whose visibility rule had no data behind
it (04d C1), start controls nobody named (04d H1), waiting steps that never
reached home (04d H2) and an archive reader with no link to it (04d M4). The
job review found that tripwire 1, opening triage-chief for a triage question,
had no detector and no owner (04e H6). So `handover_from` decides the tab.
Whichever of saving the 10 questions or approving the sources comes second
starts the run, and the Backfill row names what is missing. Each waiting step
is a pending item. The "Questions Ontic missed" field turns a miss into an
eval question plus a PM turn, queued through the session inbox, that searches
the sources, asserts what was missing and reports. The 10 questions reach no
agent before the acceptance run, so neither the backfill nor the PM can work
toward them. The archive file arrives by import from Downloads only; Ontic has
no SSH path to annex (04c D11).

Intent: The owner finds each handover step from home or from the project page,
finishes it on its row, never wonders why the backfill has not started, and has
one place to report a miss. Ontic never touches triage-chief itself. After
acceptance they tell it, in its own pane, that it no longer acts on triage
(03 §10.5, stage X step 9).

Stages B3a (the tab, the questions form, the Archive row's Import, and the
handover_step items for the questions and the archive), E2 (the sources,
backfill, digest and missed-question rows, the start rule, the items' links to
their rows, and the archive reader), V (the Acceptance row and the grade_run
item) and X (the handover run with the owner) advance this subject. The backfill
jobs, the merge and the archive tools, the eval runner and grader, the canary
sweep over agent tools, and the home index's rendering of pending items belong
to other subjects.

```spec-meta
id: ontic.handover
kind: workflow
status: draft
summary: "The Handover tab shows only when projects.handover_from is set. Its rows run in order: Questions, Archive with Import and Open archive, Proposed sources with Approve, Backfill with its lamp and Retry, Digest linking to the review filters, Acceptance, and \"Questions Ontic missed\". Whichever of saving the 10 questions or approving the sources comes second starts the run, and the Backfill row names what is missing. Each waiting step is a handover_step item on home with the verbs Write, Import, Grade or Allow, and opening it lands on its row. The archive reader at /projects/:slug/archive is unredacted with #r-<uuid> anchors. Saving the missed-question field adds an eval question and queues a PM turn through the session inbox that searches the sources, asserts what was missing and reports. The 10 questions stay hidden from agents until the acceptance run."
surface:
  - lib/ontic_web/live/project_live/handover.ex
  - lib/ontic_web/live/archive_live.ex
  - lib/ontic_web/archive_reader.ex
  - lib/ontic/archive/index_cache.ex
  - lib/ontic_web/components/handover_components.ex
  - lib/ontic/evals/question.ex
decisions:
  - ontic.decision.ledger_transact
  - ontic.decision.split_endpoints
  - ontic.decision.facts_with_sources
  - ontic.decision.one_launch_path
  - ontic.decision.extractors_propose
  - ontic.decision.pointers_not_copies
  - ontic.decision.fact_confirmation
  - ontic.decision.one_tap_target
  - ontic.decision.test_tiers
  - ontic.decision.raw_transcripts
```

```spec-requirements
- id: ontic.handover.tab_shown_with_handover_from
  priority: must
  statement: "/projects/<slug> renders the tab link #tab-handover and the Handover rows only for a project whose handover_from is set. For a project whose handover_from is null, neither #tab-handover nor any Handover row renders, also when the URL carries ?tab=handover. When the Handover tab is selected, #tab-handover carries aria-selected=\"true\" and the active place is Projects with that project."
- id: ontic.handover.rows_in_order
  priority: must
  statement: "The Handover tab renders its seven steps in this document order: Questions, Archive (triage-chief's conversation), Proposed sources, Backfill, Digest (review what it added), Acceptance, and 'Questions Ontic missed'. Each step has its own anchor, the first #hs-questions and the last #hs-missed, and a text lamp. A step that needs the owner reads 'Your call', a running step 'Running <elapsed>', and a done step 'Done <time>'. OnticWeb.ProjectLive.Handover.steps/0 holds the anchors in that order."
- id: ontic.handover.questions_saved
  priority: must
  statement: "The Questions row shows 10 numbered fields, a count 'N of 10 written' and Save questions. Saving writes each non-blank field as the project's eval question with n equal to the field's number, replaces the text of an earlier question with the same n, and writes no row for a blank field, so the project never holds more than 10 questions that are not marked missed. The questions count as saved once questions 1 to 10 all hold non-blank text, and the row's lamp then reads 'Done <date>' over 'Hidden from agents until the acceptance run.' Text typed and not yet saved stays in its field and in the count when the tab re-renders on a live update."
- id: ontic.handover.questions_hidden_until_acceptance
  priority: must
  statement: "Before an acceptance run, the text of an eval question that is not marked missed reaches no agent session: no prompt Ontic sends (the PM's chat turns, inbox messages, extractor turns) and no pending item an agent can read, including the questions' handover_step item, contains it. The only sessions that receive those questions are eval sessions that Evals.run/2 starts for the project. A missed question's own text reaches the Triage PM only inside the missed-question task."
- id: ontic.handover.archive_import
  priority: must
  statement: "The Archive row lists the .jsonl files in ~/Downloads by name, size and date, and no file of another type. Import with several files selected creates one archive for the project holding all of them, copied into the project's archive dir under Ontic.Paths, each recorded with its sha256 and size, set to mode 0444 and passed to Ontic.Archive.Freeze. The row then shows the file count, total size and date range, and Open archive (#open-archive). Importing a file whose sha256 matches an already imported file refuses with 'You imported a file with the same content on <date>. Nothing changed.' and adds no archive row and no file. Import reads only files they selected from ~/Downloads, and a picked file that has left ~/Downloads drops out of the picks when the list is read again. Opening the tab or checking Downloads again lets the page answer while the folder scan runs."
- id: ontic.handover.sources_approved_once
  priority: must
  statement: "Before the PM's sources.propose_list has run for the project, the Proposed sources row reads 'The Triage PM proposes sources once you import the archive.' and offers no Approve. Once the archive is imported and no list is proposed yet, the row reads 'The archive is in. Ask the Triage PM to search it and propose sources.' and offers Ask Triage PM to propose sources, which queues one system message in the Triage PM chat session's inbox asking it to search the archive and call sources.propose_list. Once a list is proposed, the row shows one line per source with its kind (OnticWeb.HandoverComponents.kind_label/1 names it: Slack channel, Jira filter, bw board or Files), its name and why the PM picked it, plus Approve list. Approve list records the approval once with the owner as the actor and settles the source list's handover_step item in the same ledger change. A second Approve on an approved list changes nothing, and the approval's toast offers no Undo."
- id: ontic.handover.second_step_starts_run
  priority: must
  statement: "Ontic starts exactly one backfill run for a project, at whichever of two events comes second: the save that leaves 10 questions saved, or the owner's approval of the proposed source list. Neither event alone starts a run, and a later save or approval starts no second run. While no run has started, the Backfill row advises on each missing step on its own line, 'Best with your 10 questions saved. N of 10 are written.' and 'Best with an approved source list.', beside Start backfill, which starts the run without them. While the questions are saved and the list waits, the Proposed sources row reads 'Approving starts the backfill.'"
- id: ontic.handover.backfill_row_states
  priority: must
  statement: "Home and Work name the work profile in the quota notice. Starter installs omit the profile name. While the run's start job reads the archive, the Backfill row's lamp reads 'Reading <mm:ss>' from the run's start and the row reads 'Reading the archive (<size>)' with the archive's size, read from the database, so a reload or a closed tab loses nothing. A start that failed, or whose read stopped with no answer, reads 'The backfill did not start.' with the reason, and Retry, which enqueues the start job again. While the run is running, the Backfill row's lamp reads 'Running <mm:ss>' measured from the run's start (OnticWeb.HandoverComponents.running_lamp/1 renders it as a live text lamp, no pill, from the start and a passed-in now), and the row shows a count per source that rises as that source's jobs land. A failed job shows its source, its failure time, its reason and Retry. Checking failed board paths runs beside the page, once per distinct path on a refresh. Retry enqueues that job again and no other, and the row returns to running. When every job is done, the lamp reads 'Done <time>', the time through Ontic.Stamp.stamp/2, with the fact count and the number of secrets left out. The lamp ticks only while the Handover tab shows, and a patch to another tab stops the tick."
- id: ontic.handover.unlisted_board_add_and_retry
  priority: must
  statement: "A failed bw job whose board is a bw board at an absolute path off the configured board list (`Ontic.Bw.unlisted?/1`) reads 'this board is not on the board list' and offers Add board and retry in place of Retry, on its Backfill row line and on its source's line under Sources to read, whose lamp then reads Your call. One tap adds the board through `Ontic.Bw.add_board_path/2`, one ledger change by the owner that writes it into the list and settles its open Add this board item, then enqueues every failed bw job of the run on that board again, and the Sources line and the failed line leave. Every other failed job keeps Retry. A source refresh runs again only when a session calls it, so a bw read refused there fails with text that names the Add this board item the refused read opened, and once the owner adds the board the next read runs. A failed bw job whose path is not a bw board (`Ontic.Bw.board?/1`: no git work tree, or a repository with no beadwork branch) never offers Add board: its Backfill line reads 'Failed at <time>. No bw board at <path>.' whatever bw printed, with Retry and Ask Operator, and its source's line reads 'No bw board at <path>.' with no button and leaves the Sources lamp as it was."
- id: ontic.handover.digest_links_and_settles
  priority: must
  statement: "Once the run is done, the Digest row shows the digest's counts by review state and by source, and each count links to /projects/<slug> with the filter for it (?review=<state> for a review state, ?source=<id> for a source), which lists the facts that count counts. The digest uses the saved counts and pair refs. As facts change, the source counts refresh and pairs with a retired or replaced side disappear. Thumbs up on the digest settles the digest pending item and changes no fact's review state: every fact the backfill wrote stays unreviewed until confirmed by itself, by a report or by a draft approval. Undo on the thumbs up reopens only the project's current digest item, while its run is done and nothing settled the item since. Retry takes the Undo away, and an Undo that arrives after a Retry replaced the digest reopens nothing and reads 'The digest changed after your thumbs up, so Undo did nothing.', so at most one digest item is open."
- id: ontic.handover.digest_merges
  priority: must
  statement: "Each merge the digest proposes that still stands shows Merge, and a node pair also shows Keep separate. A project's own thing is always the first side, whichever is older. Merge folds the second side into the first (`Ontic.Ontology.merge_nodes/3` for nodes, `merge_facts/3` for facts) and raises a toast naming what merged, whose Undo unmerges a node merge (`unmerge/2`) or undoes a fact merge. Keep separate records the pair (`reject_merge/3`), so it leaves the digest and the near-match list for good, with a toast and no Undo. A merge the ontology refuses (work and personal, two kinds, two projects) changes nothing and says why in words."
- id: ontic.handover.acceptance_waits
  priority: must
  statement: "With no question saved, the Acceptance row reads 'Save your questions first.' and offers no run. With some, it offers Run on <harness> for each harness, #run-claude among them. Until all are saved it advises 'Best with all your questions saved.', and until the backfill run is done and its digest is settled, 'Best once the backfill finishes and you review its digest.'"
- id: ontic.handover.missed_question
  priority: must
  statement: "Saving non-blank text in the 'Questions Ontic missed' field adds one eval question marked missed with that text to the project's eval set, and queues one system message in the session inbox of the project's Triage PM chat session. The message carries the question and tells the PM to search the sources for it, assert what was missing and report. The inbox delivers it as one turn's prompt at the PM session's next turn boundary, exactly once, also across an Ontic restart. Blank text adds no question and queues nothing, and the toast offers no Undo. The prompt is stamped \"[Ontic: handover]\"."
- id: ontic.handover.step_items_on_home
  priority: must
  statement: "For a project with handover_from set, each handover step that waits on the owner, and that they did not skip, has exactly one open pending item: a handover_step item for the questions under the verb Write while fewer than 10 are saved, one for the archive under Import while none is imported, and one for the source list while a proposed list waits for approval. The Claude acceptance run waiting for their grades has one grade_run item under Grade. Finishing a step settles its item in the same ledger change, after which home no longer lists it."
- id: ontic.handover.step_skip
  priority: must
  statement: "Each open handover_step item (questions, archive, sources) offers Skip on Home, on the machine it belongs to and from a linked one, as a run to grade does. Skip settles the item with the receipt 'Skipped.' and does nothing else: a proposed source list is neither approved nor denied. On the machine it belongs to a toast offers Undo, which opens the item again. Ontic.Handover.open_items/2, which the seeds and the project page call, never opens a new item for a questions or archive step the owner skipped. The Handover tab still takes the step after a skip. A newer proposed source list raises its own item."
- id: ontic.handover.sources_on_home
  priority: must
  statement: "The handover_step item for a proposed source list opens its object on Home, on the machine it belongs to and from a linked one, with each source's kind, name and reason, Skip and Approve. Approve approves that list, settles the item and starts the backfill once no step holds it, as Approve list on the Handover tab does. Home never offers Approve without the list on the card. When a newer list replaced the one a linked machine shows, its Approve approves nothing and answers that it changed since they saw it."
- id: ontic.handover.item_opens_row
  priority: must
  statement: "Each handover_step item, the digest item and the grade_run item links to /projects/<slug>?tab=handover&item=<id>, the link OnticWeb.ObjectComponents.handover_href/2 builds, and the home objects for those items on this machine open it. Mounting that URL selects the Handover tab and marks the row of the step the item stands for (questions, archive, source list, digest review or acceptance) as the target to scroll to and flash, and marks no other row. An item id that is unknown or belongs to another project marks no row, and the tab still renders."
- id: ontic.handover.archive_reader_unredacted
  priority: must
  statement: "Home and Work name annex as the archive source. Starter installs show only the local copy location. The reader checks Linux copies against the recorded digest on open, paging and expansion. It clears the records on a mismatch. /projects/<slug>/archive renders the records of the project's imported archive in file order, read straight from the frozen files, so every record shows verbatim. Readers share an offset index while the archive files match their indexed metadata. Each record carries the DOM id r-<record uuid>. Thinking and blocks longer than 1,500 characters open on request. The initial page carries the character count and a preview of each folded message or output. Expanding reads the original block from the file. #open-archive on the Archive row links to the reader, and Open on an archive_turn source links to /projects/<slug>/archive#r-<uuid of the first record in the source's range>, a link OnticWeb.ArchiveLive.source_href/2 builds. The crumb reads 'Projects / <project name> / Archive' and the active place is Projects with that project. Each file shows immutable or tamper-evident protection. A digest mismatch before, during or after index construction reports a changed file and leaves the failed index out of the cache."
- id: ontic.handover.archive_reader_owner_only
  priority: must
  statement: "The archive reader is served only by the browser endpoint inside the signed-in live_session. A signed-out request for /projects/<slug>/archive redirects to sign-in, and the agent endpoint on 127.0.0.1:4849 answers 404 for that path. The owner's reader on a linked machine is the one other reader: it takes the operator key and a link that serves the project's domain (ontic.web.project.req.linked_sources)."
- id: ontic.handover.archive_reader_file_missing
  priority: must
  statement: "When an archive row exists and one of its files is missing from the project's archive dir, at mount or when a later page reads it, the reader renders a file-missing state that names the file in place of records, and the LiveView process does not crash. A record block whose text or name is null renders as the raw block the file holds. The archive row and its recorded sha256 and size stay unchanged."
- id: ontic.handover.old_fleet_untouched
  priority: must
  statement: "No step of the handover flow sends input to, resumes, stops or reads the live triage-chief session, its pane or annex. Ontic runs no ssh, rsync, relay or agents command for it, and archive content comes only from files imported from ~/Downloads. Telling triage-chief that it no longer acts on triage stays the owner's step in its own pane."
```

```spec-scenarios
- id: ontic.handover.scn.tab_on_triage
  covers:
    - ontic.handover.tab_shown_with_handover_from
  given:
    - "the seeded project triage, named Support triage, with handover_from 'triage-chief'"
  when:
    - "the owner mounts /projects/triage and clicks #tab-handover"
  then:
    - "the Handover rows render and #tab-handover carries aria-selected=\"true\""
    - "the active place is Projects with the project triage"
- id: ontic.handover.scn.tab_hidden_without_handover
  covers:
    - ontic.handover.tab_shown_with_handover_from
  given:
    - "a project agent-env with handover_from null"
  when:
    - "the owner mounts /projects/agent-env?tab=handover"
  then:
    - "the page has no #tab-handover and no element with an id starting hs-"
- id: ontic.handover.scn.rows_render_in_order
  covers:
    - ontic.handover.rows_in_order
  given:
    - "the triage project with no questions saved and no archive imported"
  when:
    - "the owner opens its Handover tab"
  then:
    - "seven step rows render in the order Questions, Archive, Proposed sources, Backfill, Digest, Acceptance, Questions Ontic missed"
    - "the first row's anchor is #hs-questions and the last row's is #hs-missed"
    - "the Questions and Archive lamps read 'Your call'"
- id: ontic.handover.scn.partial_questions_saved
  covers:
    - ontic.handover.questions_saved
  given:
    - "the triage Handover tab with no eval questions stored"
  when:
    - "the owner fills fields 1 to 6, leaves 7 to 10 blank and taps Save questions"
  then:
    - "triage has 6 eval questions with n 1 to 6 and none for 7 to 10"
    - "the row reads '6 of 10 written' and the questions do not count as saved"
- id: ontic.handover.scn.tenth_question_saves_set
  covers:
    - ontic.handover.questions_saved
  given:
    - "triage with questions 1 to 6 stored and question 3 reading 'Who owns the Salesforce poller?'"
  when:
    - "on Dec 1 the owner changes field 3 to 'Who owns the Salesforce poller now?', fills fields 7 to 10 and taps Save questions"
  then:
    - "triage has exactly 10 eval questions not marked missed, n 1 to 10, and question 3 reads 'Who owns the Salesforce poller now?'"
    - "the row's lamp reads 'Done Dec 1' over 'Hidden from agents until the acceptance run.'"
- id: ontic.handover.scn.canary_question_reaches_no_agent
  covers:
    - ontic.handover.questions_hidden_until_acceptance
  given:
    - "triage's 10 questions saved, question 3 reading 'What did CANARY-EVAL decide about the poller interval?', and a fake harness that records every prompt it receives"
  when:
    - "the Triage PM runs a chat turn that calls sources.propose_list, an extractor session runs ArchiveChunk over chunk 0, the PM's inbox delivers a hold decision, and the PM calls status.waiting"
  then:
    - "no recorded prompt contains CANARY-EVAL"
    - "neither the questions' handover_step item nor the status.waiting response contains CANARY-EVAL"
- id: ontic.handover.scn.eval_session_gets_questions
  covers:
    - ontic.handover.questions_hidden_until_acceptance
  given:
    - "the same 10 questions and the fake harness"
  when:
    - "Evals.run/2 starts an acceptance run for triage on Claude"
  then:
    - "the eval session's prompts carry all 10 questions in order, question 3 with CANARY-EVAL"
    - "the Triage PM's chat session received no prompt containing CANARY-EVAL"
- id: ontic.handover.scn.import_two_files
  covers:
    - ontic.handover.archive_import
  given:
    - "a tmp ~/Downloads holding triage-chief-a.jsonl with 3 records, triage-chief-b.jsonl with 2 records and notes.txt, and the test Freeze impl"
  when:
    - "the owner selects both .jsonl files on the triage Archive row and taps Import"
  then:
    - "the row lists triage-chief-a.jsonl and triage-chief-b.jsonl and never notes.txt"
    - "triage has one archive holding both files in its archive dir under Ontic.Paths, each with its sha256 and size recorded and mode 0444, and Freeze received both paths"
    - "the row reads 2 files with their date range and shows #open-archive"
- id: ontic.handover.scn.reimport_refused
  covers:
    - ontic.handover.archive_import
  given:
    - "triage-chief-a.jsonl imported for triage on Dec 1"
  when:
    - "the owner selects triage-chief-a.jsonl in ~/Downloads again and taps Import"
  then:
    - "the row reads 'You imported a file with the same content on Dec 1. Nothing changed.'"
    - "the archives table and the archive dir are unchanged"
- id: ontic.handover.scn.sources_before_proposal
  covers:
    - ontic.handover.sources_approved_once
  given:
    - "triage with an imported archive and no proposed source list"
  when:
    - "the owner opens the Handover tab"
  then:
    - "the Proposed sources row reads 'The archive is in. Ask the Triage PM to search it and propose sources.' and has no Approve list"
- id: ontic.handover.scn.approve_list
  covers:
    - ontic.handover.sources_approved_once
  given:
    - "a proposed list for triage of the Slack channel #support-triage (why: 'named in 31 typed turns'), the Jira filter 'Support triage open' and the bw board triage, with its open handover_step item"
  when:
    - "the owner taps Approve list, then taps it again from a second open tab"
  then:
    - "the row shows the three sources with kind, name and why"
    - "one change records the approval with actor owner and settles the source list's handover_step item"
    - "the second tap writes no change, and the toast has no Undo"
- id: ontic.handover.scn.approval_second_starts_run
  covers:
    - ontic.handover.second_step_starts_run
  given:
    - "triage with 10 questions saved and a proposed source list waiting"
  when:
    - "the owner opens the tab, then taps Approve list"
  then:
    - "before the tap the Proposed sources row reads 'Approving starts the backfill.'"
    - "after the tap exactly one backfill run for triage exists with one Start job enqueued, and its lamp reads 'Reading 00:00'"
    - "once the Start job runs, the lamp reads 'Running 00:00'"
- id: ontic.handover.scn.save_second_starts_run
  covers:
    - ontic.handover.second_step_starts_run
  given:
    - "triage with the source list approved and questions 1 to 9 saved"
  when:
    - "the owner fills field 10 and taps Save questions, then edits question 2 and taps Save questions again"
  then:
    - "exactly one backfill run for triage exists after the first save"
    - "the second save starts no second run"
- id: ontic.handover.scn.waiting_names_missing
  covers:
    - ontic.handover.second_step_starts_run
  given:
    - "triage with questions 1 to 6 saved and a proposed list not yet approved"
  when:
    - "the owner opens the Handover tab"
  then:
    - "no backfill run exists for triage"
    - "the Backfill row reads 'Best with your 10 questions saved. 6 of 10 are written.' and 'Best with an approved source list.' beside Start backfill"
- id: ontic.handover.scn.running_counts
  covers:
    - ontic.handover.backfill_row_states
  given:
    - "a triage run started 12 minutes 4 seconds ago by the test clock, with ArchiveChunk 14 of 60 chunks done and SlackChannel #support-triage at 220 messages"
  when:
    - "the owner opens the Handover tab, then one more ArchiveChunk job completes"
  then:
    - "the Backfill lamp reads 'Running 12:04'"
    - "the archive count moves from 14 to 15 of 60 without a reload"
- id: ontic.handover.scn.start_reads_then_retry
  covers:
    - ontic.handover.backfill_row_states
  given:
    - "triage's run starting, its Start job about to read a 4-record archive whose file is then removed from the archive dir"
  when:
    - "the owner opens the Handover tab and reloads it, then the Start job runs, then they tap Retry"
  then:
    - "before and after the reload the lamp reads 'Reading' and the row reads 'Reading the archive (<size>)'"
    - "after the job the row reads 'The backfill did not start.' with the reason naming the missing file, and Retry"
    - "after the tap one new Start job is enqueued and the lamp reads 'Reading' again"
- id: ontic.handover.scn.failed_job_retry
  covers:
    - ontic.handover.backfill_row_states
  given:
    - "a triage run whose SlackChannel job for #support-triage failed at 07:12 with 'mcpd did not answer' while its other jobs run"
  when:
    - "the owner taps Retry on that line"
  then:
    - "before the tap the row shows #support-triage, 'Failed at 07:12: mcpd did not answer.' and Retry"
    - "after the tap one new SlackChannel job for #support-triage is enqueued, no other job is enqueued, and the row's lamp reads Running"
- id: ontic.handover.scn.add_board_and_retry
  covers:
    - ontic.handover.unlisted_board_add_and_retry
  given:
    - "an approved list with #support-triage and the bw board <tmp>/support_desk, a git repository with a beadwork branch that is off the board list, and a run whose BwBoard job for that board failed at 09:44 and whose SlackChannel job failed with 'mcpd did not answer'"
  when:
    - "the owner taps Add board and retry on the board's line under Sources to read"
  then:
    - "before the tap the Backfill row reads 'Failed at 09:44: this board is not on the board list.' with Add board and retry and no Retry, the Slack line keeps Retry, and the Sources lamp reads Your call"
    - "after the tap the board is on the board list, one BwBoard job for that chunk is enqueued and no other, the failed line and the Sources offer are gone, and the Sources lamp reads Done"
- id: ontic.handover.scn.no_board_failed
  covers:
    - ontic.handover.unlisted_board_add_and_retry
  given:
    - "an approved list with the bw source <tmp>/support_desk, a folder of two dashboard mockups and a brief with no git repository, and a run whose BwBoard job for it failed at 18:52 with 'bw list failed (exit 1): error: not a git repository.'"
  when:
    - "the owner opens the Handover tab"
  then:
    - "the Backfill row reads 'Failed at 18:52. No bw board at <tmp>/support_desk.' with Retry and Ask Operator, and no Add board"
    - "the source's line under Sources to read reads 'No bw board at <tmp>/support_desk.' with no Add board, and the Sources lamp reads Done"
- id: ontic.handover.scn.run_done
  covers:
    - ontic.handover.backfill_row_states
  given:
    - "a triage run whose last job finished at 09:13, having written 412 facts with 3 secrets left out"
  when:
    - "the owner opens the Handover tab"
  then:
    - "the Backfill lamp reads 'Done 09:13' and the row shows 412 facts and 3 secrets left out"
- id: ontic.handover.scn.digest_filter_links
  covers:
    - ontic.handover.digest_links_and_settles
  given:
    - "a done triage run whose digest counts 4 unreviewed facts, 1 conflict and 2 facts from the Slack source C07TRIAGE"
  when:
    - "the owner follows the unreviewed, the conflict and the C07TRIAGE links on the Digest row"
  then:
    - "they open /projects/triage?review=unreviewed listing the 4 facts, /projects/triage?review=conflict listing 1, and /projects/triage?source=<C07TRIAGE source id> listing the 2"
- id: ontic.handover.scn.digest_thumbs_up_confirms_nothing
  covers:
    - ontic.handover.digest_links_and_settles
  given:
    - "the same digest pending item open and its 4 facts unreviewed"
  when:
    - "the owner taps Thumbs up on the digest"
  then:
    - "the digest pending item is settled"
    - "all 4 facts are still unreviewed"
- id: ontic.handover.scn.undo_after_retry
  covers:
    - ontic.handover.digest_links_and_settles
  given:
    - "a done triage run with a failed Slack job, whose digest the owner gave a thumbs up"
  when:
    - "the owner taps Retry, the job finishes and the run writes a new digest, then the old thumbs up's Undo arrives"
  then:
    - "Retry took the Undo off the tab"
    - "the old digest item stays settled, the new one is open, and the tab reads 'The digest changed after your thumbs up, so Undo did nothing.'"
- id: ontic.handover.scn.acceptance_before_questions
  covers:
    - ontic.handover.acceptance_waits
  given:
    - "triage with 6 of 10 questions saved"
  when:
    - "the owner opens the Handover tab"
  then:
    - "the Acceptance row reads 'Best with all your questions saved.' beside #run-claude"
- id: ontic.handover.scn.acceptance_after_review
  covers:
    - ontic.handover.acceptance_waits
  given:
    - "triage with 10 questions saved and a backfill run that is running"
  when:
    - "the owner opens the tab, then the run finishes and they give the digest a thumbs up"
  then:
    - "while the run runs, the Acceptance row reads 'Best once the backfill finishes and you review its digest.' beside #run-claude"
    - "after the thumbs up that line is gone, and the row shows a Run on control for each harness"
- id: ontic.handover.scn.missed_question_queues_turn
  covers:
    - ontic.handover.missed_question
  given:
    - "triage with 10 questions saved and the Triage PM's chat session idle on the fake harness"
  when:
    - "the owner types 'Who signed off the poller interval change in October?' into the Questions Ontic missed field and saves it"
  then:
    - "triage's eval set gains one question marked missed with that text"
    - "the PM session's inbox holds one system message carrying that text and the task to search the sources, assert what was missing and report"
    - "the fake harness receives that message as one turn's prompt, and the toast has no Undo"
- id: ontic.handover.scn.missed_question_survives_restart
  covers:
    - ontic.handover.missed_question
  given:
    - "a missed-question message queued while the PM session runs a turn"
  when:
    - "Ontic restarts before that turn ends, then the resumed session reaches its next turn boundary"
  then:
    - "the PM session receives the message exactly once"
- id: ontic.handover.scn.blank_missed_question
  covers:
    - ontic.handover.missed_question
  given:
    - "the same triage project"
  when:
    - "the owner saves the Questions Ontic missed field holding only spaces"
  then:
    - "triage's eval set and the PM session's inbox are unchanged"
- id: ontic.handover.scn.items_for_waiting_steps
  covers:
    - ontic.handover.step_items_on_home
  given:
    - "the seeded triage project with no questions saved and no archive imported"
  when:
    - "the owner mounts /"
  then:
    - "the waiting index lists one handover_step row for triage's questions under Write and one for its archive under Import, and no other handover row"
- id: ontic.handover.scn.finishing_settles_item
  covers:
    - ontic.handover.step_items_on_home
  given:
    - "triage's open Write item with questions 1 to 9 saved"
  when:
    - "the owner saves question 10"
  then:
    - "the change that stores question 10 also settles the Write item"
    - "home no longer lists it, and triage still has exactly one open handover_step item for the archive"
- id: ontic.handover.scn.grade_item_under_grade
  covers:
    - ontic.handover.step_items_on_home
  given:
    - "a finished Claude acceptance run for triage with 10 answers and no grades"
  when:
    - "the owner mounts /"
  then:
    - "the waiting index lists one grade_run row for that run under Grade"
- id: ontic.handover.scn.item_lands_on_row
  covers:
    - ontic.handover.item_opens_row
  given:
    - "an open handover_step item i-42 for triage's proposed source list"
  when:
    - "the owner follows its row on home"
  then:
    - "the link is /projects/triage?tab=handover&item=i-42"
    - "#tab-handover carries aria-selected=\"true\" and the Proposed sources row, and no other row, is marked as the target"
- id: ontic.handover.scn.unknown_item_marks_nothing
  covers:
    - ontic.handover.item_opens_row
  given:
    - "a pending item i-77 that belongs to the project agent-env"
  when:
    - "the owner mounts /projects/triage?tab=handover&item=i-77, then /projects/triage?tab=handover&item=i-999 for an id that does not exist"
  then:
    - "both render the Handover tab with no row marked as the target"
- id: ontic.handover.scn.reader_shows_token_verbatim
  covers:
    - ontic.handover.archive_reader_unredacted
  given:
    - "an imported triage archive whose record 4f1d2c3a-9e8b-4a7c-b6d5-1e2f3a4b5c6d reads 'Zuri wants the poller every 15 minutes, key ghp_' followed by 36 letters"
  when:
    - "the owner taps #open-archive on the Archive row"
  then:
    - "they land on /projects/triage/archive with the crumb 'Projects / Support triage / Archive'"
    - "the element #r-4f1d2c3a-9e8b-4a7c-b6d5-1e2f3a4b5c6d shows the record with the ghp_ value verbatim"
- id: ontic.handover.scn.source_open_anchors_record
  covers:
    - ontic.handover.archive_reader_unredacted
  given:
    - "a fact citing an archive_turn source whose range starts at record 4f1d2c3a-9e8b-4a7c-b6d5-1e2f3a4b5c6d"
  when:
    - "the owner taps Open on that source in the fact panel"
  then:
    - "the link is /projects/triage/archive#r-4f1d2c3a-9e8b-4a7c-b6d5-1e2f3a4b5c6d"
- id: ontic.handover.scn.reader_refuses_others
  covers:
    - ontic.handover.archive_reader_owner_only
  given:
    - "an imported triage archive"
  when:
    - "a signed-out request asks the browser endpoint for /projects/triage/archive, and a request with a valid MCP bearer asks 127.0.0.1:4849 for the same path"
  then:
    - "the first redirects to sign-in and renders no record"
    - "the second answers 404"
- id: ontic.handover.scn.reader_file_missing
  covers:
    - ontic.handover.archive_reader_file_missing
  given:
    - "a triage archive row for triage-chief-a.jsonl and triage-chief-b.jsonl whose triage-chief-b.jsonl was removed from the archive dir"
  when:
    - "the owner mounts /projects/triage/archive"
  then:
    - "the page renders the file-missing state naming triage-chief-b.jsonl and the LiveView process stays alive"
    - "the archive row keeps its recorded sha256 and size for both files"
- id: ontic.handover.scn.reader_file_vanishes
  covers:
    - ontic.handover.archive_reader_file_missing
  given:
    - "a 250-record triage archive open in the reader at its first 100 records, and a record whose thinking block is null"
  when:
    - "the archive file is removed and the owner taps Show next 100"
  then:
    - "the record with the null thinking rendered before the removal"
    - "the page renders the file-missing state naming the file and the LiveView process stays alive"
- id: ontic.handover.scn.flow_never_reaches_old_fleet
  covers:
    - ontic.handover.old_fleet_untouched
  given:
    - "fake ssh, rsync, relay and agents commands on PATH that log every call, and the triage project seeded"
  when:
    - "a test drives the whole flow: save 10 questions, import two files from ~/Downloads, approve a proposed list, finish a fake-extractor run, settle the digest and save a missed question"
  then:
    - "all four logs are empty"
    - "every file read for the archive lies under the tmp ~/Downloads or triage's archive dir"
```

```spec-verification
- kind: tagged_tests
  covers:
    - ontic.handover.tab_shown_with_handover_from
    - ontic.handover.digest_merges
    - ontic.handover.rows_in_order
    - ontic.handover.questions_saved
    - ontic.handover.questions_hidden_until_acceptance
    - ontic.handover.archive_import
    - ontic.handover.sources_approved_once
    - ontic.handover.second_step_starts_run
    - ontic.handover.backfill_row_states
    - ontic.handover.unlisted_board_add_and_retry
    - ontic.handover.digest_links_and_settles
    - ontic.handover.acceptance_waits
    - ontic.handover.missed_question
    - ontic.handover.step_items_on_home
    - ontic.handover.step_skip
    - ontic.handover.sources_on_home
    - ontic.handover.item_opens_row
    - ontic.handover.archive_reader_unredacted
    - ontic.handover.archive_reader_owner_only
    - ontic.handover.archive_reader_file_missing
    - ontic.handover.old_fleet_untouched
```
