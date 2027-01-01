# Home: the morning check

Home is the page at /, with no thread. `Ontic.Attention` gathers what waits on
the owner from five sources: mcpd cards from the poller, pending items and holds
from ledger broadcasts, bw tickets labeled `needs-owner` or `human` on the
configured boards, turns that ended on a quota or an expired login, and agent
states. Unread Slack messages wait in Slack and are no row on Home.
`Ontic.Jobs.AttentionRefresh` checks bw every five minutes and when Home opens. It reads
only stale sources while a signed-in page is connected. `Ontic.Attention`
broadcasts changes to the results on `attention`. Home shows
the morning lead line, the Waiting on you index, whose rows open their
objects in place, and Your agents. A labeled ticket asks nothing that can be
answered in place, so it stands in a quiet list of its own and counts nowhere.
Settling one writes an `attention_acks` row through the ledger, keyed by kind,
key and newest marker.
`Ontic.Jobs.SharedSync` syncs every board that was synced before with its remote every five
minutes. A board that fails waits longer each time, up to an hour.
`status.waiting` gives the lead line its backlog figure, and the page title carries the count.

Home answers "what's going on, does anything need me?".
Operator job steps 1, 2 and 9 put that on their phone: see what waits, clear each
item, and retry a quota-ended turn on another allowed profile. Target 2, as Q2
amended it, is one tap per item, except prod-target mcpd cards, which also take
the short name, and a morning of 10 or fewer items cleared from the phone in
under 2 minutes. This subject holds the parts that target depends on: a failing
source names itself instead of showing an empty list, a settled ticket
stays settled until it is labeled again (04e H1), each one-tap kind has its
action on the index row or the collapsed object (04e H2, M3), and tripwires 2
and 3 get an owner on the lead line (04e M8, H7). Reading 5 decides what a
thumbs up confirms. The refresh only reads, so watching sources stays a Next
item (04c boundary 1). Stage D2 builds `Ontic.Attention`, the refresh job, the
lead line, the home objects and the playwright-cli run at 390 x 844 (04e H3).
Stage X step 4 is the owner's own timed pass on the phone against their real list,
or the seeded list when their holds fewer than 5 items.

```spec-meta
id: ontic.attention
kind: workflow
status: draft
summary: "Ontic.Attention assembles its sources: mcpd cards, pending items and holds, quota-ended turns and agent states. A failing source shows a lamp naming it and disables its buttons; rows read \"checked N min ago\"; the refresh never writes facts. attention_acks go through the ledger keyed by kind, key and newest marker, so a Slack or bw row stays settled until a newer message or relabel. Index rows carry the primary action for one-tap kinds and open their objects in their own place, so each item shows once; a bw ticket labeled needs-owner or human on the configured boards stands in a quiet list of its own, outside Decide and the count, with Open, Ask its agent what it needs and Take my label off; sign-off objects list cited facts with \"Approve and confirm N facts\"; a report thumbs up confirms its facts while the digest thumbs up settles only the digest; the quota object offers Retry on each allowed profile, most headroom first. status.waiting counts pending items and holds; the lead line flags more than 20 older than 3 days with the age breakdown by kind and files nothing. Settings names any harness with uncited answers. The title shows the count. A morning of 10 or fewer items clears from the phone in under 2 minutes, one tap each, except prod-target mcpd cards, which also take the short name."
surface:
  - lib/ontic/attention.ex
  - lib/ontic/pending.ex
  - lib/ontic/pending/item.ex
  - lib/ontic/attention/ack.ex
  - lib/ontic/attention/quota_ack.ex
  - lib/ontic/attention/bw.ex
  - lib/ontic/bw/store.ex
  - lib/ontic/bw/watcher.ex
  - lib/ontic/bw/boards.ex
  - lib/ontic/bw/board_server.ex
  - lib/ontic/bw/auto_sync.ex
  - lib/ontic/jobs/shared_sync.ex
  - lib/ontic/attention/row.ex
  - lib/ontic/attention/left_waiting.ex
  - lib/ontic/jobs/left_waiting.ex
  - lib/ontic/turns/waits.ex
  - lib/ontic/attention/commands.ex
  - lib/ontic/attention/shared.ex
  - lib/ontic/bw/audience.ex
  - lib/ontic/holds/tickets.ex
  - lib/ontic/jobs/ticket_answer.ex
  - lib/ontic/attention/store.ex
  - lib/ontic/ops/restarted.ex
  - lib/ontic/jobs/attention_refresh.ex
  - lib/ontic/canary.ex
  - lib/ontic/workers.ex
  - lib/ontic_web/live/workers_live.ex
  - lib/ontic_web/components/thread_components.ex
  - lib/ontic_web/telemetry.ex
  - lib/ontic_web/live/thread_live/home.ex
  - lib/ontic_web/components/home_ops_components.ex
  - lib/ontic/tools/status.ex
  - lib/ontic_web/components/object_components.ex
  - lib/ontic/fleet/remote.ex
  - lib/ontic_web/peer/operator_controller.ex
  - lib/ontic_web/peer/card_asks_controller.ex
  - lib/ontic_web/peer/draft_controller.ex
  - lib/ontic_web/components/card_chat.ex
  - lib/ontic/cards/ask.ex
  - lib/ontic/cards/asks.ex
  - lib/ontic/cards/model.ex
  - lib/ontic/cards/place.ex
  - lib/ontic/cards/reads.ex
decisions:
  - ontic.decision.ledger_transact
  - ontic.decision.pointers_not_copies
  - ontic.decision.drafts_in_ontic
  - ontic.decision.deny_and_hold
  - ontic.decision.fact_confirmation
  - ontic.decision.domain_rule
  - ontic.decision.one_launch_path
  - ontic.decision.one_tap_target
  - ontic.decision.test_tiers
  - ontic.decision.friction_floor
```

