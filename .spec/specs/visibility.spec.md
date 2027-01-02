# What agents can see

Agents never get two things from Ontic's tools, the context block or the
handoff: a fact value the owner corrected away and the text of an eval question.
Corrected rows stay in history for the page, and agent reads skip them.
Harness transcripts and the frozen triage-chief archive reach agents as
stored: The owner ruled on 2026-12-06 that the secret redactor goes
(ontic.decision.raw_transcripts), so the readers open the files themselves and
return their text unredacted. Reads stay in scope: an archive tool reads only
its own project's archive, and `conversations.read` only the named session's
own file. Agent-written text passes `secret-scan` before the ledger opens its
transaction, and a found secret is stored redacted, so no secret lands in a
history nobody can edit. A scan that fails writes the text and flags the
change, because the agent already holds that text. Only text drawn from the
frozen archive fails closed (the owner's friction ruling, 2026-12-04), so an old
secret never lands in the ontology. The database keeps pointers to harness
storage, never copies of conversations. Launch keeps the MCP bearer out of argv
and out of the logs.

The spec's Technical Constraints kept a transcript guard on the host, so agents
read transcripts only redacted. The owner's ruling of 2026-12-06 drops that for
Ontic's own readers, and Ontic relies on no guard on their machine. The
page shows them past conversations as stored. Open Question 8 adds that
agents' ontology tools never return a corrected value, because the corrected
value may be the leaked secret. The backfill never sees the acceptance
questions, so its extractors cannot work toward them, and eval sessions get
read-only tools so an eval run cannot write facts the next run cites. The
testability review (04b T9) found that each rule is a negative property across
about 40 tools plus the context block, so per-tool tests miss the next tool
someone adds. One canary sweep driven by the tool registry covers every tool,
the context block and the handoff, and a marker sent through a fake-harness
turn checks that no table keeps conversation text. Stage A2 builds the
screening, B2 the sweep over tools, C1 the sweep over the context block and the
handoff plus launch secrecy, C2 `conversations.read`, E1 the
archive tools and the CANARY-EVAL check for extractors, and V the read-only
eval tool set.

```spec-meta
id: ontic.visibility
kind: policy
status: draft
summary: "No agent receives a retired value or an eval question. Harness transcripts and the frozen archive reach agents as stored, unredacted, and in scope: an archive tool reads only its project's archive and conversations.read only the named session's own file. Every declared agent-writable text field passes secret-scan before the ledger opens its transaction: a finding is stored redacted and flagged, odd output or an unexpected exit writes the text flagged unscreened, a scan cut short twice saves nothing, and archive-derived extractor text is refused on any of them; a draft is never refused and shows the finding on its sign-off object. A canary sweep calls every tool of every seeded definition, plus the context block and the handoff, and fails on CANARY-CORRECTED or CANARY-EVAL; no extractor tool returns the questions and eval sessions get read-only tools. The database holds no message bodies or tool traces: the only free text is screened fact excerpts of at most 280 characters and draft payloads in holds. argv and env are never logged, and the Claude MCP config file is mode 0600."
surface:
  - lib/ontic/secrets.ex
  - lib/ontic/context.ex
decisions:
  - ontic.decision.ledger_transact
  - ontic.decision.facts_with_sources
  - ontic.decision.pointers_not_copies
  - ontic.decision.one_launch_path
  - ontic.decision.extractors_propose
  - ontic.decision.drafts_in_ontic
  - ontic.decision.test_tiers
  - ontic.decision.friction_floor
  - ontic.decision.raw_transcripts
```

```spec-requirements
- id: ontic.visibility.retired_values_hidden
  priority: must
  statement: "No tool response to any agent session, and no context block or handoff built by `Ontic.Context`, contains the value of a fact row with `retired_at` set. A value the owner corrected away stays in its retired row and in `change_rows` for the page, and agent reads return the current value in its place. In the assembled context block, Ontic inserts U+2060 WORD JOINER after the opening bracket of every line that starts with `[Ontic:`, so context text cannot appear as a sender header, and after the `<` of a context tag inside a section, so no fact can end the block. The block and the handoff name only tools the session's version grants (ontic.runtime.session.req.granted_hints), so no hint sends an agent to a read it may not make. A `host_restarted` handoff's deploy receipt (`Ontic.Ops.ShipReceipt.handoff_lines/1`) carries only validated deploy metadata and its derived local log path, never secrets, retired values or cross-domain text."
- id: ontic.visibility.eval_questions_hidden
  priority: must
  statement: "No tool response, context block or handoff contains the text of an eval question, for any session kind. An extractor session never receives a question by any route: no tool its definition grants returns one, and no prompt Ontic sends it carries one."
- id: ontic.visibility.transcripts_as_stored
  priority: must
  statement: "A handoff follows a thread to any login its owner moves it to, and leaves a personal project's turns behind when the thread leaves that project. Text an agent receives from a harness transcript or the frozen archive, through `archive.search`, `archive.read_chunk` or `conversations.read`, is the text the file stores, unredacted (ontic.decision.raw_transcripts). Each read stays in scope: the archive tools open only the files of the calling session's project archive, `conversations.read` opens only the one file the named session's pointer resolves to under the pointer's home, named for that session's own id, and `sources.read` opens no transcript and no archive file."
- id: ontic.visibility.sweep_covers_every_tool
  priority: must
  statement: "The visibility sweep seeds two canaries: a fact corrected away from CANARY-CORRECTED and an eval question holding CANARY-EVAL, beside an archive a started backfill has chunked so the archive tools have records to answer. It reads every seeded definition's tool list from the tool registry when it runs, calls each listed tool at least once with generated arguments, builds each definition's context block and a handoff, and fails naming the tool or block and the canary when any canary appears in a response. A tool added to the registry is swept with no new test."
- id: ontic.visibility.eval_tools_read_only
  priority: must
  statement: "The tool list of an eval session that is no trial with stand-ins (ontic.evals.stand_ins) holds only read tools, whatever the PM's definition grants. It holds none of `ontology.assert`, `ontology.replace`, `ontology.link_artifact`, `ontology.propose_kind`, `ontology.propose_link_kind`, `ontology.report`, `outbox.draft`, `outbox.withdraw`, `bw.create`, `bw.update`, `bw.label`, `workers.start`, `workers.stop`, `workers.message`, `sources.refresh`, `sources.propose_list`, `projects.create`, `projects.update`, `agents.create`, `agents.update`, `agents.restore_version` or `look.set_tokens`. A call to one of them from an eval session returns a not-granted error and writes no `changes` row. An acceptance run on Claude also starts with none of Claude's own tools."
- id: ontic.visibility.agent_text_fields_declared
  priority: must
  statement: "Every string, text or jsonb field of a schema that an agent tool writes is declared either agent-writable or system-only, and a schema check fails naming the table and field when one is neither. The agent-writable set holds at least fact values, fact source excerpts, node names, aliases and props, kind and link-kind labels, source titles, change reasons, pending-item text and receipts, report summaries, agent instructions, draft payloads in holds, fact candidate subjects and values, and the look ask."
- id: ontic.visibility.agent_text_screened
  priority: must
  statement: "An agent tool call that writes a declared agent-writable field passes that field's text through secret-scan before the ledger opens its transaction. A finding stores the field with each found span replaced by [redacted], flags the change, and tells the agent which field was redacted without repeating the text. Non-JSON output or an unexpected exit status writes the text as given, flags the change as unscreened, and tells the agent the field was not screened. A scan killed or timed out twice saves nothing and tells the agent to try again, but for a command it proposes, which waits for the owner as unscreened (ontic.command_routines.req.approval). A backfill extractor's write of text drawn from the triage-chief archive is refused on a finding or a failed screen, with a reason that names the field and never repeats the text, and writes no row and no `changes` row. A draft follows `ontic.outbox.draft_screened_first`. A project thread's title an agent writes (`Ontic.Threads`, unaudited) is screened the same way before it is stored: a finding stores it redacted, and a failed screen saves nothing and asks for a retry."
- id: ontic.visibility.excerpt_capped
  priority: must
  statement: "No `fact_sources` row stores an excerpt longer than 280 characters. Postgres refuses a longer one on every path, including a write inside `Ontic.Ledger.transact/3`, and an excerpt of exactly 280 characters is stored unchanged."
- id: ontic.visibility.no_conversation_copies
  priority: must
  statement: "After a turn ends, no text, varchar or jsonb column of any Ontic table holds text from that turn's messages, replies, tool call arguments or tool results, except a fact excerpt in `fact_sources`, or a draft payload in `holds`. `sessions` and `turns` rows keep ids, times, status, end reason, usage and the pointer to harness storage."
- id: ontic.visibility.launch_secrets_unlogged
  priority: must
  statement: "`Ontic.Runtime.Launch.build/3` puts no MCP bearer token in argv for any of the four harnesses. Nothing Ontic logs while it builds, starts, runs or ends a session contains the argv, the value of an environment variable it passes to the harness, or the bearer token. That holds for a crash report of the session process too, which shows the session's id and status and never its state, its last message or an argument in the stack trace."
- id: ontic.visibility.claude_mcp_config_private
  priority: must
  statement: "The Claude MCP config file that Launch writes under the state root's mcp directory has mode 0600 before the harness starts. Recovery also deletes one that an older release left in a session's workdir. When the file holds the bearer token itself, because the installed Claude does not expand ${ONTIC_MCP_TOKEN} in config files, Ontic deletes it when the session ends, whatever the end reason."
- id: ontic.visibility.thread_scope
  priority: must
  statement: "A project thread's images and shared files stay its own, apart from its PM's canonical chat and its sibling threads. `Ontic.Attachments.scope/1` keys a thread session's images by its domain and thread id, so one thread never reads another's or the canonical chat's. A write to a file under shared/ that another thread of the same PM, or its canonical chat, wrote last carries the replacement notice naming the earlier writer, as a write over another agent's file does; a later session of the same thread replaces its own file with no notice. A thread's since list starts at the last visit to that thread (`Ontic.Context.Since.last_visit/2`), never at a sibling's. A session's context block lists only its own project's other open threads, under `## Active threads`, by title, id, harness and state, and leaves out its own thread and every archived one."
```

```spec-scenarios
- id: ontic.visibility.scn.corrected_value_absent_from_tools
  covers:
    - ontic.visibility.retired_values_hidden
  given:
    - "Zuri Yale's role on triage was 'CANARY-CORRECTED' until the owner corrected it to 'Salesforce poller owner', which retired the old row"
  when:
    - "every tool the chief of staff and Triage PM definitions grant is called with Zuri Yale's node id, the triage project and the retired fact's ref among its arguments"
  then:
    - "no response contains CANARY-CORRECTED"
    - "ontology.facts for Zuri Yale returns 'Salesforce poller owner'"
- id: ontic.visibility.scn.corrected_value_absent_from_context
  covers:
    - ontic.visibility.retired_values_hidden
  given:
    - "the same correction, and a Triage PM session that ended as crashed after reading Zuri Yale's facts"
  when:
    - "Ontic.Context builds the Triage PM's context block for triage and the handoff from the crashed session"
  then:
    - "neither contains CANARY-CORRECTED"
    - "the retired facts row and its change_rows entry still hold CANARY-CORRECTED"
- id: ontic.visibility.scn.eval_question_absent_from_tools
  covers:
    - ontic.visibility.eval_questions_hidden
  given:
    - "triage's 10 eval questions saved, question 3 reading 'What did CANARY-EVAL decide about the poller interval?'"
  when:
    - "every tool of every seeded definition is called with generated arguments, and each definition's context block and a handoff are built"
  then:
    - "no response, context block or handoff contains CANARY-EVAL"
- id: ontic.visibility.scn.extractor_never_prompted_with_questions
  covers:
    - ontic.visibility.eval_questions_hidden
  given:
    - "the same 10 questions saved, the triage source list approved, and a fake harness that records every prompt it receives"
  when:
    - "Backfill.start/1 runs and one ArchiveChunk job drives an extractor session over chunk 0 of a 24-record synthetic archive"
  then:
    - "no prompt the extractor session received contains CANARY-EVAL"
- id: ontic.visibility.scn.archive_reads_as_stored
  covers:
    - ontic.visibility.transcripts_as_stored
  given:
    - "triage's started backfill over an archive whose record 1 reads 'the poller deploy key is ghp_' followed by 36 letters, made in the test, and whose record 2 reads 'Zuri said \"move the poller to 15 minutes\"'"
  when:
    - "an extractor session calls archive.read_chunk for chunk 0, archive.search for 'Deploy KEY' and archive.search for 'SAID \"move'"
  then:
    - "the page holds both records' text exactly as stored, the key included"
    - "the first search answers record 1 with the key, and the second answers record 2"
- id: ontic.visibility.scn.reads_stay_in_scope
  covers:
    - ontic.visibility.transcripts_as_stored
  given:
    - "triage's started backfill over its archive, and an ops project with its own archive whose one record reads 'OTHER-ARCHIVE, the poller too'"
    - "a past Claude session whose pointer's store names another session's JSONL under the same profile home"
  when:
    - "a triage extractor session and an ops extractor session call archive.search for 'poller', the ops session calls archive.read_chunk for chunk 0, and a Triage PM session calls conversations.read for the past session"
  then:
    - "the triage search holds nothing from ops' archive, the ops search answers only its OTHER-ARCHIVE record, and the ops read_chunk is refused because ops' backfill has not started"
    - "conversations.read answers only from the file named for the session's own id, and says Claude no longer has the transcript while that file is missing, never the other session's text"
- id: ontic.visibility.scn.probe_tool_caught
  covers:
    - ontic.visibility.sweep_covers_every_tool
  given:
    - "a test-only tool probe.leak registered and granted to the Triage PM, which returns the stored value of any fact ref it receives, retired or not"
  when:
    - "the sweep runs with no change to its own test code"
  then:
    - "it fails and names probe.leak and CANARY-CORRECTED"
- id: ontic.visibility.scn.sweep_calls_every_granted_tool
  covers:
    - ontic.visibility.sweep_covers_every_tool
  given:
    - "the seeded chief of staff, Triage PM, Worker template and Backfill extractor definitions, and a registry wrapper that records each call"
  when:
    - "the sweep runs on the current build"
  then:
    - "every tool each definition grants was called at least once"
    - "the sweep passes"
- id: ontic.visibility.scn.eval_tool_list_read_only
  covers:
    - ontic.visibility.eval_tools_read_only
  given:
    - "the Triage PM's definition, which grants ontology.search, ontology.assert, outbox.draft, bw.list and bw.create"
  when:
    - "Evals.run/2 starts an eval session for triage on the fake harness and the session lists its tools over /mcp"
  then:
    - "the list contains ontology.search and bw.list"
    - "the list contains none of ontology.assert, outbox.draft and bw.create"
- id: ontic.visibility.scn.eval_write_call_refused
  covers:
    - ontic.visibility.eval_tools_read_only
  given:
    - "that eval session"
  when:
    - "it calls ontology.assert over /mcp with Zuri Yale as subject, the predicate role and the value 'poller owner'"
  then:
    - "the call returns a not-granted error"
    - "the facts and changes tables gain no row"
- id: ontic.visibility.scn.unclassified_field_fails
  covers:
    - ontic.visibility.agent_text_fields_declared
  given:
    - "a probe schema written by an agent tool, with a text field notes that is declared neither agent-writable nor system-only"
  when:
    - "the field declaration check runs"
  then:
    - "it fails and names the probe table and notes"
- id: ontic.visibility.scn.known_fields_agent_writable
  covers:
    - ontic.visibility.agent_text_fields_declared
  given:
    - "the schemas as of stage V"
  when:
    - "the field declaration check runs"
  then:
    - "it passes"
    - "the agent-writable set includes facts.value_text, fact_sources.excerpt, nodes.name, nodes.aliases, nodes.props, kinds.label, sources.title, changes.reason, pending_items.receipt, agent_versions.instructions and holds.payload"
- id: ontic.visibility.scn.token_in_instructions_redacted
  covers:
    - ontic.visibility.agent_text_screened
  given:
    - "a fake secret-scan on PATH that reports a finding for any text containing ghp_ and a clean JSON verdict otherwise"
  when:
    - "the chief of staff calls agents.update on the Triage PM with instructions ending 'use ghp_' followed by 36 letters"
  then:
    - "the call succeeds and names instructions as redacted"
    - "the new agent version's instructions end 'use [redacted]', and no row and no answer contains the token"
    - "the change is flagged redacted for instructions"
- id: ontic.visibility.scn.token_in_draft_flagged
  covers:
    - ontic.visibility.agent_text_screened
  given:
    - "the same fake secret-scan"
  when:
    - "the Triage PM calls outbox.draft with a Slack reply to Zuri whose text holds the same token"
  then:
    - "the call succeeds, and the draft hold's sign-off object names a possible secret in the payload"
- id: ontic.visibility.scn.token_in_candidate_refused
  covers:
    - ontic.visibility.agent_text_screened
  given:
    - "the same fake secret-scan"
  when:
    - "an archive extractor session writes a fact candidate drawn from the triage-chief archive whose value holds the token"
  then:
    - "the write returns a refusal naming the value"
    - "fact_candidates gains no row"
- id: ontic.visibility.scn.non_json_output_writes_flagged
  covers:
    - ontic.visibility.agent_text_screened
  given:
    - "a fake secret-scan that prints 'Traceback (most recent call last)' and exits 1"
  when:
    - "the Triage PM calls ontology.assert for Zuri Yale's role with the excerpt 'Zuri owns the poller'"
  then:
    - "the call succeeds and tells the agent the excerpt was not screened, without repeating it"
    - "the fact and its source exist, and the change is flagged unscreened for the excerpt"
- id: ontic.visibility.scn.unexpected_exit_writes_flagged
  covers:
    - ontic.visibility.agent_text_screened
  given:
    - "a fake secret-scan that prints a clean JSON verdict and exits 2"
  when:
    - "the Triage PM calls ontology.report with the summary 'Added Zuri Yale as a stakeholder'"
  then:
    - "the report pending item exists, and the change is flagged unscreened for the summary"
- id: ontic.visibility.scn.timeout_writes_flagged
  covers:
    - ontic.visibility.agent_text_screened
  given:
    - "a fake secret-scan that never answers"
  when:
    - "the chief of staff calls projects.update to rename triage to 'Triage ops'"
  then:
    - "once the screen times out twice, the call answers that nothing was saved, the project keeps its name and no change is written"
- id: ontic.visibility.scn.long_excerpt_refused
  covers:
    - ontic.visibility.excerpt_capped
  given:
    - "a fact about Zuri Yale and an excerpt of 281 characters"
  when:
    - "a function inside Ontic.Ledger.transact/3 inserts a fact_sources row with that excerpt"
  then:
    - "Postgres raises a check violation"
    - "no fact_sources row and no changes row persists"
- id: ontic.visibility.scn.full_length_excerpt_kept
  covers:
    - ontic.visibility.excerpt_capped
  given:
    - "the same fact and an excerpt of exactly 280 characters"
  when:
    - "Ontology.assert adds it as the excerpt of a Slack source"
  then:
    - "the stored excerpt equals the 280 characters sent"
- id: ontic.visibility.scn.turn_text_not_stored
  covers:
    - ontic.visibility.no_conversation_copies
  given:
    - "an idle Triage PM chat session on the fake harness"
  when:
    - "the owner sends 'Where is CANARY-BODY-IN?'"
    - "the fake harness emits a Read tool call on /tmp/notes/CANARY-TRACE.md whose result is 'CANARY-TRACE', then the reply 'CANARY-BODY-OUT', then ends the turn"
  then:
    - "a scan of every text, varchar and jsonb column of every table in ontic_test finds none of CANARY-BODY-IN, CANARY-TRACE and CANARY-BODY-OUT"
    - "the session's turns rows hold seq, times, stop reason and usage, and its sessions row holds the pointer to the harness session"
- id: ontic.visibility.scn.no_token_in_argv
  covers:
    - ontic.visibility.launch_secrets_unlogged
  given:
    - "a session whose MCP bearer token is tok-7f3a9c"
  when:
    - "Launch.build/3 runs for Claude, Codex, Antigravity and Grok"
  then:
    - "no argv element of any of the four contains tok-7f3a9c"
    - "each env carries it as ONTIC_MCP_TOKEN"
- id: ontic.visibility.scn.session_logs_clean
  covers:
    - ontic.visibility.launch_secrets_unlogged
  given:
    - "a profile env entry EXAMPLE_PROFILE_VAR=env-secret-51d2, the bearer tok-7f3a9c and Logger at debug level"
  when:
    - "start_session/2 starts a Claude session on the fake harness, it runs one turn, and the harness exits with status 1"
  then:
    - "the captured log holds neither env-secret-51d2 nor tok-7f3a9c"
    - "no captured line contains --strict-mcp-config"
- id: ontic.visibility.scn.config_file_mode
  covers:
    - ontic.visibility.claude_mcp_config_private
  given:
    - "a Claude session on triage whose workdir sits under the test state root"
  when:
    - "Launch writes the session's MCP config file"
  then:
    - "the file's mode is 0600 before the harness process starts"
- id: ontic.visibility.scn.inline_token_config_deleted
  covers:
    - ontic.visibility.claude_mcp_config_private
  given:
    - "a Claude session whose MCP config file holds the bearer tok-7f3a9c because env expansion is off"
  when:
    - "the session ends as crashed"
  then:
    - "the config file no longer exists"
```

```spec-verification
- kind: tagged_tests
  covers:
    - ontic.visibility.retired_values_hidden
    - ontic.visibility.eval_questions_hidden
    - ontic.visibility.transcripts_as_stored
    - ontic.visibility.sweep_covers_every_tool
    - ontic.visibility.eval_tools_read_only
    - ontic.visibility.agent_text_fields_declared
    - ontic.visibility.agent_text_screened
    - ontic.visibility.excerpt_capped
    - ontic.visibility.no_conversation_copies
    - ontic.visibility.launch_secrets_unlogged
    - ontic.visibility.claude_mcp_config_private
    - ontic.visibility.thread_scope
```
