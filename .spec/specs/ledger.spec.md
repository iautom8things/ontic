# Ledger: one audited change per write

Every write to an audited table goes through `Ontic.Ledger.transact/3`. When
an agent or a backfill extractor writes, the call first screens the
agent-writable text through `Ontic.Secrets`; the owner's own writes skip the
screen. It then opens one transaction, inserts one `changes` row and runs the
caller's writes under that change's id. Postgres triggers refuse any write that
skips the ledger and keep each row's old values in `change_rows`. After the
commit, `Ontic.Repo.after_commit/1` tells `Ontic.Ledger.Listener`, which
turns the change into page broadcasts.

The spec asks for an audit log and history of every change, including project
and agent definitions: who or what made it, when, and from which source. This
subject makes that history impossible to skip from app code, from another VM or
from psql. It keeps found secrets out of a history that can never be edited by
storing them redacted, flags text it could not screen instead of blocking the
write, and refuses only archive-derived backfill text it cannot clear, which
keeps old secrets from agents (the owner's friction ruling, 2026-12-04). It lets a
page show only what committed. Stage A2 builds the
tables, triggers, grants, `transact/3`, the listener and `Ontic.Secrets`.
Stage B1 puts the ontology, project, agent, pending-item and hold tables under
the same triggers.

```spec-meta
id: ontic.ledger
kind: module
status: draft
summary: "Every write to an audited table goes through Ontic.Ledger.transact/3. For agent and backfill actors it screens declared agent-writable text through Ontic.Secrets before opening the transaction: a finding is stored as [redacted] and flags the change, a screen with no verdict writes the text and flags the change as unscreened, an unfinished scan refuses the write, and archive-derived backfill text is refused on any of them; the owner's writes skip the screen. It sets a transaction-local ontic.change_id and restores the previous value on exit, and refuses nesting unless the caller passes within:. Triggers refuse a write without a change id and refuse deletes; changes is insert-only; agent_versions and look_versions refuse UPDATE; an AFTER trigger writes change_rows with the old row and project_id, leaving out holds.payload. Broadcasts come only from Ontic.Ledger.Listener after the outermost commit, so a rolled-back change reaches no page. A commit from outside the running app is not announced. A ledgered write followed by a raw insert in the same test must raise."
surface:
  - lib/ontic/ledger.ex
  - lib/ontic/ledger/change.ex
  - lib/ontic/ledger/listener.ex
  - lib/ontic/ledger/triggers.ex
  - lib/ontic/repo.ex
  - lib/ontic/secrets.ex
decisions:
  - ontic.decision.postgres
  - ontic.decision.ledger_transact
  - ontic.decision.pointers_not_copies
  - ontic.decision.test_tiers
  - ontic.decision.friction_floor
```

```spec-requirements
- id: ontic.ledger.one_change_per_write
  priority: must
  statement: "A successful `Ontic.Ledger.transact/3` (`transact/4` with options) writes exactly one `changes` row, carrying the actor kind (owner, agent, remote_agent, system or backfill), the actor id, the session and turn for an agent actor, and the reason, and returns `{:ok, {change, result}}`. When the caller's function returns `{:error, reason}` or raises, nothing it wrote persists and no `changes` row remains. A `:before` function runs after the screen and before the transaction opens, and an error from it writes nothing. An owner's change with no explicit id has the actor id owner."
- id: ontic.ledger.remote_agent_actor
  priority: must
  statement: "An agent on another of the owner's machines writes here as the actor `{:remote_agent, peer, agent_ref, session_id, domain}`, its domain work or personal from the peer key that matched (ontic.workers.remote_callers). Its change stores actor kind remote_agent, actor id `<peer>/<agent_ref>` and that machine's session id (nil when it is not a UUID) with no turn, and Postgres's `changes_actor_kind` check takes remote_agent while `changes_agent_session` still binds only local agent changes. `transact/4` screens a remote agent's reason and texts through `Ontic.Secrets` exactly as it screens a local agent's. Any other shape is not an actor and raises."
- id: ontic.ledger.screens_before_transaction
  priority: must
  statement: "When the actor is an agent or a backfill extractor, `transact/3` passes the change reason and every declared agent-writable text field of the rows it will write, given to it in `texts:`, through `Ontic.Secrets` in one call before it opens a database transaction. A caller whose reason is Ontic's own words with no agent text, such as a draft's 'Drafted a Slack reply', passes `screen_reason: false` and the reason skips the screen. The owner's writes, such as Confirm, Correct and look edits, are not screened. A finding stores each found span as [redacted] (`Ontic.Secrets.redact/2`), writes the rest, and flags the change as redacted with the field names. A screen that ends with no verdict (odd output, an unexpected exit) writes the text as given and flags the change as unscreened with the field names. A scan that returns an unfinished result refuses the call, since unscreened text in an append-only table cannot be taken back: it returns `{:error, {:screen_unfinished, fields, why}}`, opens no transaction, and writes no `changes` row and no audited row. Scans that run at the same time never leave a write unscreened. When the caller marks the write as archive-derived with `archive: true` (the backfill's archive extractor), a finding or a failed screen refuses the call instead: it returns `{:error, {:archive_text_refused, fields, why}}` naming the field, opens no transaction, and writes no `changes` row and no audited row. A flag never holds the screened text."
- id: ontic.ledger.secrets_fail_closed
  priority: must
  statement: "`Ontic.Secrets` returns clean only when `secret-scan scan --json` returns a JSON verdict with no finding. A finding returns the findings with their spans. Non-JSON output or an unexpected exit status returns a failure with a reason an agent can read. A scan reported as killed by SIGHUP runs once more because erlexec can report some clean exits that way when several scans end together. Another signal, a second SIGHUP, or no answer within the timeout returns `{:error, {:unfinished, reason}}`. A timeout stops the scan and its subprocesses. No result or reason ever contains the screened text. Callers decide what a finding or a failure does; only archive-derived text treats both as a refusal."
- id: ontic.ledger.change_id_scoped_to_call
  priority: must
  statement: "While the caller's function runs, the transaction-local setting `ontic.change_id` holds the new change's id. When `transact/3` returns or raises, the setting holds the value it had before the call, or the empty string when it had none, including inside an enclosing transaction or the SQL sandbox. On a SQLite build the one row of `current_change` stands in for the setting, with null for none."
- id: ontic.ledger.nesting_refused
  priority: must
  statement: "A `transact/3` call made while another `transact/3` runs in the same process raises and writes nothing, unless it passes `within:` with the outer change. With `within:`, the inner call's rows are recorded under the outer change's id."
- id: ontic.ledger.database_refuses_unledgered_writes
  priority: must
  statement: "Postgres refuses an INSERT or UPDATE on an audited table while `ontic.change_id` is unset or empty, and refuses every DELETE on an audited table, whichever connection, role or VM sends it. In one test body, a write through `transact/3` followed by a raw `Repo.insert` into an audited table raises on the raw insert. SQLite refuses the same writes with the same words."
- id: ontic.ledger.audited_tables_carry_triggers
  priority: must
  statement: "Every table on the ledger's audited list carries both the require-change trigger and the `change_rows` trigger. Once B1 lands, the list holds at least facts, fact_sources, nodes, sources, kinds, link_kinds, conflicts, projects, agents, agent_versions, look_tokens, look_versions, pending_items and holds. A schema check over the database's triggers (`Ontic.Ledger.check_triggers/1` over `Ontic.Ledger.audited_tables/0`, the schemas declared with `use Ontic.Ledger.Schema`) fails and names the table when any listed table lacks either trigger."
- id: ontic.ledger.history_is_append_only
  priority: must
  statement: "`changes` accepts INSERT only: an UPDATE or DELETE on it raises. `agent_versions` and `look_versions` refuse UPDATE as well as DELETE, even with a change id set. `change_rows` refuses DELETE, and each UPDATE but the one of `ontic.ledger.old_lists_leave`."
- id: ontic.ledger.old_lists_leave
  priority: must
  statement: "Once, at night, `Ontic.Ledger.OldLists.run/1` takes `items` out of the old values of the `backfill_chunks` entries that `change_rows` got before December 27, 2026. Both databases allow an UPDATE of `change_rows` that does exactly this to such an entry and changes no other column or value. Each entry stays. It asks at 05:05, 05:35, 06:05 and 06:35 host local time and runs when no agent works, Ontic runs for an hour, no update is under way and the disks have three times the size of the database free. It first writes the backup before-history-lists and reads all of it back, and a failed one leaves the history as it was. That backup is never made anew or deleted by Ontic. It changes the entries of 10 chunks at a time. One that stops goes on the next night. A machine without such entries makes no backup."
- id: ontic.ledger.app_role_cannot_erase
  priority: must
  statement: "The `ontic_app` role holds no UPDATE, DELETE or TRUNCATE privilege on `changes` and no DELETE or TRUNCATE privilege on any audited table, and of `change_rows` it may update `old` alone, so the runtime cannot erase history through a statement that row triggers do not see. A SQLite build has no roles, and SQLite has no TRUNCATE."
- id: ontic.ledger.change_rows_keep_old_values
  priority: must
  statement: "Each INSERT or UPDATE on an audited table writes one `change_rows` row with the change id from `ontic.change_id`, the table name, the row id, the operation, the row's values from before the write as jsonb (null for an insert) and the row's project_id. The old values recorded for a `holds` row never include `payload`. A boolean, a map, a list and a generated column read back from the old values as JSON of their own type on Postgres and on SQLite."
- id: ontic.ledger.history_in_order
  priority: must
  statement: "Each `change_rows` row carries a later time than its change and than the row written before it, so undo and past-state reads can order history by time. SQLite's clock has milliseconds, so there the trigger adds a microsecond to the last row's time when the clock has not moved on. `Ontic.Ledger.record!/1` writes the row of a table with no trigger and gives it such a time too."
- id: ontic.ledger.broadcast_only_after_commit
  priority: must
  statement: "Page broadcasts of ledger changes come only from `Ontic.Ledger.Listener`. `transact/3` queues its change id with `Ontic.Repo.after_commit/1`, which sends it to the listener once, when Ecto reports the commit of the process's outermost transaction. A rollback, a raise or a failed commit sends nothing, then or with a later commit. The listener reads the change with `Ontic.Ledger.notice/1` and broadcasts its change id, the tables it touched and its project ids on `look`, `project:<id>`, `attention` or the list topic its tables declare. `transact/3` broadcasts nothing itself. A commit from another OS process (psql, a migration, `bin/ontic eval`, another VM) is not announced: caches load it when the listener next starts and a page reads it when it next loads. The deferred trigger on `changes` still sends `pg_notify` for an older release, and nothing in this one listens. Its notice reads a change's rows with a plan made for that change's id, so after one change of 20,000 rows and ANALYZE a one-row commit's notice still reads only its own rows."
- id: ontic.ledger.notice_failure_contained
  priority: must
  statement: "A change notice that cannot be sent is logged, the caller keeps its result and the next commit still sends. A notice that raises in the listener is logged and tried once more after a second while the ones behind it go out. A second raise crashes the listener, which restarts with the look, spaces and settings caches reloaded and pending policy corrections sent again."
```

```spec-scenarios
- id: ontic.ledger.scn.agent_change_recorded
  covers:
    - ontic.ledger.one_change_per_write
  given:
    - "the actor {:agent, agent_a, session_s, 3} and the reason 'add Zuri as a triage stakeholder'"
  when:
    - "transact/3 runs a function that inserts one fact and returns {:ok, fact}"
  then:
    - "exactly one changes row exists for the call, with actor_kind agent, actor_id agent_a, session_id session_s, turn_seq 3 and that reason"
    - "the call returns {:ok, {change, fact}}"
- id: ontic.ledger.scn.error_leaves_nothing
  covers:
    - ontic.ledger.one_change_per_write
  given:
    - "the actor {:system, :ops} and empty nodes and changes tables"
  when:
    - "transact/3 runs a function that inserts a node named 'Salesforce poller' and returns {:error, :conflict}"
  then:
    - "the call returns {:error, :conflict}"
    - "the nodes and changes tables are still empty"
- id: ontic.ledger.scn.secret_in_excerpt_redacted
  covers:
    - ontic.ledger.screens_before_transaction
  given:
    - "a fake Ontic.Secrets that reports a finding for the marker SCREEN-ME and records whether a database transaction was open when it ran"
  when:
    - "an agent actor calls transact/3 to insert a fact whose excerpt is 'token SCREEN-ME from the standup notes'"
  then:
    - "the call succeeds and the fact's excerpt reads 'token [redacted] from the standup notes'"
    - "the fake recorded no open transaction"
    - "the changes row is flagged redacted for the excerpt field and holds no SCREEN-ME"
- id: ontic.ledger.scn.archive_text_refused
  covers:
    - ontic.ledger.screens_before_transaction
  given:
    - "the same fake Ontic.Secrets"
  when:
    - "a backfill extractor calls transact/3 marked archive-derived to insert a fact candidate whose value holds SCREEN-ME"
  then:
    - "the call returns an error naming the value field"
    - "the fact_candidates and changes tables gain no row"
- id: ontic.ledger.scn.owner_write_not_screened
  covers:
    - ontic.ledger.screens_before_transaction
  given:
    - "a fake secret-scan on PATH that records each call and never answers"
  when:
    - "the owner corrects a fact's value to 'Zuri owns the poller' through transact/3, then an agent actor calls transact/3 with the reason 'renamed the project'"
  then:
    - "the owner's change commits at once with no flag, and the fake recorded no call for it"
    - "the agent's call is refused when the first scan times out, naming the reason field, and writes no change"
- id: ontic.ledger.scn.non_json_output_fails
  covers:
    - ontic.ledger.secrets_fail_closed
  given:
    - "a fake secret-scan on PATH that prints 'Traceback (most recent call last)' and exits 1"
  when:
    - "Ontic.Secrets screens 'triage standup moved to 10:00'"
  then:
    - "it returns a failure with a readable reason"
    - "the reason does not contain 'triage standup moved to 10:00'"
- id: ontic.ledger.scn.timeout_fails
  covers:
    - ontic.ledger.secrets_fail_closed
  given:
    - "a fake secret-scan on PATH that never answers"
  when:
    - "Ontic.Secrets screens 'Zuri owns the poller'"
  then:
    - "it runs the scan once more and returns an unfinished failure naming the timeout"
- id: ontic.ledger.scn.killed_scan_runs_again
  covers:
    - ontic.ledger.secrets_fail_closed
    - ontic.ledger.screens_before_transaction
  given:
    - "a fake secret-scan on PATH that dies by SIGHUP on its first run and answers clean after"
  when:
    - "an agent actor calls transact/3 with the reason 'renamed the project'"
  then:
    - "secret-scan ran twice, and the change commits with no redacted or unscreened field"
- id: ontic.ledger.scn.concurrent_writers_screened
  covers:
    - ontic.ledger.screens_before_transaction
  given:
    - "the :concurrency suite, with the fake secret-scan answering clean through erlexec"
  when:
    - "10 writers commit 500 agent changes at once"
  then:
    - "every change commits, and none is flagged unscreened"
- id: ontic.ledger.scn.clean_verdict_passes
  covers:
    - ontic.ledger.secrets_fail_closed
  given:
    - "a fake secret-scan on PATH that prints a JSON verdict with no findings and exits 0"
  when:
    - "Ontic.Secrets screens 'Zuri owns the poller'"
  then:
    - "the text passes"
- id: ontic.ledger.scn.setting_cleared_in_sandbox
  covers:
    - ontic.ledger.change_id_scoped_to_call
  given:
    - "a sandboxed test in which current_setting('ontic.change_id', true) is empty"
  when:
    - "transact/3 commits a look token write and returns"
  then:
    - "current_setting('ontic.change_id', true) is empty again"
- id: ontic.ledger.scn.setting_cleared_after_raise
  covers:
    - ontic.ledger.change_id_scoped_to_call
  given:
    - "a sandboxed test in which current_setting('ontic.change_id', true) is empty"
  when:
    - "transact/3 runs a function that inserts a node and raises RuntimeError"
  then:
    - "the RuntimeError reaches the caller"
    - "the node is absent and current_setting('ontic.change_id', true) is empty"
- id: ontic.ledger.scn.nested_call_raises
  covers:
    - ontic.ledger.nesting_refused
  given:
    - "a transact/3 call for change C1 whose function has inserted a fact"
  when:
    - "the function calls transact/3 again without within:"
  then:
    - "the inner call raises"
    - "neither the fact nor any changes row persists"
- id: ontic.ledger.scn.within_outer_change
  covers:
    - ontic.ledger.nesting_refused
  given:
    - "a transact/3 call for change C1 that updates the triage project's name"
  when:
    - "its function calls transact/3 with within: C1 to insert a pending item"
  then:
    - "both calls succeed"
    - "the change_rows rows for the project and the pending item both carry C1's id"
- id: ontic.ledger.scn.bypass_after_ledger_raises
  covers:
    - ontic.ledger.database_refuses_unledgered_writes
  given:
    - "one test body that has already written a fact through transact/3"
  when:
    - "the same test calls Repo.insert for a node without transact/3"
  then:
    - "the insert raises a Postgrex error naming nodes and a missing change record"
- id: ontic.ledger.scn.delete_refused
  covers:
    - ontic.ledger.database_refuses_unledgered_writes
  given:
    - "a fact committed through transact/3"
  when:
    - "a separate connection sets ontic.change_id to a valid change id and runs DELETE FROM facts for that fact"
  then:
    - "Postgres raises that facts is append-only"
    - "the fact remains"
- id: ontic.ledger.scn.missing_trigger_fails_check
  covers:
    - ontic.ledger.audited_tables_carry_triggers
  given:
    - "the audited list names a probe table that has the require-change trigger and no change_rows trigger"
  when:
    - "the pg_trigger schema check runs"
  then:
    - "it fails and names the probe table and the missing change_rows trigger"
- id: ontic.ledger.scn.b1_tables_guarded
  covers:
    - ontic.ledger.audited_tables_carry_triggers
  given:
    - "the test database migrated through B1"
  when:
    - "the pg_trigger schema check runs over the audited list"
  then:
    - "it passes for all 14 named tables"
- id: ontic.ledger.scn.changes_update_refused
  covers:
    - ontic.ledger.history_is_append_only
  given:
    - "a committed changes row with the reason 'correct the role of Zuri'"
  when:
    - "a transact/3 function runs UPDATE changes SET reason = 'edited' for that row"
  then:
    - "Postgres raises"
    - "the row's reason is still 'correct the role of Zuri'"
- id: ontic.ledger.scn.look_version_update_refused
  covers:
    - ontic.ledger.history_is_append_only
  given:
    - "look_versions holding v1 and v2"
  when:
    - "a transact/3 function runs an UPDATE on v1"
  then:
    - "Postgres raises and v1 is unchanged"
- id: ontic.ledger.scn.app_role_privileges
  covers:
    - ontic.ledger.app_role_cannot_erase
  given:
    - "a database migrated by ontic_owner with the ontic_app role granted"
  when:
    - "has_table_privilege is queried for ontic_app on changes with UPDATE, DELETE and TRUNCATE, and on facts and holds with DELETE and TRUNCATE"
  then:
    - "every answer is false"
- id: ontic.ledger.scn.update_keeps_old_fact
  covers:
    - ontic.ledger.change_rows_keep_old_values
  given:
    - "a fact in project P with status current, inserted under change C1"
  when:
    - "change C2 sets its status to retired"
  then:
    - "the change_rows row for C1 has op INSERT, table_name facts and a null old value"
    - "the change_rows row for C2 has op UPDATE, table_name facts, project_id P and old values with status current"
- id: ontic.ledger.scn.hold_payload_left_out
  covers:
    - ontic.ledger.change_rows_keep_old_values
  given:
    - "a hold in project P with status waiting and a Slack reply draft in payload"
  when:
    - "change C3 sets the hold's status to approved"
  then:
    - "the change_rows row for C3 has old status waiting, project_id P and no payload key"
- id: ontic.ledger.scn.commit_from_other_connection
  covers:
    - ontic.ledger.broadcast_only_after_commit
    - ontic.ledger.notice_failure_contained
  given:
    - "the listener running outside the SQL sandbox and a process subscribed to the look topic"
    - "a separate Postgrex connection, not the Repo pool, that committed a new look version"
  when:
    - "the listener is killed and restarts, and transact/3 then commits a look_tokens update"
  then:
    - "the look cache holds the version the other connection committed"
    - "the first broadcast the subscriber receives carries the id of the transact/3 change, with look_tokens the table touched"
- id: ontic.ledger.scn.rollback_never_broadcast
  covers:
    - ontic.ledger.broadcast_only_after_commit
  given:
    - "the listener running outside the SQL sandbox and a process subscribed to project:P"
  when:
    - "transact/3 runs a function that inserts a fact in project P and returns {:error, :abandoned}"
  then:
    - "the subscriber receives no broadcast for that change within 2 seconds"
```

```spec-verification
- kind: tagged_tests
  covers:
    - ontic.ledger.one_change_per_write
    - ontic.ledger.remote_agent_actor
    - ontic.ledger.screens_before_transaction
    - ontic.ledger.secrets_fail_closed
    - ontic.ledger.change_id_scoped_to_call
    - ontic.ledger.nesting_refused
    - ontic.ledger.database_refuses_unledgered_writes
    - ontic.ledger.audited_tables_carry_triggers
    - ontic.ledger.history_is_append_only
    - ontic.ledger.old_lists_leave
    - ontic.ledger.app_role_cannot_erase
    - ontic.ledger.change_rows_keep_old_values
    - ontic.ledger.history_in_order
    - ontic.ledger.broadcast_only_after_commit
    - ontic.ledger.notice_failure_contained
```