```spec-requirements
- id: ontic.attention.message_loop
  priority: must
  statement: "Ten peer inbox deliveries between the same two sessions within ten minutes open one message_loop item, whichever direction each delivery went. Across two machines the machine that takes a message counts, for its session and the other machine's session, the inbox rows that session sent here and the outbox rows this session sent back to it that the other machine took, and opens one item at ten, naming the other agent with its machine. The item leads with the count and time window, names both agents, links to both threads with their marks (only this machine's thread for a pair across machines), and settles like another note. It says messages are still going through. Further deliveries leave the open item alone."
- id: ontic.attention.six_sources
  priority: must
  statement: "The Waiting on you index and Your agents each start with at most 25 rows. Show 25 more appends the next page. A folded card loads its details when opened. Waiting on you, status.waiting and handoff share the first question and count of further questions from the hold payload. `Ontic.Attention` builds home's attention state from exactly five sources and broadcasts it on the `attention` topic: live mcpd cards from `Ontic.Mcpd.Poller`; open pending items and waiting holds; bw tickets labeled `needs-owner` or `human` on the configured board list; turns that ended with reason quota or login_expired; and agent states. Cards, items, holds and ended turns are rows in the Waiting on you index, labeled tickets stand in the flagged list (ontic.attention.flagged_list), and agent states fill Your agents, whose rows offer Open thread. A pinned worker that is off is not among them. Callers can skip the presence read with agents: false and still receive the complete rows and exact count, including sign-offs. A read uses the mcpd poller's last successful check time, which advances on a successful poll even when the cards match the previous poll. Each waiting thing is one row, so a draft hold, its hold pending item and the mcpd card submitted for it form a single row. A board outside the configured list is never read, and a ticket carrying neither label is never listed. An unread Slack message is no row, no count and no part of a batch, from this machine or from a linked one that still sends it, and Ontic does not ask Slack for it."
- id: ontic.attention.refresh_cadence
  priority: must
  statement: "Oban checks bw every five minutes. A connected Home checks on entry. Both paths read only while at least one signed-in Ontic page is connected, or when the source was not read yet since Ontic started or on this day of the owner's clock. So a machine that only linked ones look at has its tickets after an update, and a deferred ticket comes back on its day there. A read also needs that the source was last checked more than 60 seconds ago or has never answered. After a source fails, both paths wait at least 60 seconds before trying it again, doubling the delay after each consecutive failure up to five minutes. A failure leaves the last successful check time unchanged. Concurrent callers join a read already in progress for the same source. Manual Retry resets that source's delay and reads it immediately or joins its in-flight read. A refresh records each successful check time and broadcasts on attention only when the items or source status change. It checks the configured board index and skips missing paths."
- id: ontic.attention.bw_index_changes
  priority: must
  statement: "Home reads labeled open, in-progress and deferred tickets from the shared board index without a row limit. It reuses each ticket's history marker while its updated_at is unchanged and shares its cached bw-url result with bw list summaries until the board head advances or the board syncs. A change to a ticket that waits on the owner, including removal of its last waiting label, refreshes the waiting count without a page reload."
- id: ontic.attention.bw_index_snapshot
  priority: must
  statement: "The index rejects malformed packed references and reads the same Beadwork ref as worker claims for configured subdirectories and linked checkouts. A board goes by its folder's name, and a project's private companion board by the project's name, so search and /tickets never show the project's id. The index announces board additions, removals and changes of domain or slug even when ticket data stays the same. It publishes active tickets before compact closed summaries. A refresh waits for the closed export when an active ticket disappears and reports a board failure if that export fails. Each stage checks the beadwork ref before and after export, discards stale work and repeats a load invalidated by a concurrent write. An Ontic sync pauses exports for that board. An external deletion needs confirmation on a later watcher tick. After repeated board export failures, watcher checks wait 15, 30, 60, 120 and then 300 seconds before trying again. A new beadwork head, a reload or the Tickets page's Retry starts a fresh series immediately. A request to refresh active tickets, including Home's Retry, starts a fresh series immediately for a board whose active read failed."
- id: ontic.attention.bw_local_dates
  priority: must
  statement: "A bw calendar date keeps its named day in every timezone. A bw history time is UTC printed without an offset. Ontic displays it on the host's local clock."
- id: ontic.attention.home_ticks
  priority: must
  statement: "Home uses Shell’s coalesced ledger updates for waiting items and loads its initial attention and live operations state asynchronously on mount while `Ontic.Attention.state/0,1` and `live_operations/1` use single-pass indexed queries. The waiting index and Your agents append up to 25 rows per tap. The button names the items or agents it will show and accounts for how many remain. Leaving Home drops its expanded card details and pagination state. Home keeps one tokenized minute tick. Navigation cancels it and stale ticks are ignored. One query checks for quota and login-ended sessions and newly uncited turns. Home reloads when those change. The list opens with its rows' project names. What Home reads later sends only the rows it changes while the order stays. A pending item crossing the backlog age threshold refreshes the lead line. Your agents refreshes when the rail's coalesced thread read changes. One browser ticker aligned to second boundaries updates Home check ages, worker running and waiting labels, and the thread clock."
- id: ontic.attention.worker_card_updates
  priority: must
  statement: "The Workers page reads on worker activity or ledger notifications for tables the cards use and inserts only new or changed cards in the stream, keeping the need-first order. It keeps finished workers with unanswered reports ahead of the others and outside the cap. It initially shows the twenty latest other merged, stopped or ended workers, newest first, and offers Show 20 more to fetch the next batch after the last finished worker. It keeps every card with an action available. Time passing alone sends no worker card from the server."
- id: ontic.attention.worker_setup_lookup
  priority: must
  statement: "On /workers, changing the setup ticket starts a background lookup and replaces any lookup for the previous ticket. The bw command uses a five-second deadline. An expired deadline counts as a timeout even when no board returned the ticket. When the lookup times out, the setup keeps the typed ticket and offers Retry and Ask Operator."
- id: ontic.attention.canary_binary_changes
  priority: must
  statement: "The running protocol canary checks the binary behind each harness launcher. It probes on the first check, when the launcher or resolved executable changes, or when the previous probe reaches 24 hours. It checks the launcher and cached binary path with file stats on each tick. It invokes the shim to resolve the path at the first check, after a shim change or at the 24-hour backstop. A probe made by the nightly drift job refreshes the same cache."
- id: ontic.attention.no_empty_poller
  priority: must
  statement: "The web telemetry supervisor starts no periodic measurements when there are none to collect."
- id: ontic.attention.failing_source_lamp
  priority: must
  statement: "When a source returns an error, raises or does not answer within its timeout, home shows a quiet lamp that names that source once that has lasted ten minutes (ontic.attention.real_downtime), and at once every action button on that source's rows is disabled. Rows and buttons from the sources that answered stay listed and enabled. On that source's next successful check the lamp clears and its buttons enable again. The lamp is a control: one tap opens a sheet in place that names the error in words, with the source's own message under it, says when the source last answered, and offers Retry, which reads only that source again (`Ontic.Attention.refresh/1` with `only:`) and closes the sheet once it answers. Each source's Retry runs on its own, a sheet closes only when its own source answers, and a sheet whose source answered stays closed if that source fails again. A bw refresh where only some boards fail follows ontic.attention.one_board_fails instead."
- id: ontic.attention.real_downtime
  priority: must
  statement: "Home speaks of a source only after it has failed for ten minutes, here and on a linked machine. What Ontic tries again by itself is no failure after one try: a pull request check shows from the third in a row without an answer (ontic.workers.pr_watch), the handoff of a ticket to its PM from the third try that failed, a run of a routine once its job gave up and not while it tries again, or after an hour without an end, a login that events come from as ontic.events.failing_login says. What no new try makes good, such as a refused login, shows at once. A machine where mcpd was never set up, so with no key of mcpd's for Ontic and no answer since the start, has no such source. For linked machines Home has one line for each source, with the names of the machines, what to do there and Open Instances. A machine sends since when a source fails. An older Ontic does not, so its mcpd counts only when its last answer is known and ten minutes old."
- id: ontic.attention.restarted
  priority: must
  statement: "A stop of Ontic in order leaves a mark in the state folder (`Ontic.Ops.Restarted.stopped/0`, from `Ontic.Application.prep_stop/1`), in a second at most, and a mark that cannot be written holds up nothing. The next start takes the mark away. With it Home shows one calm line, such as 'harbor restarted at 7:13. Catching up, no action needed.', with the time of the start, and no All clear. The line goes once Recovery is through, mcpd where it is set up and the ticket boards answered, and every active pull request watch was read again, at the latest after 10 minutes. Until then a pull request check without an answer writes no error (ontic.workers.pr_watch). Without the mark it was a crash, and nothing says that it was a restart on purpose. After a stop for an update there is no line either, since the pages speak of the update. What no new try makes good shows at once, as always."
- id: ontic.attention.broken_board
  priority: must
  statement: "A board on Home whose folder is gone, is no Git repository or has no beadwork branch can never answer, so it is no failing source and has no Retry. Home names it with the reason, Stop watching this board, which turns its Watch on Home off, and Choose its new folder, which takes the full path of a board and keeps the old one with the reason when it is none. A linked machine shows its own broken boards on its own Home only. A path of the configuration has no buttons, and one without a folder says nothing."
- id: ontic.attention.no_agent
  priority: must
  statement: "With nothing waiting, Home says All clear only when an agent can run on this machine and every source answered. With no agent program installed or signed in (`Ontic.HostCatalog.no_agent/1`) it says so, names what to install or sign in to, and offers Check again, which scans this machine. With a source or a linked machine that did not answer, it names it above its lamp. A linked machine that answers but cannot read one of its own sources says so in its snapshot (`silent`), and Home names the machine and the source, with cards waiting or without. A link for one domain hears of that domain's bw boards only, and an older Ontic does not say. The read of Ontic's own proposals, promises, watches and routines is such a source: when it fails, the lamp Database not answering shows and none of those rows are taken as absent."
- id: ontic.attention.one_board_fails
  priority: must
  statement: "A bw board that fails costs only its own tickets. When some configured boards answer a bw refresh and others fail, `Ontic.Attention.Bw.read/0` returns the answered boards' labeled tickets with a message that names each failed board's path and its error. Home lists those tickets as rows checked at that refresh, with their buttons enabled, and leaves out the failed boards' tickets. After ten minutes (ontic.attention.real_downtime) the bw lamp lights and reads 'bw board not answering'. Above it Home names the boards whose tickets may be missing and since when, with other words when every board failed, and beside it Retry bw reads the boards again without opening the sheet, and Ask Operator sends the Operator what failed (ontic.web.shell.req.diagnose_thread). The sheet says a board could not be read, shows the message and offers Retry, which reads bw alone. Only when every board fails does bw fail as a whole, keeping its last items with their buttons disabled."
- id: ontic.attention.checked_age
  priority: must
  statement: "A polled row reads checked just now for the first minute, then checked N min ago in whole minutes. The browser advances that label from the last successful check. A failure keeps that check time, so the age continues growing."
- id: ontic.attention.refresh_writes_no_facts
  priority: must
  statement: "A refresh of any source, successful or failing, writes no row to facts, fact_sources, nodes or sources and starts no agent session, whatever the bw tickets it reads say."
- id: ontic.attention.acks_through_ledger
  priority: must
  statement: "Take my label off on a flagged ticket, and Mark handled that an older release on a linked machine still sends for one, write one `attention_acks` row through `Ontic.Ledger.transact/3` with actor owner. The row holds the kind, the key (board and ticket id) and the newest marker the row showed, and no ticket text. Once the change commits, the ticket leaves the flagged list. Hiding a thread's quota line writes no attention_acks row: `Ontic.Attention.hide_quota/3` writes one `quota_acks` row through the same ledger path (ontic.web.threads.req.composer_quota), a table of its own so a quota hide never settles a Home row and the release before it never meets a kind it cannot read."
- id: ontic.attention.ack_until_newer_marker
  priority: must
  statement: "A settled ticket stays out of the flagged list across every later refresh while its source reports the same marker for its key. It returns when a refresh reports a newer marker: the ticket losing and regaining `needs-owner` or `human`. A comment or other edit on a settled ticket that keeps its label does not bring it back."
- id: ontic.attention.slack_never_replies
  priority: must
  statement: "No attention action makes a gated mcpd call: none posts, reacts or marks a Slack message read."
- id: ontic.attention.index_primary_actions
  priority: must
  statement: "Each Waiting on you index row of a one-tap kind carries that kind's primary action: Approve on a normal-risk mcpd card that no Ontic hold owns, Thumbs up on a report, Retry on a quota-ended turn (on the first login that ontic.domains.req.retry_list offers), and Got it on a note. One tap on it settles the item with no confirm step. Every other row, including a conflict to decide, a fact to correct, a proposed routine, a draft hold and a high-risk mcpd card, carries no action and starts open. A note starts open too, and folded it keeps Got it on its row and in its menu, except an ask to move a thread, which its thread answers. An open unguarded_session note with session_ended set in its refs omits the still-running line. Home draws each item once: a folded row is its index line, and an open row draws its object (`OnticWeb.ObjectComponents.home_object/1` with `fold`) in that line's place, the object's title folding it back; no list of objects follows the index. A peer's rows fold and open the same way. Every row's title does something on one tap: a handover_step or grade_run row opens /projects/<slug>?tab=handover&item=<id> through `OnticWeb.ObjectComponents.handover_href/2` and its card has no disclosure, and every other row opens its object in its own place, scrolled into view with a brief ring. A row that shows a chevron always leads somewhere, and the index carries no lamp of its own, since the lead line above it already counts what waits. An ask row's title reads what the agent wants, from `Ontic.Activity.ask_title/2` (\"Wants to run git push\"), never a raw tool name; a tool hold's row reads its class (\"Delete outside its working folders\") or, with no class, its raw command in mono (`font-mono text-code`), and a field change's row the change it makes (\"Make Claude work a personal profile\"), each with no h- ref, since its object carries it. A Write or Import row's title reads as a label, as Sign off and Allow rows do: a title stored as a sentence drops its closing period on the index, and an ellipsis keeps its dots. The index lines its rows up in columns: the verb (96 px on the desk), the mark and title, a peer's `<.instance_tag>` at the title's end, then one end slot for the row's action or its chevron. While any row has an action, every action is at least 128 px wide (44 px on the phone, where it is an icon) and every chevron sits at the right end of that width, so the machine tags stand in one column beside a Thumbs up. The index sits a little apart from the lead line and the lamps above it. An mcpd card's object shows every editor field it will send, a list or nested value as rows (`Ontic.Activity.rows/2` with `full: true`), never dropped or as JSON."
- id: ontic.attention.machine_updates
  priority: must
  statement: "Home shows no card for an update and counts none, of this machine or a linked one: the Update button on every page says it (ontic.web.shell.req.update_button). A linked machine on an older Ontic still draws both from this one's snapshot, built by Ontic.Attention.Updates.rows/1 from what the updater last said: an `update_approval` row while the next build waits because release files changed, whose id names the commit, and an `update_failed` row after an update that failed, with what happened and the build that runs now. The failure leaves with the next good update, or once dismissed there, which writes one `quota_acks` row keyed update/<time>. A later failure shows again."
- id: ontic.attention.command_rows
  priority: must
  statement: "Home shows command routines (ontic.command_routines.req.home) as two kinds of row, built by `Ontic.Attention.Commands` with no script and no environment in them. A `failed_command` row stands under Retry for a routine that is on and fails, with the start of its streak in its id, so each streak alerts once. It reads '<name> failed', or '<name> has not run' once three slots in a row were missed. Its folded row offers Run now, and its object gives the reason, the streak, the last log line and when its agent was told, with Open the log, Run now, Ask Operator and Dismiss. A failure put away stays away for 6 days, or until a new streak. A `command_result` row stands under Thumbs up for a run whose text waits for the owner or did not reach its agent, titled by the text's first line. Its folded row offers Dismiss, and its object shows the first 12 lines with Show all, Open run, Dismiss and, for a message that did not arrive, whom it was for, the reason and Send again. A linked machine names that agent too, unless it is of a domain the link does not serve. A routine has one row at most: a failure carries the text that waits, and a newer text takes the place of an older one. No batch takes either kind. A command an agent proposes starts open and its folded row has no Approve, since its object holds the whole script (ontic.command_routines.req.approval)."
- id: ontic.attention.restart_sessions
  priority: must
  statement: "The local agent_changed card for an agent or a project says what it was and what it is now, a field at a time, and offers Keep the change, its one button that is not tertiary, and Restore, as the card of a linked machine does. Keep the change settles the item and says \"Kept the change.\" with Undo, which opens it again. While a chat of that agent runs an older version, the card offers Restart its sessions too. It requests restarts only for those chats and leaves the other two available, and it goes away once the last of them has restarted or ended. Project and fact changes have no restart action, and a fact change keeps Confirm the change and Restore your value."
- id: ontic.attention.dismiss_commitment
  priority: must
  statement: "A blocked promise and a ticket's failed commitment show under Retry with their words, and their card offers Retry, its one button that is not tertiary, Dismiss and Open thread. Dismiss cancels the promise, or sets cancelled_at on the ticket's newest instruction, through `Ontic.Workers.Commitment.dismiss/1`. It never touches the ticket and tells no agent. It says \"Dismissed.\" with Undo, which brings the card back unless a newer instruction took its place."
- id: ontic.attention.proposal_object
  priority: must
  statement: "An open pending item of kind proposal is a Decide row whose object shows what the agent proposed: the key and label, and the family for a kind or the from and to kinds for a link kind, with the item's summary as the agent's reason. Approve calls `Ontic.Ontology.approve_kind/2` or `Ontic.Ontology.approve_link_kind/2` as owner (`Ontic.Attention.approve_proposal/1`) and settles the item in that change. The object offers no Reject. Skip on every kind of proposal settles only the item, shows a toast with Undo and approves nothing (`Ontic.Attention.skip/2`). A Scribe proposal names the project and source and shows the screened line. Approve checks the anchor outside the Home process and offers Undo. The row disables its actions during the check."
- id: ontic.attention.failed_routine_dismiss
  priority: must
  statement: "A routine that is on and whose newest run failed stands under Retry with Run now, Dismiss and Open schedules. Dismiss writes one `quota_acks` row keyed by that run (`Ontic.Attention.QuotaAck.routine_key/1`) through the ledger as the owner and clears the card. It leaves the routine on, and its next failed run is a new card."
- id: ontic.attention.conflict_object
  priority: must
  statement: "A conflict's object on Home, and the same conflict in the project's fact panel, names its subject and link kind once (\"/expense-policy status\") and each side by where it came from and its date (\"Slack, Oct 18\", \"Archived conversation, Oct 15\", \"Backfill, Dec 6\" for a fact that cites nothing), with when it was added and its review state. The project panel chooses only visible citations for both the source label and the accessible name of each Keep button. When none are visible it names who added the fact. Each side also recognizes Git commits, Git files, GitHub reviews, GitHub pull requests and truth snapshots. No fact ref shows on it. In the fact panel the conflict's title heads the panel, the review state shows only on the sides, and the open fact's side carries the current bar. Combine leads its actions when both sides are values, drawn secondary like the rest since Home can show several conflicts: it opens an editor in place, prefilled with the longer side's text followed by each sentence of the other side that adds words the first lacks, a plain sentence split with no model call. Save, named for the link kind (\"Save status\"), writes the text through `Ontic.Ontology.combine/3` (`Ontic.Attention.combine_conflict/2`) and raises a toast with Undo; Cancel closes the editor, and Enter in the field adds a line rather than saving. Keep this one sits on each side and Keep both beside Combine, each resolving through `Ontic.Ontology.resolve_conflict/3` with a toast with Undo. A conflict that a fact sync opened has no pending item: it is not on Home, and the project's fact panel settles it the same way."
- id: ontic.attention.flagged_list
  priority: must
  statement: "The Waiting on you index and every count of what needs the owner hold only what they can answer or clear there. A ticket with the owner's label and nothing to answer in place is in `Ontic.Attention.state/1`'s `flagged`, never in `rows` or `count`, and in no batch. Home shows these on one quiet line under the index, also while nothing else waits, on the desk and on the phone. The line says whether they hold a question: '1 ticket has a question for you', '1 ticket has your label but no question', or '3 tickets have your label, 1 with a question'. A ticket deferred to a later day is not on it, since somebody chose that day, nor is one that an open ticket blocks and that holds no question. Each comes back by itself, on its day or when its last blocker closes, and /tickets keeps it under its label all along. A ticket deferred with no day stays, since no day brings it back. It opens to one row for each ticket: its title and ref, the question an agent wrote in a comment when it set the label ('Decision request: ...'), Open ticket, which opens the ticket's page and settles nothing, Ask its agent what it needs and Take my label off. Ask its agent what it needs (`Ontic.Attention.ask_question/2`) tells the PM of the ticket's board, in its thread, to open a decision card, defer a ticket that waits for something else, or take the label off. It names the ticket and board, never the ticket's text. It goes once for each time the ticket is flagged: the message id is made of the ticket and its marker, one `quota_acks` row keyed question/<board>#<id> keeps the marker, and the row then says when they asked in place of the button. The PM is the lead of the board's project (a `config :ontic, Ontic.Workers, boards:` `:project` override when one is configured, else the project whose working folder is the board) when the lead's profile is on and it holds bw.show. When that project, or the repo the catalog knows at the board, has no lead, the tap tracks the repo as a project if needed and makes its lead (`Ontic.Projects.Lead.ensure/3`). The catalog starts empty after a restart, so when it does not know the board the tap reads that one checkout from disk; it is offered only when `Ontic.Domains.default_runtime/1` can run one on this host. A work board none of these covers goes to the Triage PM. Where no PM is found, or another machine leads the project (ontic.agents.lead_pin), the button is not drawn. Take my label off (`Ontic.Attention.remove_flag/2`) takes the owner's labels off the ticket on its board, then writes the ack. A refusal by the board writes nothing, says why and leaves the ticket in the list. Undo puts the label back. Home reads labeled tickets only on boards that show on Home: a board added with `watch_on_home: false` stays readable to agents and off Home. A linked machine's flagged ticket stands in the same list (ontic.attention.shared_once). Its snapshot sends the ticket among what waits, with its question or that it holds none, and that machine takes remove_flag and ask_question for it. One whose Ontic is too old takes neither from here, and of a ticket whose machine does not say whether it holds a question the line says only that it has the label."
- id: ontic.attention.card_with_ticket
  priority: must
  statement: "A decision about a bw ticket and the ticket are one item, drawn as the card. decisions.ask takes the ticket and its board, reads the ticket first, and opens no card for one it cannot read. The hold keeps the id, the board and the link, and the card shows the link among what it is about. While such a card waits, here or on a linked machine, its ticket is not in `flagged`, and neither is one the owner answered or dismissed after the ticket got its label (`Ontic.Attention.Shared.without_cards/3`). A card its agent took back leaves the ticket where it was. An answer that went out, or a dismissal, inserts one `Ontic.Jobs.TicketAnswer` in its own transaction. The job writes one comment on the ticket and takes the owner's labels off, and tries again after a failure, up to 20 times. A failure never brings the card or the ticket back. The label stays while another open card names the ticket, and when it was set again after the answer, which is a new request. Who can read the board decides what the comment holds (`Ontic.Bw.Audience.of/1`). When it has no remote, or only private GitHub repos of the owner's own account (the login Ontic reads that domain with), the option and the owner's own words, without what is attached. When each remote is private and one belongs to somebody else, such as a company, the option alone, because colleagues read it and the words were for the agent. Else, for an answer or a dismissal in the owner's own words there, and when the secret screen finds something, it says only that the question with the card's ref was answered or dismissed in Ontic. It writes to bw boards alone. A marked question in a comment never becomes a card: that ticket stays in `flagged` until an agent asks. The texts of bw.label, the Worker and the Project manager say to call decisions.ask with the ticket and not only label it."
- id: ontic.attention.signoff_lists_facts
  priority: must
  statement: "A sign-off object for a draft hold lists every fact the draft cites with its review state, an \"If you approve\" line and an \"If you deny\" line. Its approve button reads \"Approve and confirm N facts\" (\"Approve and confirm 1 fact\" for one), where N counts the cited facts still unreviewed, and reads \"Approve\" when N is 0. Approving from the object confirms exactly those N facts once mcpd reports the draft sent or the local recipient returns a matching receipt. Approval alone does not promise delivery. A draft card in the PM thread renders the same object, and so does the dialog behind a thread row's orange count (ontic.web.shell.req.quick_act). Thread and pinned draft cards stay mounted while review details refresh. They update when cited facts are reviewed or mcpd card details change. A failed refresh offers Ask Operator and disables Approve until the details are available. On the phone every object's controls put the secondary actions in one row of equal columns with the primary full width under them; on the desk they sit in one row, right-aligned, the primary last. Its If lines stack under 761 px and wrap anywhere, and the facts and notices it lists wrap rather than widen it. A draft whose mcpd card did not open, or whose approved write failed, offers Ask Operator under its notices (ontic.web.shell.req.failure_states)."
- id: ontic.attention.cross_domain_object
  priority: must
  statement: "A pending cross-domain hold is one Waiting on you row under Allow titled \"<Sender> wants to message <target>\", with no ref, since its object right below carries it. Its object, on Home and wherever a thread shows it, has the same question in its tray with the sender's mark and the ref muted after, the Your call lamp, a line with when it was held and the two domains' tags, the message, what allowing does (the recipient gets it now, and Allow for this session lets the sender message that domain's agents without asking again) and what denying does, and Deny and Allow for this session as bordered buttons on the safe tokens beside Allow once, the one filled orange button. A message crossing projects omits the session button and its explanation. Allow once and Allow for this session decide the hold, which delivers the message at once; Deny delivers nothing. A settled one shows its receipt (\"Allowed once at 09:12.\", \"Allowed for this session at 09:12.\", \"Denied at 09:12.\") and no control."
- id: ontic.attention.hold_state_lines
  priority: must
  statement: "A draft hold whose mcpd card expired reads \"The mcpd card expired. Approve here sends it.\" and keeps Approve enabled. A hold decided in Slack reads \"Decided in Slack at HH:MM\" with the decision's local time through Ontic.Stamp.at/2 (\"on Thu at 09:13\" for another day), shows no Approve or Deny button, and leaves the Waiting on you index."
- id: ontic.attention.prod_card_short_name
  priority: must
  statement: "A high-risk mcpd card has no action on its index row. The object of a command on a production machine or database shows a short-name field and keeps Approve disabled until the typed text equals the card's short name exactly, and the decide request carries the typed name. Everything else takes one tap: a draft an agent wrote, another client's card whose tool sends a message, reply, comment or mail through Slack, Jira, GitHub or mail, and a command whose short name is not 1 to 30 letters, digits, dashes and dots, whose object says that it writes to a production target. Home, the thread, the act dialog, a phone and a linked machine follow the same rule, and Deny is always one tap."
- id: ontic.attention.thumbs_up_scope
  priority: must
  statement: "Thumbs up on an agent's report settles the report and confirms every unreviewed fact the report lists. Thumbs up on the backfill digest settles the digest and changes the review state of none of its facts."
- id: ontic.attention.report_note
  priority: must
  statement: "A report that lists no fact has nothing to confirm, so it is a note with Got it (ontic.attention.notes_line), and never with Thumbs up. Got it settles it and shows a toast with Undo. Its card has one Open button when there is a place to go: Instances for a start or a disk, the thread for an answer, a swarm, a patch or a turn, Memory for a loop of links, the agent or the project that was made, and Domains for a login. A note that Ontic or its database started again says whether Ontic runs well now and when its last start was. The note of a backfill that waits for a quota is not on Home, since the project's page says it."
- id: ontic.attention.note_over
  priority: must
  statement: "Ontic.Pending.Over settles a note once what it tells is over, and the reliability sweep runs it. A disk has room again, copying from a temporary machine goes on (ontic.platform.copy_files_run), a thread took the answer after all, the rules a patch was checked against are again as they were, a loop has lost one of its links, a backfill's quota is back, a day went by since the note that Ontic or its database started again, or the note was only a guess that a reply waits on the owner. A note that nothing can end stays until the owner reads it."
- id: ontic.attention.notes_line
  priority: must
  statement: "What only tells something is in `Ontic.Attention.state/1`'s `notes`, never in `rows` or `count`, so it is in no count, badge or alert. `note?/1` says which: a note, a result of a command routine, a pull request watch with an error, and a stopped session of a linked machine that cannot be started from here. Home shows them under the index on one folded line, '4 notes', on the desk and on the phone, also while nothing else waits. It opens to their cards, each with Got it, Dismiss or what else it had, and with Got it, all N for more than one that can be read at once, with Undo. Four stay in the index, since the owner can end them: a disk that is almost full, whose note says what to do and leaves by itself once there is room; a result that did not reach its reader, with Send again; an ask to move a thread, with Move and Stay on its row, or Open thread when the thread's login may not run the project; and a watch that GitHub refuses for the whole account, which only a sign-in repairs. Stay is for good: the agent's next ask about that thread is refused. An agent hears of what it can look into, once: a pull request GitHub does not show this account goes to the agent that watches it, and a session that Ontic could not start after a restart goes to the agent that started it. What an agent took is not on Home. When nobody took the first it is a note. The second stays in the index with Try again when the owner started it. A question of a linked machine that takes no answer from here, as one that is only read or one without its detail, is in `elsewhere`. Home shows it on a line of its own for each machine, '2 to answer on annex', which opens to the questions with a way to that machine. It counts nowhere here, since that machine counts it and alerts. Its thread's page here still says that it waits. A snapshot sends the notes with what waits, marked `quiet`, so an older release still shows them."
- id: ontic.attention.left_waiting
  priority: must
  statement: "A chat or a worker can end its turn with words that something waits on the owner and open no card. That is a guess of Ontic's, so by itself it is never a row on Home, a count, a badge or an alert. It goes to an agent as one question: open a card for each thing that waits with decisions_ask, or answer Nothing waits. Plain words first pick the few replies worth a look (Ontic.Turns.Waits.hint/2), then Ontic's own model reads the reply and says whether something still waits on the owner (ontic.house.req.reads_reply). Yes brings the question and no brings none. Unsure brings it, but after an agent's message only when the sentence names the owner. No model for the text, an error or no answer in 30 seconds counts as unsure. The sentence is the one the model copied when it stands in the reply, else the first with strong words, such as waits on the owner, else the first with softer ones, such as let me know. Nothing waits on you, and the like, is never worth a look. A quote, code and a table never count. In a reply to an agent's message, and in a worker's unless the owner wrote to it after its brief, \"you\" is the agent, so only the owner's name counts there. The reply of a worker that an agent started is a report to that agent, so the starter is asked and not the worker, also once the worker ended, and on a linked machine through the outbox. A worker whose starter cannot be reached, one that answers the owner, and every other thread are asked themselves. A session that ended meanwhile is resumed for the question, as it is for the answer to a card, but an archived thread and a stopped worker are left alone. The question names no words of the reply. A thread the owner started, so none of an agent or a routine, gets a card when asking led to nothing: the answer itself says again that something waits, or ten minutes went by with no answer, looked at again every ten minutes while the thread works. It is a `:decision_ask` with the tool reply.left_waiting, the thread's name as its topic, the sentence and the list under it as its question, no options, and Nothing waits for Dismiss, which tells the agent nothing. So it is answered in the owner's own words wherever a decision is, also from a linked machine, and its Open thread lands on the reply. None opens when the owner wrote since, the thread is put away, or another card asks for the same, and it goes when one of these comes later. Another card asks for the same when the thread or what it started opened it, or when it is of the same project and names the thread, or a pull request or ticket that the reply names. The same sentence of a thread brings no second question until the owner writes there. Nobody is asked when the turn was stopped or failed, for a helper, while the owner has written since, while the thread has an open card, draft, question or held call, when the reply names an open card or one of a linked machine, or when the sentence speaks of a card and the project has one open. A note on Home from a release that showed the guess is settled by the reliability sweep, and one that a linked machine on such a release sends shows nowhere. Once a day the log has a line for each program with the last 14 days: what the model said, how often an agent was asked, how often it opened a card within ten minutes, and how many of Ontic's own cards were answered, closed with Nothing waits, gone or open. All of it runs beside the end of the turn and never delays it, and what breaks is logged. An update waits for a reply that is being read. Ontic reads only turns that end while it runs, so a restart brings no old reply."
- id: ontic.attention.routine_confirm
  priority: must
  statement: "`Ontic.Attention.routine_facts/1` picks, from the facts a backfill digest's run wrote, the routine ones: unreviewed, current, not changed by an agent and not retired, in no open conflict, with subject and object nodes in the digest's project's domain and a kind and link kind already approved, so no open proposal hangs on them, 50 at most. It counts the unreviewed facts it leaves out by why: a conflict, a value an agent changed, a new kind or another domain. The digest's Home object shows, under its counts and never as a floating bar, 'N facts from the backfill look routine.', 'None conflict, change a value you confirmed, or add a kind.', a muted line naming what it left out ('3 more need you: 2 conflicts and 1 new kind.'), Confirm N facts (#object-<row>-routine-confirm, reversible, so Thumbs up stays the item's one orange action) and Review facts in the project (tertiary, to the project's unreviewed review list); on the phone both buttons stack full width. Confirm writes one ledger change through `Ontic.Attention.confirm_routine/2` that confirms those facts and leaves the digest waiting, and its toast reads 'Confirmed N facts.' with Undo, which returns them to unreviewed. Thumbs up on the digest still confirms none of its facts (thumbs_up_scope)."
- id: ontic.attention.undo_rule
  priority: must
  statement: "Thumbs up shows a toast with Undo, and Undo returns the item to waiting and every fact that thumbs up confirmed to unreviewed. Approve on a kind or link kind proposal shows a toast with Undo, and Undo puts the kind back to proposed and its item back to waiting while nothing uses it (ontic.ontology.req.kind_approval_undo). Approve and Deny on a sign-off object and Retry on a quota object show a toast with no Undo. Home renders its toast through OnticWeb.ThreadLive.Home.att_toast/1 on the shared Surfaces.toast/1, in the page's one stack (ontic.web.shell.req.placement). Every toast's Dismiss is an icon button labelled Dismiss, a 44 px target on the phone. On a sign-off object Approve fills orange and Deny draws on the --o-safe-* tokens, so no look can make one read as the other; Approve on a proposal, which Undo reverses, is bordered."
- id: ontic.attention.answered_stays
  priority: must
  statement: "A card the owner answers on Home keeps its place, its height and its words until two seconds after their last answer, so no other card's buttons move under the thumb while they work down the list. In place of its buttons it says what became of it, in its own toast's words, with Undo only for what the server can reverse (undo_rule). An answer that cannot be taken back (a sign-off, a hold, an ask, anything on another machine but a decision and what remote_undo names) goes out at once and shows no Undo: a page that holds it back would lose it when the phone locks. A decision's answer is kept on the server instead, and its card stays until it goes out (decision_undo). The card takes no tap but Undo, and the counts drop at once. Until then the lead line stays, also at 0, and so do the batch buttons that stood there, each with its count of now and off at 0. When the kept cards leave, the list takes no tap for 0.4 seconds, so a tap meant for what stood there before does nothing."
- id: ontic.attention.decision_undo
  priority: must
  statement: "The owner can take back an answer to a decision (decisions.ask) for 6 seconds. The tap saves the choice, the note and the time they go out with the hold (`answer`, `answer_at`, `Ontic.Holds.answer_decision/4`), so a closed page, a lost network or a restart loses nothing. Until then the hold is pending, stands in no count of what waits (`Ontic.Holds.Hold.asking/1`) and no agent hears of the answer: the ledger's history leaves the column out, as it does the payload, and decisions.withdraw says only to try again. `Ontic.Jobs.DecisionAnswer` then calls `Ontic.Holds.send_answer/2`, which records the agreement, approves the hold, settles its pending item and inserts the `Ontic.Holds.Notify` job for the asker in one transaction, so it goes out once. Boot and the reliability sweep insert a job for an answer past its time. The first answer counts: a second one, Dismiss and Snooze are refused as already decided. Undo (`Ontic.Holds.take_back_answer/2`) opens the card again and keeps the note for the next answer. A secret or an empty choice is refused at the tap. In place of its buttons the card says You chose Yes. with Undo, in its thread and on Home, on every open page, until the answer goes out. An answer given in the dialog of ontic.web.shell.req.quick_act or in a list without a card there shows the same words and Undo in a toast for that time, and Undo from the dialog opens it again. A linked machine keeps the 6 seconds itself: it answers a decide with outcome kept, lists the card under `answered` in its snapshot with the choice and the note, and takes the decision undo. One on an older Ontic takes the answer at once and shows no Undo. The option the agent recommends stands out (`OnticWeb.Components.ThreadTrustComponents.option_intent/3`), and without a recommendation, or with one that names no option, all are drawn alike."
- id: ontic.attention.kept_answers
  priority: must
  statement: "An answer to a decision or a question of a linked machine that is out of reach waits on this machine and goes out when that one is back (`Ontic.Fleet.KeptAnswers`). The card says before the tap that the answer will wait. After it the card says You chose Friday. It goes out when annex is back., with Take back and no time limit, and where others say Answered or Decided it says Not sent yet with the hourglass, or No reply yet once it was sent, on every page, after a reload and after a restart, and stands in no count of what waits. Show more on Home counts it, so it leads to every card of the list. One job for each card holds the answer, written before the first try, so a page that closes loses nothing. Not kept is what would run or settle something on a state the owner never saw: Allow and Approve, sign-offs, cards of mcpd, Dismiss, Snooze, and an option on which Ontic does something itself, also one that only a newer Ontic knows. A question with a secret field is never kept either. Their buttons stay off with the line You can act on this once annex answers. An answer that was sent and got no reply within 5 seconds waits too. It may have arrived, so the card says that and offers no Take back. Every try carries the digest of the card they saw and the same idempotency key, and the machine that asks settles a card in one transaction, so the first answer counts and none counts twice. Before another try of an answer that may have arrived, this machine reads how the card stands there. Is it still open more than 9 minutes after the first try, the answer is not sent again, since they could have undone it there: the card is open again, says so and keeps the note. An answer that may hold a secret is not kept. When that machine says that the card is settled, this one reads how: the same answer reads as sent. Any other one was not used, and a card Not sent counts in Waiting on you with what was decided there and the owner's words until they tap Got it. When the question changed, the card is open again with its new words, The question changed. Your answer was not sent. and the note, and counts again. A machine whose update gives the same question another digest gets the answer with the new one, as long as all that the card asks and offers is the same. A refusal for another reason is tried again every 30 seconds, and after the fifth the card is open again with that reason. An answer does not expire while its question waits."
- id: ontic.attention.answer_acts
  priority: must
  statement: "An option of decisions.ask can name one act that Ontic does itself on that answer, so a card asks for no steps by hand (`Ontic.Cards.Act`). The agent picks the act and what it is about, and writes no command. update_machines updates the machines it names as Update in the sidebar does, and only the lead of a project and the Chief of staff may offer it. A build with new release files is refused, when it is offered and at the tap, since the owner has to read those. A machine that only connects to this one is updated by a machine whose own Update covers all that the card names (ontic.web.shell.req.update_from_card), so the card says to tap it there, and a tap anywhere else changes nothing and says the same. Once every machine that the card names is in reach and runs the named build or a newer one, however that came about, the card settles itself (`Ontic.Holds.settle_done/0`, looked at every 2 minutes). It leaves Home and the count, its receipt and its thread say that Ontic settled it, no agreement is recorded, and the agent hears that the owner picked nothing. A card that has an answer on its way, or an option with another act, does not settle itself. link_board links a listed ticket board to the project of the thread that asks, as Link board on its Board tab does, with the same refusals (ontic.web.project.req.board_links). Every agent may offer it for its own project, and one on a work login names work boards alone. move_thread moves a thread of this machine to one linked machine by the rules of the menu under its message field (ontic.web.threads.req.place_button), into the same project there, which that machine gets first when it can (ontic.runtime.session.req.thread_adds_project). An agent may offer it for its own thread, and the lead of a project for the threads of that project. A work agent hears of a personal thread as of one that is not there. The answer ends when the thread goes on there, and a move that failed or was taken back opens the card again. A machine that only connects to this one fetches the thread itself (ontic.runtime.session.req.thread_fetched), so the card says to tap it there, and a tap anywhere else changes nothing and says the same. On a machine where an act cannot be tapped its button is off and the card names the machines where it can, and on those the card says nothing of the place (`Ontic.Cards.Act.elsewhere/2`). Under the options the card has one line for each such answer, which Ontic writes: what happens, which agents stop and whether it can be taken back. The tap checks again. When it cannot be done any more, the card stays open, says why, and nothing changes. After the 6 seconds of decision_undo it begins, and from then on there is no Undo and the card says what goes on. When it ended, the answer goes out as every other one, the card says what became of it, with a link here, and the agent hears of it with the answer. One that failed opens the card again with the reason, and the agent hears nothing. The owner's own words never act, and a drawing (ontic.web.shell.req.annotation_send) offers no answer that does. No act signs in, touches a key, changes what a login, a link or an agent may do, or deletes anything."
- id: ontic.attention.own_words
  priority: must
  statement: "Every card that waits for the owner takes their own words: a decision, a question, a call that asks, a held call, a message to the other domain, a change of a setting, a draft and a proposed routine. One field stands open in it, one line high until they type: Add a note, or your own answer (`OnticWeb.Components.OwnWords`), in the thread, on Home, in the dialog of ontic.web.shell.req.quick_act, in the ledger and for a card of a linked machine. What is in it goes along with whichever button they press, Dismiss too. On Home the card of a decision here and of one on a linked machine have the same buttons: Dismiss, the options and Open thread. A question and a proposed routine stand in that order on both, and on the phone Dismiss comes last. A change by an agent has Open thread on both, and a proposal of a linked machine names what it adds, as Add this kind does here, when that machine says it. What a tap on a linked machine's card did is said in the words of its button (`OnticWeb.ThreadLive.Home.remote_text/4`). With words in it one more button shows, Send as my answer, which Cmd+Enter presses: the words are the answer, with no choice. The agent reads them as the answer, and the decision and its receipt show the choice and the words together. On a question of a program (AskUserQuestion, requestUserInput) the words answer each question that has no answer, never a secret one, and else go along with the last. Codex takes no words with a dismissal, so there they reach the agent as a message right after. Pictures and files pasted or dropped on the field and its buttons, also on a linked machine's card in its thread or in that dialog, go to the machine of the card at once and stand as chips under the field, and the agent reads their paths; a tap waits for one that is on its way. The words stay in the browser, one draft for each card, until they went, through a reload, a card drawn again and a lost connection. After the answer to a decision the card takes a note without Undo: it is saved as they type, the answer waits 30 seconds after the last word, or the seconds of Undo after Cmd+Enter, and what they add after it went out reaches the agent as one message, once they pause as long. Undo gives the words back to the field. On a card with a yes and a no the field reads Add a note, and Send as my answer does not show. The agent reads the note of a No as its reason. No program takes words with an allow, so the note of a yes to a call, a message, a setting or a draft goes to the agent as the owner's own message right after, which a running turn takes at its next step and which names the kind of request and its ref but nothing the agent wrote, and the note of a held call and a routine goes in the message that tells of the yes. The receipt shows it. A linked machine on an older Ontic drops the note of a yes and any note on a draft, so there it goes as the owner's message to that thread, and the page says so. A linked machine on an older Ontic knows no answer in own words, so it gets the words with a Dismiss, or as the answer to a question, and the card says so. The description of decisions.ask tells agents to offer no Something else."
- id: ontic.attention.draft_edit
  priority: must
  statement: "A draft's card says where it goes and lets the owner change its text (ontic.outbox.draft_revised) in the thread, on Home and in the dialog of ontic.web.shell.req.quick_act. Under the text stand Version N of M with who made it, Show changes, Undo and Edit by hand. Show changes marks what was added and taken out against the agent's own text, in the look's colors for a diff. Undo goes one step back each time and is a version of its own. Edit by hand opens the fields with Cancel and Save, and Approve, Deny and the note are away until then. What they typed stays in the browser until it is saved or they cancel. A Save over a change they had not read saves nothing, keeps their text and shows that change first. Edit by hand and Undo show only while the draft waits on this machine and its mcpd can withdraw a card, or on a local mount. Approve names the version on the screen, here and from a linked machine, and one that names none approves only a draft nobody changed. On a changed draft Approve runs off the page's process and reads Sending until mcpd shows the new card. While there are words in the note field, Approve is off in its place and the card says Your words are not in the draft, with Deny with these words and Send unchanged and pass this on. A tap that carries a note and does not say that it sends the draft unchanged sends nothing, whatever page it comes from. A changed draft reads Sent with your edits once it went."
- id: ontic.attention.linked_draft_edit
  priority: must
  statement: "The card of a draft that waits on a linked machine has the same versions, marks, Undo and Edit by hand as ontic.attention.draft_edit. The change runs on the machine that holds the draft, over the link: `POST /peer/v1/operator/approvals/draft/:id/revise` with the revision the page drew and the new text, within 20 seconds, and `GET .../versions` for the old texts, which the snapshot leaves out. A repeat of one request finds another revision and changes nothing. That machine says in the draft's row whether its text can change, so a machine on an older Ontic and one whose mcpd cannot withdraw a card show the draft without the buttons. A link for one domain changes only drafts of that domain, and a project that was opened to it is not enough. The text stays out of the request log. While that machine is away the buttons are gone, and a Save that does not arrive keeps the text in the field."
- id: ontic.attention.card_thread_titles
  priority: must
  statement: "A thread that an agent names by its title in a decision is a link to it. When decisions.ask opens a card, `Ontic.Threads.Titled.link/2` takes the titles in quotes in the question and the impact, up to five, and writes a link to the thread behind each title that exactly one thread has, in any case of its letters. It looks among the threads that the agent sees with status.threads, settled ones too, and those in the snapshots of linked machines, of which a work session gets the work ones alone. A thread that went on to another machine counts only there. A title that no thread or several have stays as written, and so do code and the agent's own links. The link opens on each machine by ontic.web.threads.req.links_between_machines."
  stability: evolving
- id: ontic.attention.question_shows
  priority: must
  statement: "A question to the owner carries what it is about. decisions.ask takes about, up to six of: the path of a picture, an HTML page, or a Markdown or other UTF-8 text file of up to 500 KB, the part_ref of a widget or chart the thread showed, the id of an image it showed, a link, or a page of Ontic, with the words for its button as a Markdown link or by its path alone. A question of a harness's own (AskUserQuestion, requestUserInput) carries what its words and options name in the same way, as far as it can be copied within 2 seconds, since the program's session waits meanwhile. Ontic.Holds.About copies each into the asking thread's attachments and the hold's payload names the copies, so they still show when the file changed or the thread moved on. A thread that works in work copies nothing personal, whatever link leads there: no folder of another personal project and nothing that came to another personal chat. Text is checked for secrets as text, whatever its first bytes say, and without a verdict it is not kept. The card shows a tile with a small picture, or a glyph for a page, a chart and a text, and the name for each, and a link as a button, and a page of Ontic as one that opens it in the same window, here or on the machine it is on (`OnticWeb.PageLinks.place/2`), or its name and, quietly, not reachable from here, in the thread, on Home, in the dialog of ontic.web.shell.req.quick_act and on the phone. A picture whose file name is only a hash reads Picture, with its number where there are several (Picture 1 of 2). One tap opens it large in OnticWeb.AboutSheet, over the page they are on, Markdown as prose and other text as written, with the choices and Dismiss at its foot, or Back to the question where the card has fields. What cannot be copied never stops the question: it opens, its card says that this one cannot be shown here and, when it is known, why, and the answer to decisions.ask names it and why. One with a path and no lasting reason, such as a Markdown file on a card of an older Ontic, has a tile as well. Opening it copies the file at that moment, by the same rules for secrets, size and kind (Ontic.Holds.About.open/3), and the sheet says that this is the file as it is now, or why it cannot be shown, with Retry. For a linked machine's question that machine makes the copy: `GET /peer/v1/operator/threads/:slug/holds/:ref/about/:n` names the card and the place on it, never a path, and a machine on an older Ontic is named as such. A linked machine gets the list with the question. Its card asks for a small picture as it comes near the screen, and for a widget, a chart or a whole picture only when the owner opens it. What came is kept there (Ontic.Fleet.Contents). What it did not send yet has a frame in the sheet from the first moment, in the proportions of the picture, and the picture takes that place without a jump (`OnticWeb.LinkedPlace`). The frame says that it loads, that the other machine is updating, or that it is out of reach and since when, once for each of these to a screen reader. While that machine is up and does not answer, the sheet asks four more times with growing pauses, over 35 seconds, and then offers Retry. While it is away the sheet asks for nothing, has Retry, and loads by itself once the machine is back, by the news of the machines that every page hears, and the open item, the scroll and what the owner typed stay. A copy that is gone there says so and is not waited for. A tile says that the machine is away, and its small picture that failed is asked for a few more times and again when the machine is back. The words of the question stay. Where they hold the path of a file it shows, the card and the line above the message field read its name alone. Over a link that sees only an opened project (ontic.access.req.shared_project) the files go along and their paths stay. That route is open to such a link for the questions it may read. Its machine then refuses a file that lies in a project the link may not see, by the innermost folder of a project, its sessions and its workers (Ontic.Projects.Shared.closed_path?/2), or in the attachments of a chat of the other domain, and the card says so in one sentence. No file that was attached with the question is refused for that. A card of an older Ontic, which left such files behind, offers Open thread. A page of this machine that the asking session may not see is refused as one that is not there, by the rule that says which threads its tools list (`Ontic.Tools.Context.sees?/3`): a session on a work login sees nothing personal but the personal project it works in. The tool's description tells agents to attach what they ask about, to add the page where the owner has to do a step, and never to point at pictures above."
- id: ontic.attention.whole_words
  priority: must
  statement: "No card asks the owner for a yes on text it hides. The question and impact of a decision, the question of a program, the reason of a routine and the outcome of a proposal draw their lists, line breaks, bold, code and links with the renderer of chat messages, as safely (`OnticWeb.Components.HoldWords.agent_words/1`). What is sent or run word for word stays literal, with its line breaks: a draft, a message to the other domain, a command and the instructions of a routine (`exact_words/1`). Long instructions show their first lines and Show all, which opens the rest in place. A long impact folds behind More on the phone in the dialog of ontic.web.shell.req.quick_act. The topic of a decision and the name of a routine show whole on an open card. What stands beside a choice, and the recommended one, is one line and draws its bold, code and links. A link opens for the machine that asks (ontic.web.threads.req.links_between_machines). The same holds in the thread, on Home, in the dialog, in the queue of delegated work, in the ledger, under what a question is about and on the card of a linked machine. decisions.ask, routines.propose and a linked machine's snapshot keep the line breaks of the text and cut none of it. The folded row of a proposed routine on Home has no one-tap Approve, here or for a linked machine on any release, so the owner opens the card first."
- id: ontic.attention.held_up_first
  priority: must
  statement: "What an agent waits for now stands first on Home, oldest first, under Agent waits, before every group (By project: first in its project). An ask and a question always do, since they stop a turn. A decision, a held call, a request from the other domain and a change of a setting do once their agent stopped for them: no turn of that conversation began after it, none runs, and its session did not break. One older than three days goes back to its group, so a forgotten one does not stand above everything. A draft never does. The counts do not change. Needs you lists its threads in this order (ontic.web.shell.req.attention_flow). A linked machine says it of each row in its snapshot (holds_up), and the row of an older release keeps its place. While the owner uses the list, no row changes its place and what is new waits at its end under New: while the mouse is on it, a field in it has the caret, a finger touched it in the last 30 seconds, an answered card still stands, or a card they opened is open. Then it takes its place."
- id: ontic.attention.quota_retry
  priority: must
  statement: "The quota object for a turn that ended on a quota or an expired login states the reason, and the reset time for a quota, read from the blocked window's default-limit rows so an extra-credits row never stands in for it, and offers one \"Retry on <profile>\" button for each profile that can run it, as `ontic.domains.req.retry_list` orders them. Concurrent Retry lists share one headroom measurement per harness. One tap starts a new session on that profile through `Runtime.start_session/2` whose first prompt carries the handoff of the ended turn, and settles the quota item. Mark handled stands beside the Retry buttons, and alone when no other profile can run the agent."
- id: ontic.attention.quota_per_thread
  priority: must
  statement: "A quota or expired-login item belongs to one thread: the PM's canonical chat or one project thread. It and a crashed turn's item read that thread's title and why the turn ended (\"Late parcels: quota ran out\"), an agent's own chat reads the agent's name, and both open the thread. On the phone the item's action stands under its title. A later session in the same thread settles it, and a session in a sibling thread or in the canonical chat leaves it waiting. The owner's settle or Dismiss of that chat after the end puts the item away too, of a crash as well, by the rule the sidebar reads (ontic.web.threads.req.settle_snooze), and bringing the chat back shows it again. Retry on a project thread's item starts the new session in that thread through `Runtime.start_session/2` with its thread id, on the thread's model when the tapped harness runs it."
- id: ontic.attention.title_count
  priority: must
  statement: "Home's document title reads \"(N) Home · Ontic\", as `ontic.web.shell.req.document_title` writes it, and `#nav-home` and the phone Threads tab carry N, where N is the number of rows in the Waiting on you index (`Ontic.Attention.state/1`) that the owner can act on. The rows of a linked machine that is out of reach stay in the index and count again once it is back. The number beside the greeting and the badges of the domain switch leave them out too. At zero the title reads \"Home · Ontic\" and the index lamp reads \"All clear\" when ontic.attention.no_agent allows it. A settle on one page updates N on every open page from the `attention` broadcast. A host whose seed set made no chief of staff (ontic.platform.seed_sets) reads the same, with no chief row in Your agents."
- id: ontic.attention.backlog_tripwire
  priority: must
  statement: "When `status.waiting` reports more than 20 pending items and holds older than 3 days as of `now`, the home lead line states that number and the age breakdown by kind. Nothing is filed: no bw ticket, no pending item. At 20 or fewer the lead line has no backlog sentence. mcpd cards and bw tickets never enter the figure."
- id: ontic.attention.uncited_lead_line
  priority: must
  statement: "Turns whose answer named no fact ask nothing of the owner, so Home does not mention them. On Settings, MCP, each program with uncited turns says beside its check how many it had over the last 7 days, that this can be left alone, what the rerun does and that old replies stay as they are, and offers Re-run acceptance (ontic.evals.chief_rerun). A program without one says nothing."
- id: ontic.attention.local_greeting
  priority: should
  statement: "The lead line greets the owner by the time of day in the zone they picked, else in their browser's (`Ontic.Stamp.preferences/0`), whatever offset `now` carries: Morning before 12:00, Afternoon before 18:00 and Evening after. While neither zone is known, the line says nothing about the time of day, so no greeting turns into another in front of them. The clock helpers home renders read the host zone's name once per boot, so a busy file server cannot hold up home."
- id: ontic.attention.morning_one_tap
  priority: must
  statement: "On a 390 x 844 viewport, a home seeded with eight items of mixed kinds (2 normal mcpd cards, 2 draft holds, 2 reports, the backfill digest and a conflict) reaches \"All clear\" with exactly one tap per item, on its index-row action or its object's primary button, in under 2 minutes from the first tap. A prod-target mcpd card adds only its typed short name to its one tap."
- id: ontic.attention.domain_focus
  priority: must
  statement: "Under a domain focus other than All (ontic.web.shell.req.domain_focus), Home shows and counts every Waiting on you row, hides the Your agents rows of the other domain that need nothing from the owner and shows a quiet line above, 'Showing work only. 2 personal agents hidden.', with Show all, which sets the focus back to All. A row's domain is its hold's or item's project, else its session's stored domain, else its agent's (the agent's project, else personal on a personal profile); a bw row takes its board's, a quota row its agent's or session's, a command routine's row its project's, else the routine's own; an mcpd card has none and shows under every focus. The chief of staff's and the Operator's rows always show, since Ontic's own agents with no project belong to no domain: a hold or item of theirs outside a project skips its session's stored domain, which is only its profile's. A cross-domain hold involves both domains, so it shows under every focus. The lead line, the title, the rail's Home badge, the phone dock and the Threads tab all count every row that waits, whatever the focus. Switching the focus redraws Home at once with no reload."
- id: ontic.attention.federated_home
  priority: must
  statement: "Ontic.Attention.state/1 adds the waiting items of the owner's other machines from their last snapshots in Ontic.Fleet.Store (Ontic.Fleet.Remote.rows/1), with no request over the network; a snapshot is built with fleet: false, so no row travels back to the machine it came from. A worker in a peer snapshot keeps its qualified handle for actions and its original ticket id and board key for duplicate checks. A peer's row is a Waiting on you row with source :peer, id peer-<instance>--<id>, its number after the machine's name (`<instance>/h-1`, since each machine counts its own, while a hold of this machine shows its bare number on every card), the machine's <.instance_tag> on its index row and object, the agent it names wearing that agent's stored mark (the item's own pick, else the pick the same snapshot's agents list holds for that name, and a neutral tile only for what names no agent or no pick), and only the decisions that machine takes; a kind or group outside the known ones is skipped, except a hold of a kind this release does not know, which shows its title with no decision and opens on that machine. A row names the thread it came from there (thread, which the snapshot sends as a slug, else the thread of its session), shown beside the machine's tag and opening it here. A peer that is not online keeps the rows of its last snapshot, marked down: their buttons are off and their object says the machine is out of reach, while this machine's rows stay enabled. Home shows one calm '<peer> offline' toggle beside the source lamps per such peer, whose <.sheet desk={:popover}> says its items stay here and they can act on them once it answers, when it was last seen, and offers Retry and Ask Operator. Your agents adds each peer's agents that are not off with the machine's tag and Open thread, which opens the live thread there. Under a Work or Personal focus a peer that serves the other domain only shows none of its rows, and the waiting count leaves them out. The ask, hold and cross-domain objects take down, as the sign-off object takes disabled."
- id: ontic.attention.shared_once
  priority: must
  statement: "One ticket of a shared board is one row of the flagged list, whichever linked machines see it (`Ontic.Attention.Shared`). A ticket is the same by its id with its link or its board's folder name, never the board's path, and by its id and title when an older release sends no board. This machine's row wins. When only linked machines have it, one copy stands, an online machine's first. What the owner settled here stays settled: a linked copy shows again only when its marker is newer than the ack, or its time when an older release sends no marker. Take my label off or Mark handled on a linked row writes the ack here too, so a third machine's copy does not take its place. A bw row's detail carries the marker."
- id: ontic.attention.card_asks
  priority: must
  stability: evolving
  statement: "The owner can ask about a card that waits, and the answer stays with the card. `Ontic.Cards.Asks` runs Claude or Codex once with no tools (`restricted` in `Ontic.House.Runner`) on the card, the questions before, the screened end of the conversation it comes from and the question. A question and its answer decide nothing, are not in the card's detail or digest, and reach no other agent. One question runs per card and four on a machine, each for two minutes at most. One that fails says in words that it could not be asked, and is not tried again or on the other program. A stopped one keeps no late answer, and one that a restart cut off is marked failed. An @ in the input gets a character that nobody sees after it, so Claude opens no file by it, and the answer has it back without. The rows are in card_asks, unaudited, with a question and an answer screened for secrets, and go 30 days after they were asked, once the card no longer waits."
- id: ontic.attention.card_chat
  priority: must
  stability: evolving
  statement: "Every card that can be asked about has Ask about this between what it says and its buttons, drawn by one component (`OnticWeb.Components.CardChat`) on Home and in the dialog of a count. It stands outside `data-own-words`, the card's last band with the note and the buttons, so an unsent question or a picture pasted there never goes with a decision. The question keeps a draft of its own, Cmd+Enter in it asks, and it refuses files. An answer shows by itself on every page that has the card open, with who answered and what was read folded under it, and Put this in my note copies its words into the note. A question that could not be asked says so in plain words, with the program's own small below, and comes back into the field. Stop ends the program. Send to the agent sends the words to its thread instead. A card from nobody Ontic knows asks once whether it is work or personal. A card that no login may answer offers no Ask, neither here nor on a linked machine: it reads Ask the agent, says why and sends the words to its thread, and one with no thread to write to takes no question. A linked machine's card offers it when that machine can. It is asked off the page's process: the button says Asking, Sending or Stopping meanwhile, a second tap does nothing, and the words stay in the field until the answer says that they went. In the workbench's full screen (ontic.web.threads.req.workbench_full) the open questions stand beside the card once both have 800 px, a third of the width with a scroll of their own and their field at the bottom, and with less they stand in the card. It is the same section in both places, so nothing typed is lost. A new question or answer scrolls its end and the field into sight, above the answer buttons that stick at the bottom of the workbench."
- id: ontic.attention.card_ask_domain
  priority: must
  statement: "A question about a work card never reaches a personal login, nor the other way round (`Ontic.Cards.Place`). The card's domain is the one its project and its session agree on, and of a message between the domains the sender's, without where it goes. A card of Ontic's own agents outside any project has the domain of their login, and no file is read for it. A card from nobody Ontic knows, such as mcpd's, has none: the owner picks it once, and a machine with one domain uses that. Without a pick of the owner (ontic.attention.card_ask_model) the login is the one that raised the card when it is Claude or Codex and of that domain, else this machine's default Claude and then Codex login of it. With none, a machine that reads the card over a link may answer with its own default login of that domain, and else nobody is asked. That is known before the owner types: `Ontic.Cards.Place.nobody/1` looks at all cards of a page in one go, and a linked machine says it with the card in its snapshot (asks_off, and asks_domain when only a login is missing). So does one that shares the card's project alone and takes no question about it. What a linked machine says of itself reads here with its name, never as This machine."
- id: ontic.attention.card_ask_model
  priority: must
  statement: "The owner picks a login and a model for the questions they ask on a card, one for each domain (`Ontic.Cards.Model`, job ask in job_models), from the logins that the small jobs may use (ontic.house.req.pick). It answers each question about a card of that domain, also one of a linked machine that has no login for it, in place of the login that raised the card. Without a pick, or while its login is off, signed out or marked with the other domain, the login and the model are those of ontic.attention.card_ask_domain."
- id: ontic.attention.card_ask_reads
  priority: must
  statement: "The model names what it wants to see, and `Ontic.Cards.Reads` reads it: the names in a folder, the lines that hold a text, or up to 200 lines of a file, five at once, three times and 96 KB in all for a question. It reads only in the folder where the session that raised the card worked and in the repos of the card's project, never in uploads or the vault, nor in a folder that holds the home folder. In a repository that is what git tracks or would, elsewhere what has no leading dot in its path. A path counts by where it really lies. Each result is screened for secrets, and one that cannot be is left out. The card lists what was read."
- id: ontic.attention.draft_asks
  priority: must
  statement: "The owner can change a draft by asking on its card. The answer to a question about a draft whose text can change may carry the new text of its fields. Ontic saves it as a version by the card (ontic.outbox.draft_revised), so it is screened, gets Show changes and Undo, and sends nothing. It is saved only over the version they asked about. When the draft changed after the question, or cannot take the text, the card shows the suggested text with Use this text, which saves it over the version on the screen, and nothing is saved before that tap. A stopped question changes nothing. A draft has one field, in the band with its buttons, reading Ask about this, or say what to change. While there are words in it, Ask and Send to the agent stand under it, beside Deny with these words and Send unchanged and pass this on. No button of the card takes a tap while the words are on their way as a question, and the field lets go of them once they went. With a file attached Ask sends nothing and says that a question takes words alone. The machine that holds the draft does all of it for a linked one. When a login of the linked one answers, that one saves the text through the draft's revise route there."
- id: ontic.attention.linked_card_asks
  priority: must
  statement: "A linked machine asks through the machine that holds the card: `POST /peer/v1/operator/approvals/:kind/:id/asks` with the question, the digest of the card they saw and an idempotency key, `GET` for the questions, whether the card waits and its detail now, and `POST .../asks/stop`. The holding machine picks the login and reads the files. When it has no login of the card's domain and the asking machine has, that one answers and keeps the question: `POST .../asks/source` with the digest gives it the card, the end of the conversation and the folders, and with `read` the files, all screened there first. A link for one domain asks only about cards of that domain, and a project that was opened to it is not enough. The text stays out of the request log."
- id: ontic.attention.remote_approvals
  priority: must
  statement: "A Scribe note carries its text and offers Approve and Skip on a linked machine whose link serves the project's domain (OnticWeb.Peer.ScribeNote). For any other machine the snapshot leaves the text out and a decision answers 403. The machine that holds the note reads it again at its source before it saves it, and a note from an older release offers nothing. A decision on a peer's row (Allow once, Allow for this session, Deny, Approve, Thumbs up, from Home's object, its index row's one-tap action or Cmd K's approval) goes to that machine through Ontic.Fleet.Remote.decide_approval/3 over its open channel, as POST /peer/v1/operator/approvals/:kind/:id with a fresh idempotency_key, within 5 seconds and never retried. OnticWeb.Peer.OperatorController takes it behind PeerAuth with the operator scope only, so an agent_work or agent_personal key gets 403, finds the row in its own state (Ontic.Attention.state(fleet: false)) and decides through the same public calls Home makes (Ontic.Holds.approve/3 and deny/4, Ontic.Attention.thumbs_up/2, approve_proposal/3, approve_draft/4, deny_draft/2, approve_card/3, deny_card/2), with the ledger actor {:owner, \"peer:<name>\"}; the Attention decisions take actor: and default to :owner. The ledger records the deciding peer when it claims a local draft for delivery or denies it. A repeated idempotency_key answers the first outcome from Ontic.Fleet.Store's 10-minute cache and runs nothing again; past the cache a row already decided answers 200 with outcome already, and a row that never waited answers 410. A high-risk card refuses an Approve with no short name (422 short_name) before anything reaches mcpd, and a card decision or a draft's Approve needs that machine's mcpd connected (409 no_mcpd), while a draft's Deny does not; while a peer's snapshot says capabilities.mcpd_cards is false, this machine keeps its cards' buttons and its drafts' Approve off. Each waiting item in a snapshot carries its detail (OnticWeb.Peer.OperatorController.detail/1: a hold's fields and the payload its object reads, a draft's sign-off with every cited fact and its review state, the If lines, the notices and the Approve label, or an mcpd card's rendering with its short name) and the digest of that detail (Ontic.Fleet.Remote.digest/1, SHA-256 over canonical JSON). Home draws a peer's ask, hold, cross-domain, draft or card row with the same object this machine draws for its own (ask_object/1, hold_object/1, cross_domain_object/1, signoff_object/1, card_object/1), with the machine's tag, so the owner sees the command, the message and its cited facts, or the query and the target's short name before they decide. Every decision but Deny sends back the digest of what they saw, and the peer refuses one that no longer matches its row with 409 and runs nothing. A question, a decision ask and a routine proposal show their words, options and recommendation and take their answer on Home, in their thread and behind the orange count: answer with the answers, or dismiss, for a question; decide with one of the options on offer and an optional note, or dismiss, for a decision ask; approve, with run_now for a proposed command, or deny, for a routine. What the owner typed stays on the page when the peer does not take it. A decision ask or a routine a peer on an older release sends bare offers no answer and says to update Ontic there. A row of the other kinds whose snapshot sent no detail offers Deny only. A detailed cross-domain row offers session approval only when the peer explicitly reports crosses_project as false. An unsupported session approval returns 422 with the available choices and leaves the hold pending. An ask that hit a workspace limit offers Raise to N permanently (raise_limit) from a peer that takes acts from here (`Ontic.Fleet.Protocol.takes_acts?/1`). A link that sees the ask only through an opened project gets no such offer and 403 for the decision, since the limit counts for the whole machine. A peer with no such route answers 404, which reads '<peer> is updating to a newer release'; Home locks the chosen row immediately and shows Sending to the peer while the request runs asynchronously. Cmd K on Home shares that lock. Success keeps the row locked until a snapshot removes it. Other rows stay responsive. Even after the same item gets a new digest, a refusal or timeout keeps the item visible with the reason inline and allows retry if the peer remains online. A closed channel leaves its rows on screen with actions disabled."
- id: ontic.attention.remote_home_actions
  priority: must
  statement: "Home never draws a peer's waiting row as a dead card, neither in the index nor on the line of its machine (ontic.attention.notes_line): every peer's object offers a decision, opens a page that shows it, or says on which machine to decide it, with rich detail or with the bare detail of an older snapshot. No other row of a peer opens a project page of that machine, and only a card about the machine itself (an update) opens /instances. Each waiting item in a snapshot of a kind Home settles carries where it opens (OnticWeb.Peer.OperatorController.detail/1): a bw ticket's ref, board name, GitHub link and project slug, a question's or a quota-ended turn's chat slug, and a note's, conflict's, agent change's or handover's project slug and path, with restore on an agent change Restore undoes and restart while a chat of that agent runs an older version, a digest's count of routine facts and what they leave out, with its project's slug when that project has a handover, skip on a handover step or a run to grade, the sources a handover step asks to approve, a conflict's label, draft and two sides, what an agent change changed field by field, and the chat slug of the agent a change or a note is about; Ontic.Fleet.Remote.rows/1 reads it into the row's meta, an older snapshot's as an empty map. A peer's bw object shows the ticket's ref muted after its title and Open ticket on its link, a question or quota object Open on <peer> at /instances/<peer>/chat/<slug>, a change or a note Open thread at its agent's thread there while that machine lists it, and an update Open on <peer> at the machine on /instances. A ticket with no link shows its board. The questions and the archive of a handover open that project's Handover tab here with Write them or Import it, a run to grade opens it with Grade it, and a digest opens it at its digest with Open the digest, each while that machine is in reach and takes acts from here (`Ontic.Fleet.Protocol.takes_acts?/1`). Any other handover row Approve does not fit says what to do on that machine's Handover tab, and a row with no decision says to decide it there. Beside it, when the peer takes acts from here, quota rows offer Mark handled, notes and conflicts Got it, changes Keep the change, a handover step or a run to grade Skip, a proposal of any kind Skip beside Approve when its detail says skip or carries a Scribe note's text, a handover step that proposes sources Approve while every source stands on the card, a conflict that came with its two sides Keep this one, Keep both and Combine in place of Got it, a change Restore undoes offers Restore, a change whose detail says restart Restart its sessions, and a digest whose detail counts routine facts the same Confirm N facts as here. Those two leave the row waiting, and Confirm has Undo. A machine on an older Ontic says neither, so its card has no such button; each goes through Ontic.Fleet.Remote.decide_approval/3 as mark_handled, settle, approve, keep, combine or restore, and the peer's OperatorController runs Ontic.Attention.ack/2, settle/2, skip/2, approve_sources/2, resolve_conflict/3, combine_conflict/3 or agent_change/3 with the actor {:owner, \"peer:<name>\"}, its digest and idempotency as for every other decision. Restore acts on the first tap, also when it brings Run free back; Home sends it with confirm_run_free true, which a peer on an older release still asks for. A competing Restore that already settled the item gives the peer HTTP 200 with outcome already. An independent edit that leaves it open gives HTTP 409. Mark handled on a quota row writes one quota_acks row keyed turn/<session id>, which no quota line's key matches. An ask to move a thread into a project takes no Got it from another machine either: it answers 409, says to open the thread there, and stays open. Every peer's object in reach wears the Your call lamp, whether it acts or only opens. A peer that refuses the decision as one it does not take reads '<peer> can't clear this from here yet. Update Ontic there.'; while the peer is out of reach the buttons are off and the links still open."
- id: ontic.attention.remote_stopped
  priority: must
  statement: "What stopped or waits on a linked machine with no hold shows on Home: a stuck session, a failed routine, a paused watch, a command routine that fails, the result of a command, a pull request watch with an error, a commitment that failed, a PM's proposal and a change a sweep found, each with the lamp, the words and the order of buttons its own machine draws. The snapshot's detail carries why the session stopped and its thread, the failed run's error (at most 1,000 characters), what the card says of the watch, the command's run or the proposal, or the part a sweep would take out with its counts, never a prompt, a script or whom a result did not reach. Where a run's own words name its folder or the agent that stopped it, they say it without the name (Ontic.CommandRoutines.Run.unnamed/1). Home offers Start it again, Open thread and Dismiss for a session, Run now, Dismiss and Open schedules for a routine, and Keep timer, Stop timer and Open thread for a watch, which every page calls a timer; a watch the daily limit holds offers no Keep timer. A failing command offers Run now, Send again when its text did not arrive, and Dismiss, a result Send again and Dismiss, a pull request watch Stop watching beside its links, a commitment Retry and Dismiss, a proposal Accept and Dismiss, and a sweep's change Save, unless the instructions changed since, and Skip. The decisions go through Ontic.Fleet.Remote.decide_approval/3 as mark_handled, run, dismiss, keep_watch, stop_watch, send_again, retry, approve, save and skip, and each but Stop timer needs the digest of what the owner saw. A card they answered is free again once its machine sends it with a new digest, such as the next failure of a routine that ran again. Ask Operator is not on these cards. A link for one domain gets a routine, a command or a watch under the rule /schedules follows (OnticWeb.LinkedSchedules.domain/1), and a commitment or a proposal when its project, session, thread and agent agree. One with no single domain stays on its machine. An older release sends these rows bare, so their card says to decide it there."
- id: ontic.attention.remote_quota_retry
  priority: must
  statement: "The card of a turn that hit its quota on a linked machine is the card its own machine draws (quota_retry): the reason with the reset time, one Retry button for each login that machine offers with what it has left, Open thread and Mark handled. Home and the dialog behind its count ask that machine once a visit, through the act retry_list of the thread, so it alone names the logins that may serve the thread's domain, and over a link for one domain only those of that domain. Retry is the thread's own act retry there with the id of the session the card stands for. That machine refuses it when the thread went on since or the login may not run it, and the card says why and takes another tap. A machine that does not answer retry_list, such as one on an older Ontic, gets no Retry button. The snapshot leaves out the login's name when the login is of another domain than the thread."
- id: ontic.attention.remote_undo
  priority: must
  statement: "Skip, Thumbs up, Got it on a note and Keep the change on a card of a linked machine show Undo, as on a card of this one (undo_rule, answered_stays). The answer of that machine names the change, and Undo sends it back there as the decision undo, through Ontic.Fleet.Remote.decide_approval/3. There OnticWeb.Peer.OperatorController runs Ontic.Attention.undo/2 only while that change is the one that settled the item, and only when this machine made it. Else it answers already, and the page says that it changed after they acted. A machine on an older Ontic names no change, and its card shows no Undo and says nothing of it. When the machine does not answer, the page says so and the Undo on the card, while it stands, takes another tap."
- id: ontic.attention.stopped_agent
  priority: must
  statement: "An agent that stands still is one row on Home: a chat whose last session crashed, hung or did not go on after a restart, and a worker that a restart stopped. The row is read from the sessions as they are now, so it leaves by itself once the agent goes on, in its own session or in a newer one, once its worker is stopped or merged, and once the thread is settled. A restart whose agents all went on shows nothing. The title is that of the thread or the worker, never its ref, and the body says why it stopped, with the reason that Recovery kept. Start it again is the thread's own Retry on the login it has, here and on a linked machine, and only for the session the row shows. A session that Retry does not take offers Open thread and Dismiss alone. Dismiss puts away that session's row."
- id: ontic.attention.every_card_clears
  priority: must
  statement: "Every kind of card Home draws has a control that clears it, with the least data the kind can have: an answer, or putting it away. This holds for a card of this machine and for one a linked machine sends with its detail. A machine too old to take an answer gets no control, and its card says where to decide (ontic.attention.remote_home_actions). test/ontic_web/remote_object_test.exs reads the kinds from the clauses of `OnticWeb.ObjectComponents.home_object/1`, so a kind added without such a control fails it."
- id: ontic.attention.live_operations_strip
  priority: must
  statement: "Ontic.Attention.live_operations/1 reads live operational counts and fleet host health from Postgres and cached peer snapshots without outbound network calls: active Ontic.Flows.Run records (queued or running), local and remote active workers (excluding finished :idle workers so counts match Ontic.Workers.active_count/0 on /instances), active and failing watched PRs, active watches with the soonest next_wake_at, and the local-plus-peer host health list (online, degraded, offline with active worker and flow counts). Home renders OnticWeb.Components.HomeOpsComponents.live_ops_strip/1 as #home-live-ops above #home-lead on the lane's left text edge, preserving #home-lead + #waiting-on-you. Below desk, both #home-live-ops rows stay single-row horizontal .o-edge-fade scroll strips with 44 px targets, flat on the canvas with no card around them (the card draws from the desk breakpoint), and a counter at zero steps aside there (ontic.web.shell.req.phone_rows), while #home (`grid-cols-1 min-w-0`), its flex wrappers (`min-w-0`), and #home-live-ops (`w-full min-w-0 max-w-(--o-layout-object)`) constrain intrinsic track width so waiting cards stay above the fold with zero horizontal overflow on 390 px phones and wrap cleanly on desktop. When no agent works and the worker, flow and watched PR counts are zero, Row 1 collapses to a quiet one-line summary ('No agent runs · N timers set', which says nothing about what waits on the owner right below) with next wake formatted through Ontic.Stamp; when active, Row 1 draws a breathing .o-live-dot while an agent, a worker or a flow runs, or a still ring otherwise. The still ring reads 'Waiting' for queued or waiting workers or queued flows and 'No agent runs' for watched PRs alone or no work. Row 1 shows clickable counter links with quiet badges (never orange), Working agents first, which counts what the sidebar and Your agents call Working and leads to Your agents, where those stand first, and a stuck-ink cue when watched PRs are failing. Row 2 draws compact <.instance_tag variant={:pill}> pills for local and peer hosts linking to /instances?tab=machines and /instances?tab=machines&item=<peer>. The strip comes with Home's first connected render, so #home-lead never moves down after it. Home subscribes to Ontic.Env.test_topic(\"flows\"), \"workers\", Ontic.PrWatcher.topic(), and Ontic.Watches.topic() so counters update live without a reload."
- id: ontic.attention.safe_batch_triage
  priority: must
  statement: "Ontic.Pending.settle_batch/3 atomically settles multiple safe, non-irreversible pending items under one shared ledger change_id so a single Undo restores the entire batch, refusing any unsafe or irreversible kind (:hold, :conflict, :proposal, :agent_changed, :handover_step, :grade_run, :thread_move) with {:error, :unsafe_item} and writing nothing. Ontic.Attention.batch_thumbs_up/1 confirms unreviewed facts and settles local :report and :digest items under one change_id; Ontic.Attention.batch_ack/1 settles safe local ackable rows (:quota, :stuck_session, safe :note items), and Got it, all N on the notes line gives it the notes alone; Ontic.Attention.batch_clear_stale/2 clears local safe items older than 3 days without confirming unreviewed facts; all three strictly refuse :draft, :tool_hold, :ask, :card, :cross_domain, :field_change, decision items, and peer rows. Inside #waiting-on-you, Home offers a <.segmented size=\"sm\"> By action | By project grouping toggle and one-click safe batch buttons ('Thumbs up all N', 'Mark N handled', and 'Clear N stale' beside #home-backlog) shown only when eligible visible items exceed one, with 1-click Undo toasts on pending-item batches. Home's open approval objects (OnticWeb.ObjectComponents.home_object/1, ask_object/1, hold_object/1, cross_domain_object/1, signoff_object/1, card_object/1, remote_object/1) show quiet project and machine attribution in By action mode and keep the action-row budget of at most one non-tertiary button and one orange irreversible action per item."
- id: ontic.attention.linked_batch
  priority: must
  statement: "Thumbs up all, Mark handled and Clear stale on Home take the rows of linked machines too, and their counts hold them (`Ontic.Attention.linked_batch/2`). The rows here settle at once in one change. Each linked row goes to its own machine as one decision with the digest that was drawn, by the path of its card (ontic.attention.remote_home_actions), so that machine's checks and domains hold: thumbs_up for a report or digest, mark_handled for a quota turn or a stopped session, settle for a note, and clear for a report, digest or note of more than 3 days, which confirms no fact and which that machine refuses for anything newer. A row whose machine is away stays and is not counted. One that fails stays, opens and says why, and the toast counts those. One Undo takes back all that was done, here and there, when every part of it can be. A machine whose Ontic is too old (`Ontic.Fleet.Protocol.too_old?/1`) keeps its old items, and a line beside Clear stale names it."
  stability: evolving
- id: ontic.attention.approval_place
  priority: must
  statement: "An approval says where it comes from in its head, on this machine as on a linked one: the thread it was asked in, by title and as a link, and the machine as `<.instance_tag>`. It holds for an ask, a held call, a field change, a cross-domain message, a draft's sign-off and a proposed routine on Home (a helper's names its parent's thread). In its own thread and in the dialog of ontic.web.shell.req.quick_act the title above already names the thread, so the card names the machine alone. An mcpd card has no thread and names the machine. On a call the gate reads as a delete (`Ontic.Holds.delete?/1`: a delete outside the working folders, a remote delete or an SQL delete, held or asked in Ask me), Deny is the filled button, on the --o-safe-* tokens, and Approve or Allow once is bordered, on Home, in a thread, in the dialog and in a worker's compact hold row. The buttons keep their places."
```

```spec-scenarios
- id: ontic.attention.scn.domain_focus_home
  covers:
    - ontic.attention.domain_focus
  given:
    - "a report from a work project's PM and a report from a personal project's PM, both waiting"
  when:
    - "the owner taps Work, then Show all"
  then:
    - "under Work Home still lists both reports, and the title and the rail's badge count 2; the personal PM leaves Your agents only while it needs nothing"
    - "Show all brings every agent back and the line goes"
- id: ontic.attention.scn.all_sources_render
  covers:
    - ontic.attention.six_sources
  given:
    - "a fake poller holding one normal-risk card for a sql-mcp write and one card submitted for draft hold h-27"
    - "draft hold h-27 waiting with its hold pending item, and one open report from the Triage PM"
    - "a fake bw returning bw-2x8 labeled needs-owner on the triage board and bw-4c1 labeled human on Ontic's board"
    - "a Triage PM session that ended with reason quota, and the chief of staff and the Triage PM idle"
  when:
    - "a home LiveView mounts"
  then:
    - "#waiting-index has exactly 4 rows: the sql-mcp card, h-27, the report and the quota turn, with h-27 shown once, and #waiting-flagged lists bw-2x8 and bw-4c1"
    - "Your agents lists the chief of staff and the Triage PM with their states"
- id: ontic.attention.scn.unlisted_board_and_label_ignored
  covers:
    - ontic.attention.six_sources
  given:
    - "configured boards triage and ontic, and a bw registry that also lists a scratch board eval-fixture holding a needs-owner ticket"
    - "the triage board holding bw-7aa labeled bug only"
  when:
    - "AttentionRefresh runs"
  then:
    - "the fake bw recorded reads for the triage and ontic boards and none for eval-fixture"
    - "#waiting-flagged has no row for the eval-fixture ticket or for bw-7aa"
- id: ontic.attention.scn.cron_and_mount
  covers:
    - ontic.attention.refresh_cadence
  given:
    - "the runtime Oban config and a fake bw that counts reads per board"
  when:
    - "a home LiveView mounts connected"
  then:
    - "AttentionRefresh is scheduled with the crontab '*/5 * * * *'"
    - "the first check asks the index to load each configured board"
- id: ontic.attention.scn.viewer_gates_reads
  covers:
    - ontic.attention.refresh_cadence
  given:
    - "a configured fake board that counts each read, and a fake clock"
  when:
    - "an hour of cron checks run without a viewer, then a signed-in page checks twice at the freshness boundary"
  then:
    - "there is one bw read in the hour with no viewer, the first since the start, and no duplicate read on the 60-second boundary"
    - "at 61 seconds an unchanged result advances the check time and sends no attention broadcast"
- id: ontic.attention.scn.home_tick_cost
  covers:
    - ontic.attention.home_ticks
  given:
    - "Home has made three round trips to another thread"
  when:
    - "the old tokens and then the current token reach Home with no change in ended turns"
  then:
    - "only the current token schedules another tick and it reads one query"
- id: ontic.attention.scn.live_agent_presence
  covers:
    - ontic.attention.home_ticks
  given:
    - "Home stays open while Triage PM is off"
  when:
    - "Triage PM starts a session and becomes idle"
  then:
    - "the rail and Your agents both show Idle without waiting for the minute tick"
- id: ontic.attention.scn.worker_stream_and_cap
  covers:
    - ontic.attention.worker_card_updates
  given:
    - "one running worker with a dotted ticket reference and twenty-two stopped workers"
  when:
    - "a reload leaves the workers unchanged, then a reload changes the running worker"
  then:
    - "the page shows twenty stopped cards and its button shows the other two on request"
    - "only the changed card is sent, and both clock labels resolve by id and use the original start time"
- id: ontic.attention.scn.canary_binary_and_backstop
  covers:
    - ontic.attention.canary_binary_changes
  given:
    - "a fake harness shim, its resolved executable and a clock"
  when:
    - "the clock advances hour by hour, the executable and then the shim are replaced, and a day passes"
  then:
    - "the canary probes at boot, after each replacement and at the 24-hour backstop"
    - "a path resolution runs at boot, after the shim replacement and at the backstop"
- id: ontic.attention.scn.telemetry_without_measurements
  covers:
    - ontic.attention.no_empty_poller
  given:
    - "no periodic measurements to collect"
  when:
    - "web telemetry starts"
  then:
    - "the supervisor has no poller child"
- id: ontic.attention.scn.age_at_minute_boundary
  covers:
    - ontic.attention.checked_age
  given:
    - "a successful source check"
  when:
    - "the fake clock advances from 59 to 60 seconds past the check"
  then:
    - "checked just now becomes checked 1 min ago"
- id: ontic.attention.scn.missing_board_skipped
  covers:
    - ontic.attention.refresh_cadence
  given:
    - "configured boards triage, ontic and a third whose path no longer exists"
    - "bw-2x8 labeled needs-owner on triage and bw-4c1 labeled human on ontic"
  when:
    - "AttentionRefresh runs"
  then:
    - "#waiting-flagged lists bw-2x8 and bw-4c1"
    - "no lamp names bw"
- id: ontic.attention.scn.bw_fails
  covers:
    - ontic.attention.failing_source_lamp
  given:
    - "bw-2x8 read at 09:00 and a normal-risk mcpd card waiting"
    - "the fake bw failing on every board from 09:05"
  when:
    - "AttentionRefresh runs at 09:05"
  then:
    - "home shows a lamp naming bw"
    - "bw-2x8's Ask its agent what it needs and Take my label off buttons are disabled"
    - "the card's Approve stays enabled"
- id: ontic.attention.scn.lamp_clears
  covers:
    - ontic.attention.failing_source_lamp
  given:
    - "the bw lamp lit after a failed check at 09:05"
  when:
    - "the fake bw answers again and AttentionRefresh runs at 09:10"
  then:
    - "no lamp names bw and bw-2x8's buttons are enabled"
- id: ontic.attention.scn.lamp_sheet_retry
  covers:
    - ontic.attention.failing_source_lamp
  given:
    - "the bw lamp lit because the active export on triage failed"
  when:
    - "the owner taps the bw lamp, then Retry after the board answers again"
  then:
    - "a sheet under the lamps names the bw error in words, shows bw's message and says when bw last answered"
    - "Retry reads bw alone, and the lamp and the sheet close"
- id: ontic.attention.scn.two_lamps_retry
  covers:
    - ontic.attention.failing_source_lamp
  given:
    - "the bw and mcpd lamps lit, and mcpd's Retry waiting on a slow read"
  when:
    - "the owner opens bw's sheet and taps its Retry, then mcpd answers, then a background refresh clears bw and bw fails again"
  then:
    - "bw's Retry starts a read of its own while mcpd's is still running"
    - "mcpd's answer clears its lamp and leaves bw's sheet open"
    - "bw's sheet closes when bw answers and does not reopen when bw fails again"
- id: ontic.attention.scn.one_board_fails
  covers:
    - ontic.attention.one_board_fails
  given:
    - "configured boards triage and ontic, bw-2x8 labeled needs-owner on triage and bw-4c1 labeled human on ontic"
    - "the active export on triage failing"
  when:
    - "AttentionRefresh runs and home renders"
  then:
    - "#waiting-flagged lists bw-4c1 with Take my label off enabled, and no row for bw-2x8"
    - "the bw lamp reads 'bw board not answering', and its sheet names triage's path and the error"
- id: ontic.attention.scn.every_row_tap
  covers:
    - ontic.attention.index_primary_actions
  given:
    - "a handover_step item and a grade_run item on the triage project, and a report waiting"
  when:
    - "the owner taps each index row's title"
  then:
    - "the handover_step and grade_run rows open the triage Handover tab at their item"
    - "the report row opens its object in its own row"
    - "the Your call label carries no click"
- id: ontic.attention.scn.four_minutes
  covers:
    - ontic.attention.checked_age
  given:
    - "a bw row whose source last checked successfully at 09:00"
  when:
    - "home renders with now at 09:04:30"
  then:
    - "the row reads 'checked 4 min ago'"
- id: ontic.attention.scn.failing_source_ages
  covers:
    - ontic.attention.checked_age
  given:
    - "a bw row whose source last checked successfully at 09:00 and failed at 09:05 and 09:10"
  when:
    - "home renders with now at 09:12"
  then:
    - "the row reads 'checked 12 min ago'"
- id: ontic.attention.scn.refresh_reads_people
  covers:
    - ontic.attention.refresh_writes_no_facts
  given:
    - "bw-2x8 titled 'breaker thresholds'"
    - "the row counts of facts, fact_sources, nodes and sources, and a fake harness that records every start"
  when:
    - "AttentionRefresh runs and succeeds"
  then:
    - "the four row counts are unchanged"
    - "the fake harness recorded zero starts"
- id: ontic.attention.scn.failing_refresh_writes_nothing
  covers:
    - ontic.attention.refresh_writes_no_facts
  given:
    - "a fake bw that raises on the triage board"
  when:
    - "AttentionRefresh runs"
  then:
    - "facts, fact_sources, nodes and sources gain no row"
- id: ontic.attention.scn.flag_removed
  covers:
    - ontic.attention.flagged_list
    - ontic.attention.acks_through_ledger
  given:
    - "bw-2x8 titled 'breaker thresholds' labeled needs-owner on the triage board, which refuses the first change"
  when:
    - "the owner taps Take my label off twice, then Undo"
  then:
    - "after the first tap the reason shows, the ticket is still listed and attention_acks is empty"
    - "after the second the label is off, one attention_acks row with kind bw holds the key and the marker and no title, and the ticket is gone"
    - "Undo puts the label back and the ticket is listed again"
- id: ontic.attention.scn.flagged_for_later
  covers:
    - ontic.attention.flagged_list
  given:
    - "tickets with the owner's label: one open, one deferred to a later day with a question, one whose day has come, one deferred with no day, and two that an open ticket blocks, one of them with a question"
  when:
    - "AttentionRefresh runs, then the blocker closes and it runs again"
  then:
    - "the list has the open one, the one whose day has come, the one with no day and the blocked one with a question"
    - "after the blocker closes it has the other blocked one too, and the deferred one still not"
- id: ontic.attention.scn.flagged_asks_once
  covers:
    - ontic.attention.flagged_list
  given:
    - "bw-2x8 labeled needs-owner and nothing else waiting"
  when:
    - "home renders and the owner taps Ask its agent what it needs, and a page opened before that taps it too"
  then:
    - "Home says All clear and '1 ticket has a question for you', and no page counts it"
    - "the Triage PM got one message that names bw-2x8 and its board and not its title"
    - "the row says when they asked, and offers it again only after the ticket is flagged anew"
- id: ontic.attention.scn.card_with_ticket
  covers:
    - ontic.attention.card_with_ticket
  given:
    - "gd-1 on a private board, labeled bug and needs-owner"
  when:
    - "an agent asks with decisions.ask and the ticket gd-1, the owner answers Morning with a note, and the board refuses the first try of the job"
  then:
    - "gd-1 leaves the flagged list when the card opens and does not come back, not after the refusal either"
    - "after the next try gd-1 has one comment with Morning and the note, and only the label bug"
    - "gd-1 stands in the flagged list again only once it is labeled anew"
- id: ontic.attention.scn.unread_slack_stays_in_slack
  covers:
    - ontic.attention.six_sources
  given:
    - "two unread Slack conversations and bw-2x8 waiting, and a linked machine on an older release that sends two Slack rows"
  when:
    - "home renders and a refresh runs"
  then:
    - "#waiting-index has no row, bw-2x8 stands in #waiting-flagged alone, the title counts nothing and no batch button shows"
    - "mcpd got no slack_unreads call"
- id: ontic.attention.scn.same_marker_stays_settled
  covers:
    - ontic.attention.ack_until_newer_marker
  given:
    - "an ack for bw-2x8 at the marker it shows"
  when:
    - "the next two refreshes report bw-2x8 with the same marker"
  then:
    - "#waiting-flagged has no bw-2x8 row after either refresh"
- id: ontic.attention.scn.bw_comment_then_relabel
  covers:
    - ontic.attention.ack_until_newer_marker
  given:
    - "bw-2x8 settled while labeled needs-owner"
  when:
    - "a comment is added to bw-2x8 and a refresh runs, then needs-owner is removed and applied again and another refresh runs"
  then:
    - "after the first refresh bw-2x8 is not in #waiting-flagged"
    - "after the second refresh bw-2x8 is back in #waiting-flagged"
- id: ontic.attention.scn.index_buttons
  covers:
    - ontic.attention.index_primary_actions
  given:
    - "waiting items: a normal-risk sql-mcp card, a report, a quota-ended Triage PM turn whose best allowed profile is Claude k3, a conflict, draft hold h-27 and a high-risk shell-mcp card"
  when:
    - "home renders #waiting-index"
  then:
    - "the card row carries Approve, the report row Thumbs up and the quota row 'Retry on Claude k3'"
    - "the conflict, h-27 and high-risk rows carry no action button and each opens its object in place when tapped"
- id: ontic.attention.scn.one_tap_from_index
  covers:
    - ontic.attention.index_primary_actions
  given:
    - "a waiting report from the Triage PM and a title reading '(4) Home · Ontic'"
  when:
    - "the owner taps Thumbs up on the report's index row"
  then:
    - "no confirm dialog opens, the report is settled and the title reads '(3) Home · Ontic'"
- id: ontic.attention.scn.combine_on_home
  covers:
    - ontic.attention.conflict_object
  given:
    - "open conflicts on /expense-policy status, between \"Live since 10-17 with all 80 UF and CF client pages, 13 days before the 10-30 target\" from Slack on Oct 18 and \"Shipped to prod on Cedar 0.98.0, live in the prod Slack app since 10:27Z on 2026-10-17; epic cedar-srj closed. Only the owner and Zuri can use it.\" from an archived conversation on Oct 17, and on Janet status"
  when:
    - "the owner opens Home, taps Combine on the /expense-policy status object and taps Save"
  then:
    - "the object's title reads \"/expense-policy status\", its sides read \"Slack, Oct 18\" and \"Archived conversation, Oct 17\", and no f- ref shows on it"
    - "the editor holds the Shipped text followed by the Live since sentence"
    - "after Save one confirmed fact holds that text, no conflict on /expense-policy status is open, a toast offers Undo, and Janet status still waits with Keep this one and Keep both"
- id: ontic.attention.scn.combine_in_fact_panel
  covers:
    - ontic.attention.conflict_object
  given:
    - "the same two conflicts, each opened from a side's fact row on the project page"
  when:
    - "the owner taps Combine and Save in the /expense-policy status fact panel, and Keep this one on the other side of Janet status"
  then:
    - "the panel shows both sides with no f- ref, Save leaves one fact, moves the panel to it and opens no conflict on /expense-policy status"
    - "Keep this one leaves the kept side standing, the shown side replaced by it, and moves the panel to the kept side"
- id: ontic.attention.scn.draft_lists_facts
  covers:
    - ontic.attention.signoff_lists_facts
  given:
    - "draft hold h-27, a status note to Zuri Yale, citing unreviewed f-7k2q9mx and f-3m8wq2p and confirmed f-9d4tr6k"
  when:
    - "its sign-off object renders on home"
  then:
    - "it lists all three facts with their review states, an 'If you approve' line and an 'If you deny' line"
    - "its approve button reads 'Approve and confirm 2 facts'"
- id: ontic.attention.scn.approve_confirms_cited
  covers:
    - ontic.attention.signoff_lists_facts
  given:
    - "the same h-27 object and a fake mcpd that reports the draft sent"
  when:
    - "the owner taps 'Approve and confirm 2 facts'"
  then:
    - "the decide request carries hold key h-27"
    - "f-7k2q9mx and f-3m8wq2p read confirmed and f-9d4tr6k is unchanged"
- id: ontic.attention.scn.all_confirmed_plain_approve
  covers:
    - ontic.attention.signoff_lists_facts
  given:
    - "draft hold h-28 citing only confirmed f-9d4tr6k, rendered in the Triage PM thread"
  when:
    - "the object renders"
  then:
    - "its approve button reads 'Approve'"
- id: ontic.attention.scn.expired_card
  covers:
    - ontic.attention.hold_state_lines
  given:
    - "draft hold h-27 whose mcpd card expired at 19:17 yesterday"
  when:
    - "its sign-off object renders"
  then:
    - "it reads 'The mcpd card expired. Approve here sends it.' and Approve is enabled"
- id: ontic.attention.scn.decided_in_slack
  covers:
    - ontic.attention.hold_state_lines
  given:
    - "draft hold h-29 approved through the Slack DM at 09:13"
  when:
    - "the poll reports the decision and home renders"
  then:
    - "the object reads 'Decided in Slack at 09:13' with no Approve or Deny button"
    - "h-29 has no row in #waiting-index"
- id: ontic.attention.scn.prod_card_needs_name
  covers:
    - ontic.attention.prod_card_short_name
  given:
    - "a high-risk shell-mcp card whose target short name is cedar-prod"
  when:
    - "the owner opens its object, types 'cedar-pro', then types 'cedar-prod' and taps Approve"
  then:
    - "the index row showed no action button"
    - "Approve stayed disabled while the field held 'cedar-pro'"
    - "the decide request carries 'cedar-prod'"
- id: ontic.attention.scn.draft_one_tap
  covers:
    - ontic.attention.prod_card_short_name
  given:
    - "a draft Slack reply whose card mcpd marks high risk, with the short name '1764838800.000100)'"
  when:
    - "the owner taps Approve on it, while its card is live and again on one whose card expired"
  then:
    - "the object shows no short-name field"
    - "each tap sends one decide request with the card's digest and that short name"
- id: ontic.attention.scn.prod_card_deny
  covers:
    - ontic.attention.prod_card_short_name
  given:
    - "a high-risk shell-mcp card whose target short name is cedar-prod, with the field empty"
  when:
    - "the owner taps Deny on its object"
  then:
    - "the card is denied with that one tap"
- id: ontic.attention.scn.report_confirms
  covers:
    - ontic.attention.thumbs_up_scope
  given:
    - "a Triage PM report listing unreviewed f-7k2q9mx and f-3m8wq2p"
  when:
    - "the owner taps Thumbs up on it"
  then:
    - "the report is settled and both facts read confirmed"
- id: ontic.attention.scn.digest_settles_only
  covers:
    - ontic.attention.thumbs_up_scope
  given:
    - "the backfill digest covering 412 unreviewed facts"
  when:
    - "the owner taps Thumbs up on the digest"
  then:
    - "the digest is settled and all 412 facts still read unreviewed"
- id: ontic.attention.scn.routine_confirm
  covers:
    - ontic.attention.routine_confirm
  given:
    - "a backfill digest whose run wrote two plain facts, one in an open conflict, one an agent changed, one under a proposed link kind and one about a node of the other domain"
  when:
    - "Home loads and the owner taps Confirm 2 facts, then Undo in its toast"
  then:
    - "the block reads 2 facts and 4 more need you: 1 conflict, 1 changed by an agent, 1 new kind and 1 in another domain"
    - "Confirm confirms the two plain facts in one change and leaves the digest waiting and the other four unreviewed"
    - "Undo returns the two to unreviewed"
- id: ontic.attention.scn.thumbs_up_undo
  covers:
    - ontic.attention.undo_rule
  given:
    - "a report listing unreviewed f-7k2q9mx and confirmed f-9d4tr6k"
  when:
    - "the owner taps Thumbs up and then Undo in its toast"
  then:
    - "the report is waiting again, f-7k2q9mx reads unreviewed and f-9d4tr6k still reads confirmed"
- id: ontic.attention.scn.own_words
  covers:
    - ontic.attention.own_words
  given:
    - "a decision with the options A and B, open in its thread and on Home"
  when:
    - "the owner types A, but with the menu of B. and presses Send as my answer"
  then:
    - "the card says You answered: A, but with the menu of B. with Undo and a field for a note"
    - "the agent reads the words as the answer, and the decision holds the question and the words"
- id: ontic.attention.scn.whole_words
  covers:
    - ontic.attention.whole_words
  given:
    - "a decision whose question holds a numbered list, and a routine with 20 lines of instructions, here and on the linked machine annex"
  when:
    - "the owner opens the thread and Home"
  then:
    - "each card draws the list as a list"
    - "the routine shows its first lines as written, and Show all opens the rest in place"
    - "folded on Home, the routine's row offers no Approve"
- id: ontic.attention.scn.question_shows
  covers:
    - ontic.attention.question_shows
  given:
    - "a decision about home.png, plan.html, a pull request and a file that is gone"
  when:
    - "the files are deleted, and the owner taps the tile of home.png on the card and then Yes under it"
  then:
    - "the agent read which file is missing, and the question opened"
    - "the picture shows from its copy, and the card says You chose Yes. with Undo"
- id: ontic.attention.scn.question_shows_text
  covers:
    - ontic.attention.question_shows
  given:
    - "a decision about notes.md and run.log, and an older one whose card says without a reason that plan.md cannot be shown"
  when:
    - "the owner opens each, here and from a linked machine"
  then:
    - "notes.md shows as prose and run.log as written, also after the files are deleted"
    - "plan.md opens as it is now, and says so, or says why it cannot be shown"
- id: ontic.attention.scn.question_shows_back
  covers:
    - ontic.attention.question_shows
  given:
    - "a decision of a linked machine about two pictures, open large, with a note typed under them"
  when:
    - "that machine stops, the owner goes on to the picture that did not come yet, and the machine starts again"
  then:
    - "a frame as large as the picture says that the machine is out of reach and since when"
    - "the picture takes its place without a tap, and the note is still there"
- id: ontic.attention.scn.decision_undo
  covers:
    - ontic.attention.decision_undo
  given:
    - "the Triage PM's decision The bridge with the options Yes and Later and no recommendation, open on two pages of Home"
  when:
    - "the owner taps Later on one page, Undo on the other, then Yes, and 6 seconds pass"
  then:
    - "both options look alike, and both pages say You chose Later. with Undo and count one item less"
    - "after Undo both pages offer the options again and the PM heard nothing"
    - "the PM hears Yes once, and Undo is gone"
- id: ontic.attention.scn.kind_approval_undo
  covers:
    - ontic.attention.undo_rule
  given:
    - "the Triage PM's proposal of the kind Customer org (customer_org) waiting on home"
  when:
    - "the owner taps Approve on its object and then Undo in its toast"
  then:
    - "customer_org reads proposed again and its proposal waits on home with Approve"
- id: ontic.attention.scn.no_undo_on_irreversible
  covers:
    - ontic.attention.undo_rule
  given:
    - "draft holds h-27 and h-28 and a quota-ended Triage PM turn"
  when:
    - "the owner approves h-27, denies h-28 and taps 'Retry on Claude k3'"
  then:
    - "each of the three toasts has no Undo button"
- id: ontic.attention.scn.retry_with_handoff
  covers:
    - ontic.attention.quota_retry
  given:
    - "a Triage PM turn on Claude work that ended with reason quota at 08:40 with a reset at 13:00"
    - "agent-usage --headroom reporting Claude k3 90 and Codex work 75, and a fake harness that records each start and its first prompt"
  when:
    - "the quota object renders and the owner taps 'Retry on Claude k3'"
  then:
    - "the object named the quota and 13:00 and listed 'Retry on Claude k3' before 'Retry on Codex work'"
    - "the fake harness recorded one start on Claude k3 whose first prompt carries the ended turn's handoff"
    - "the quota item is settled"
- id: ontic.attention.scn.login_expired_retry
  covers:
    - ontic.attention.quota_retry
  given:
    - "a chief of staff turn on Claude personal that ended with reason login_expired"
  when:
    - "the quota object renders"
  then:
    - "it names the expired login and offers Retry only on profiles ontic.domains.req.retry_list allows, never on Claude personal"
- id: ontic.attention.scn.title_counts_rows
  covers:
    - ontic.attention.title_count
  given:
    - "11 rows in #waiting-index and two home pages open"
  when:
    - "the owner taps Thumbs up on a report on the first page"
  then:
    - "both pages' titles read '(10) Home · Ontic' and #nav-home carries 10 on both"
- id: ontic.attention.scn.all_clear
  covers:
    - ontic.attention.title_count
  given:
    - "one waiting report and nothing else waiting"
  when:
    - "the owner taps Thumbs up on it"
  then:
    - "the title reads 'Home · Ontic' and the Waiting on you lamp reads 'All clear'"
- id: ontic.attention.scn.twenty_one_old
  covers:
    - ontic.attention.backlog_tripwire
  given:
    - "now at 2026-12-08 09:00, 21 pending items and holds older than 3 days (12 report, 6 conflict, 3 hold), 5 younger reports, and 4 live mcpd cards older than 3 days"
    - "a fake bw that records every create"
  when:
    - "home's lead line renders after a refresh"
  then:
    - "the lead line states 21 items waiting more than 3 days, with report 12, conflict 6 and hold 3"
    - "the fake bw recorded no create"
- id: ontic.attention.scn.twenty_old
  covers:
    - ontic.attention.backlog_tripwire
  given:
    - "20 pending items older than 3 days and 2 bw tickets needing the owner"
  when:
    - "home's lead line renders after a refresh"
  then:
    - "the lead line has no backlog sentence"
- id: ontic.attention.scn.codex_uncited
  covers:
    - ontic.attention.uncited_lead_line
  given:
    - "2 uncited turns in Codex sessions and none in Claude sessions"
  when:
    - "the MCP page renders and the owner taps Re-run acceptance beside Codex"
  then:
    - "Codex reads 2 turns, Claude reads none and Home names neither"
    - "the page navigates to the triage project's Handover tab"
- id: ontic.attention.scn.no_uncited
  covers:
    - ontic.attention.uncited_lead_line
  given:
    - "no turn marked uncited on any harness"
  when:
    - "the MCP page renders"
  then:
    - "no program mentions it or offers Re-run acceptance"
- id: ontic.attention.scn.ten_items_phone
  covers:
    - ontic.attention.morning_one_tap
  given:
    - "an e2e release seeded with 2 normal mcpd cards, 2 draft holds, 2 reports, the backfill digest and a conflict"
    - "playwright-cli session ontic-d2 at 390 x 844"
  when:
    - "the run settles each item with its index-row action or its object's primary button, then waits for the next AttentionRefresh"
  then:
    - "the run used exactly 8 taps and the Waiting on you lamp reads 'All clear' less than 2 minutes after the first tap"
- id: ontic.attention.scn.prod_card_in_morning
  covers:
    - ontic.attention.morning_one_tap
  given:
    - "the same seeded release plus a high-risk shell-mcp card for cedar-prod"
  when:
    - "the run types 'cedar-prod' into that card's object and taps Approve"
  then:
    - "that card settles with the typed name and one tap, and no other item needs more than one tap"
```

```spec-verification
- kind: tagged_tests
  covers:
    - ontic.attention.command_rows
    - ontic.attention.machine_updates
    - ontic.attention.restart_sessions
    - ontic.attention.cross_domain_object
    - ontic.attention.six_sources
    - ontic.attention.refresh_cadence
    - ontic.attention.home_ticks
    - ontic.attention.worker_card_updates
    - ontic.attention.worker_setup_lookup
    - ontic.attention.canary_binary_changes
    - ontic.attention.no_empty_poller
    - ontic.attention.failing_source_lamp
    - ontic.attention.one_board_fails
    - ontic.attention.checked_age
    - ontic.attention.refresh_writes_no_facts
    - ontic.attention.acks_through_ledger
    - ontic.attention.ack_until_newer_marker
    - ontic.attention.slack_never_replies
    - ontic.attention.index_primary_actions
    - ontic.attention.conflict_object
    - ontic.attention.flagged_list
    - ontic.attention.signoff_lists_facts
    - ontic.attention.hold_state_lines
    - ontic.attention.prod_card_short_name
    - ontic.attention.thumbs_up_scope
    - ontic.attention.routine_confirm
    - ontic.attention.undo_rule
    - ontic.attention.answered_stays
    - ontic.attention.own_words
    - ontic.attention.draft_edit
    - ontic.attention.linked_draft_edit
    - ontic.attention.card_thread_titles
    - ontic.attention.question_shows
    - ontic.attention.whole_words
    - ontic.attention.held_up_first
    - ontic.attention.decision_undo
    - ontic.attention.quota_retry
    - ontic.attention.title_count
    - ontic.attention.backlog_tripwire
    - ontic.attention.uncited_lead_line
    - ontic.attention.morning_one_tap
    - ontic.attention.domain_focus
    - ontic.attention.federated_home
    - ontic.attention.shared_once
    - ontic.attention.card_asks
    - ontic.attention.card_chat
    - ontic.attention.card_ask_domain
    - ontic.attention.card_ask_model
    - ontic.attention.card_ask_reads
    - ontic.attention.draft_asks
    - ontic.attention.linked_card_asks
    - ontic.attention.remote_approvals
    - ontic.attention.kept_answers
    - ontic.attention.remote_home_actions
    - ontic.attention.remote_stopped
    - ontic.attention.remote_quota_retry
    - ontic.attention.dismiss_commitment
    - ontic.attention.approval_place
    - ontic.attention.failed_routine_dismiss
```
