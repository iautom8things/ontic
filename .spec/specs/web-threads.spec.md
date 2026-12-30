# Threads and the session reader

The thread is where the owner talks to an agent. `ThreadLive` serves Home at / (`:home`), which has no thread, and every chat agent's or worker's thread at /chat/:slug (`:show`) from one socket, so moving between threads is a patch. Entries stream in as the harness reports them, agent answers carry citation chips, and the composer sends on Enter. Opening a thread loads its latest turns, or the since card if there are no messages, and starts nothing until they send their first message, which starts the session through `Runtime.start_session/2`. Typing starts nothing, so a draft never leaves a session record behind. `ThreadsLive` at /threads is the phone's thread list. `SessionsLive` at /sessions lists session records, and `SessionLive` at /sessions/:id reads one past conversation straight from the harness's own storage.

Intent: the spec's page Must Haves and the operator job drive this subject. Job step 3 is opening the Triage PM and asking: a fresh session already knows the project, opens with "since you were here", and its answer cites its sources. Step 7 is swapping an agent's harness with one select. Target 4 says closing the page or locking the phone never interrupts a running turn, and reopening shows everything that happened. The spec adds that each agent has at most one live session that every device attaches to, that they can stop a turn and send a message to redirect it, and that past conversations read as the harness stored them, unredacted. Reading 12 of the refined plan settles mid-turn messages: they wait in Ontic and go at the turn's end, and Send now on a queued bubble stops the turn and sends that message in one tap. The red team named the gaps this subject closes: reattach and mid-turn messages had no rules (04a T21), the phone's tab bar fought the composer row (04d M1), template and system agents leaked into thread lists (04d M5), deep links to settled or unknown items had no state (04d M7), /threads had no empty state (04d L8), and the harness swap asked for a confirm even with no turn running (04e M6). Round 2 of the design reference (06) adds the session reader with its record, the Ask me approval object with Allow once and Deny (plus Allow for this session for calls the gate allows, from the owner's friction ruling of 2026-12-04), and crash and quota-ended turns with Retry on allowed profiles, most headroom first.

Six stages advance it. A3b mounts the home placeholder at / ("All clear. Nothing waits on you."), which C4a and D2 fill. C4a builds threads, /threads, the composer, reattach, the approval object, the turn-end objects, the thread header and deep links. C4b builds /sessions and the reader on Claude's history. G1, G2 and H add the Codex, Antigravity and Grok readers and each runs the lock-the-phone check on its harness (04e M7). C4a's live gate chats with the PM on Claude from the phone (from the desk on loopback until A4 lands), locks the phone mid-turn, reopens and finds nothing missing.

Out of scope: the session runtime's inbox, end reasons, idle and hang timers and since list (ontic.runtime.session), the gate and hold rules (ontic.runtime.floor), how each harness reads its storage (the harness subjects), the Waiting on you index and its objects (D2), relaying an unanswered ask to mcpd and Slack (D1), the shell, rail and tab bar themselves (A3b), the Runs on grid (ontic.agents) and the fact panel a chip opens (B3a). LiveView tests run in CI on the fake harness. Keystroke, reconnect, viewport and scroll checks run through a named playwright-cli session that the test closes. The lock-the-phone checks run in `make e2e` from the deployed release, and in `make e2e-agy` inside the stage session for Antigravity.

```spec-meta
id: ontic.web.threads
kind: module
status: draft
summary: "ThreadLive :home and :show share one socket. Entries stream with citation chips; the composer sends on Enter and its draft survives reconnects. Typing starts nothing; the first message starts the session through start_session/2, and the since card renders from records before any session starts. A message sent mid-turn reads \"Read at the agent's next step\", or \"Read after this turn\" on a harness that cannot take one, and then says when it was read; Stop and send on a queued bubble stops the turn and sends it; Stop then a message redirects. A reconnect, a closed page or a locked phone mid-turn never interrupts the turn, and reopening shows every event once, deduped by harness message id or turn boundary. The approval object offers Deny and Allow once on the safe scope, plus Allow for this session when the gate allows the call; quota, crash, hang and restart lines say what the next message does; the harness select confirms only while a turn runs. ?item= deep links render the object or its receipt, and an unknown id reads \"No item matches this link.\". /sessions filters by agent, harness, end reason and kind (extractor and eval hidden by default) with a \"Why it ended\" column; /sessions/:id reads the harness storage unredacted with #t-<seq> anchors and a gone-from-storage state that keeps the record, and ends with the thread's composer on every session the owner can continue: it sends to the agent's live session or resumes the ended one by id, and any other session says why in one line with the way on."
surface:
  - lib/ontic_web/live/thread_live.ex
  - lib/ontic_web/live/diff_drawer.ex
  - lib/ontic_web/live/drawer_toggle.ex
  - lib/ontic_web/live/thread_live/thread.ex
  - lib/ontic_web/live/thread_live/quota.ex
  - lib/ontic_web/live/thread_live/entries.ex
  - lib/ontic/composer.ex
  - lib/ontic/composer/chip.ex
  - lib/ontic/attachments.ex
  - lib/ontic_web/upload_writer.ex
  - lib/ontic_web/live/thread_live/remote.ex
  - lib/ontic/fleet/pages.ex
  - lib/ontic/harness/history/claude.ex
  - lib/ontic/tools/conversations.ex
  - lib/mix/tasks/ontic.bench.thread.ex
  - lib/ontic_web/live/threads_live.ex
  - lib/ontic_web/components/thread_components.ex
  - lib/ontic_web/components/swarm_components.ex
  - lib/ontic_web/live/thread_live/swarm.ex
  - lib/ontic_web/live/thread_live/linked_workers.ex
  - lib/ontic_web/live/thread_live/lineage.ex
  - lib/ontic_web/live/thread_lineage.ex
  - lib/ontic/threads/lineage.ex
  - lib/ontic_web/components/new_thread.ex
  - lib/ontic_web/components/part_components.ex
  - lib/ontic_web/controllers/widget_controller.ex
  - lib/ontic_web/telemetry.ex
  - lib/ontic_web/components/marks.ex
  - lib/ontic_web/live/sessions_live.ex
  - lib/ontic/harness/history/offset_index.ex
  - lib/ontic/harness/history/search.ex
  - lib/ontic_web/live/session_live.ex
  - lib/ontic_web/live/session_live/chart.ex
  - lib/ontic_web/components/session_components.ex
  - lib/ontic_web/evidence_source.ex
  - lib/ontic_web/markdown.ex
  - lib/ontic_web/entities.ex
  - lib/ontic/activity.ex
decisions:
  - ontic.decision.one_launch_path
  - ontic.decision.pointers_not_copies
  - ontic.decision.deny_and_hold
  - ontic.decision.harness_transports
  - ontic.decision.domain_rule
  - ontic.decision.facts_with_sources
  - ontic.decision.look_as_data
  - ontic.decision.one_tap_target
  - ontic.decision.test_tiers
  - ontic.decision.friction_floor
  - ontic.decision.raw_transcripts
```

```spec-requirements
- id: ontic.web.threads.req.restart
  priority: must
  statement: "Session info offers Restart session alongside End session for a live chat or project thread. Show Running version N. Version M is saved. only while the session runs an older version. After restart remove that notice and show Restarted. The next message starts it on version M."
- id: ontic.web.threads.req.starter_recall
  priority: must
  statement: "A fresh session on the project with no transcript access receives the confirmed decision text, fact reference and exact commit, file and line. Its fact reference resolves to the original excerpt. When the checkout and its linked private companion are both listed, a fresh session reads tickets from the companion."
- id: ontic.web.threads.req.fast_tier
  priority: must
  statement: "`#composer-fast` sits right of the effort switch only when the thread's model offers a service tier beside its default (`Models.tiers/3`), and is absent, never disabled, otherwise: one tier is a tertiary pressed toggle with hero-bolt-micro, the bolt meaning speed and nothing else, and the tier's name (\"Fast\"), lit ink with canvas text and aria-pressed true while on, icon only on the phone with the name in its label; two or more are a menu with Default first. A pick sends pick_tier and saves the thread's tier through `Threads.update/3` like any switch; a model pick drops a tier the new model does not offer. Only a thread picks a tier. On Claude the button's hint says while it is off that Claude bills Fast as extra usage, not from the plan, and on the phone turning it on shows the same line under the composer until it is off again or the next message is sent."
- id: ontic.web.threads.req.composer_refusal
  priority: must
  statement: "A composer switch a save refuses shows as `<.refusal id=\"composer-refusal\">` inside #composer-card above the switches, never as a toast, and the next pick clears it."
- id: ontic.web.threads.req.move_card
  priority: must
  statement: "Where a thread.propose_project call ran, the thread shows the Move into project card (`ObjectComponents.move_card/1`, `proposal-<item id>`), live and from storage: an object in the frame with the project's glyph, \"Move this thread into <project>\" and the Your call lamp, the agent's reason, the project, its domain tag and the repo and new branch in mono, then Move into <project> (Attach to <project> with \"<project> has no repo, so this thread moves without a worktree.\" for a project with no repo) as reversible and Stay here as tertiary, full width on the phone. When the thread's profile may not run the project the rule shows as a refusal that names the thread's harness and profile tag, the rule and the way out, and up to three allowed pairs, each \"Move on\" with its harness mark and profile tag, replace the Move button, with \"A new session starts there without this conversation.\" A move that fails for any other reason shows its words in a second refusal and keeps the Move button. While open it lights the ask pill and the thread header reads Waiting on you. Home's Waiting on you row for it offers Open thread, never Got it. Then it reads Setting up the worktree, the setup's failure with Retry and Ask Operator, or a receipt that `Ontic.Threads.Move.outcome/2` picks: \"Moved into <project> at 14:02. It runs in thread/<id>.\" only when the yes filed the thread under that project, \"You kept this thread here at 14:02.\", \"A newer ask replaced this one at 14:02.\" or \"This ask closed at 14:02 without a move.\""
- id: ontic.web.threads.req.session_info_watches
  priority: must
  statement: "Session info on a chat or worker thread lists the thread's active watches under Active watches: each label, then when it runs (\"Runs once at 14:05.\", \"Every 5 min. 2 of 6 runs done, next at 14:05.\" or \"Every hour.\"), and its stop condition, or \"None.\" with an ask to the thread's agent by name: \"None. Ask the Triage PM to check back on something.\" ThreadLive reads them only in the event that opens Session info, so a thread's mount reads no watch, and redraws them on a watch change while Session info stays open."
- id: ontic.web.threads.req.page_budget
  priority: must
  statement: "The vocabulary query on Home, threads and session readers joins agent_versions and profile_domains to scope projectless agents. Each table participates in one more statement with no increase to the total SQL ceiling. Home and stored threads check the receipt index once in the existing session query. This adds one table to the connected mount with no extra SQL statement or byte allowance. The page budget records separate authenticated HTTP and connected mount costs for Home, the sessions index and the workers index, plus a stored thread and its session reader for each harness. It checks the pre-compression WebSocket diff when a stored call opens. Total SQL statements, statements per table and statements during connected renders stay within the checked-in ceilings, as do server renders, connected HTML bytes, main element counts, socket assign bytes and action diff bytes. The connected stored-thread mount allows up to two queries against turns for each harness. One counts prompts in the ledger to number the history window without reading older messages. Each initial ceiling allows 15 percent headroom, rounded down. Later work can lower a ceiling. Raising one requires a spec amendment. The local connected Home and stored-thread gates include shared shell and attention reads. Their current ceilings are 43 SQL statements for Home and 44 for a stored thread and a session reader, the one more each the vocabulary read of req.entity_links, 194,000 HTML bytes for Home and 145,000 for a stored thread, and Home allows 678 main nodes with the phone's Jump to a turn in the dock (req.turn_jump). The plan's 14-query and 85 KB Home targets and 18-query and 110 KB thread targets still require shared mount work. An uncached thread call can render twice within the same diff cap, once while loading and once when the stored call arrives. Every connected mount that reads presence allows one statement on `threads`, the open project threads (ontic.web.shell.req.thread_rows), and one more statement in all. Every connected mount that reads presence also allows one statement on `turns`, the threads' last turns (ontic.web.shell.req.unread_dot), so a connected stored thread and session reader allow three turns statements, and /sessions, /workers and the session readers, then at their SQL ceilings, one more statement; the rows' created_at and unread? raise Home's assign ceiling to 47,000 bytes. The machine and the folder under a thread's title (req.thread_place) add about 1 KB and eight main nodes and no SQL, so a connected stored thread allows 174,500 to 177,000 HTML bytes by harness, a thread with a subagent open 177,500, and a side chat's opening 150,500 and 304 main nodes. The subagent drawer's parent mark and model badge allow a 6,500-byte opening diff without another query. Dead renders and actions read no `threads` row."
- id: ontic.web.threads.req.image_attachments
  priority: must
  statement: "The thread composer takes images from the picker, a file drop and the clipboard. It shows thumbnails, sizes, Remove and upload errors. The authenticated attachment route serves validated images by their SHA-256 within a thread and domain, whatever their size or dimensions, and sends SVG as a download. No image is refused in the composer: one the browser cannot decode, or that stays over 8 MB once drawn smaller, attaches as a file, and so do, unchanged, a GIF or SVG over 8 MB and an SVG that opens with a comment or a DOCTYPE. `Ontic.Harness.Command.images/1` hands a harness the message's pictures as image input while they total at most 8 MB and no edge is over 8192 px; the rest go as paths. User attachments and agent image results open full size from a lazy thumbnail in the thread and session reader. A file sent beside a picture keeps the height of a button. On reload, inbox attachments stay with their original prompts, and image-only ACP prompts keep their own turns and anchors. The desktop draft image viewer keeps Close and Reset above the thread header. Double-tapping an image zooms around the tapped point. Native scrolling stops at the image edges. A second double-tap or Reset fits the image again."
- id: ontic.web.threads.req.image_copy
  priority: must
  statement: "An image copies whole, never the smaller one the page draws. The viewer of a thread's images and the sheet of what a decision shows have Copy image and Download beside Close (`Surfaces.image_actions/1`), 44 px on the phone, and Copied, or Could not copy, shows under them for a moment. A right click on an image leads its menu with Copy image, Open, which opens the viewer, and Download, and the menu's other items follow; in the viewer, on an artifact's image and on one a swarm made, which have no viewer to open, Open is left out. After a pick from the menu a toast says how it went. Cmd+C, or Ctrl+C, in the open viewer copies the image unless text is selected or they type in a field. An element says with data-image where its whole file is, on this machine or through it from a linked one, and the server takes back only an address of this Ontic. assets/js/images.js calls the clipboard inside the tap and hands it the bytes as a promise, since WebKit refuses a write that comes later. The clipboard takes PNG only, so any other image is drawn into one, the way up that it shows. Shift with a right click keeps the browser's menu, and so does a long press on the iPhone."
- id: ontic.web.threads.req.file_not_taken
  priority: must
  statement: "No thread, here or on a linked machine, swallows a file. Where the message field takes none (it has no upload), dragging a file over the thread lights nothing up, and a file that is dropped or pasted there attaches nothing and leaves one sentence above the field that says why, `#composer-refused`: the machine is out of reach, or it needs a newer Ontic (`no_files` of `ThreadComponents.composer/1`). Pasted text that brings a picture of itself pastes as text. The same line tells of a file whose upload field went away, of one that was on its way when the connection dropped, and of pictures a dropped connection took from the field, and no Preparing row stays behind. Sending clears it. A file has no size limit of its own. Of more than 20 at a time the first 20 attach, and the line says how many did not. A page without a message field keeps itself when a file is dropped on it: the browser never opens the file in its place."
- id: ontic.web.threads.req.image_once
  priority: must
  statement: "A picture shows once per turn, keyed by its attachment id, in the live thread and in stored history alike (`OnticWeb.ThreadLive.Entries`). The first entry that shows it keeps its place and id; a later call that shows it again adds nothing, and a later explicit display (`thread.show_image`, `media.generate_image`) gives its caption to that earlier entry when it had none, live by re-sending the entry under the same id. So a Read of a PNG followed by `thread.show_image` of the same file reads as one captioned picture. Different pictures in one turn all show, and a picture shown again in a later turn shows again. `thread.show_part`'s image blocks are the agent's own drafts: they are never stored or shown as pictures (`Ontic.Attachments.inline_images?/1`)."
- id: ontic.web.threads.req.remote_messages
  priority: must
  statement: "A message from an agent on another machine folds in the receiving thread as \"From <name> on <machine>\", the machine as `<.instance_tag>`, live and after a reload, a bare slash command included, and its Open sender's session link goes to /instances/<machine>/sessions/<session id>. The session reader names that turn's sender \"<name> on <machine>\", the machine as `<.instance_tag>`, its first turn's starter too. Neither reads \"Unknown agent\" for it, and the sender wears the neutral remote tile, never the unknown one. A messages.send or messages.reply call to another machine names the recipient with the remote tile and the machine's tag, and its verb, glyph and a text lamp say where it stands: \"Sent to\" with a paper airplane and no lamp once that machine took it, linking to the recipient's session there; \"Queued for\" with a clock and a quiet \"Sends when online\" while it waits for that machine; \"Queued for\" with a turn \"Waiting on you\" while its cross-domain notice waits; \"Not delivered to\" with a quiet \"You denied it\" after the owner denied it; and \"Not delivered to\" with a stuck \"Offline 24h\" once it expired, or the reason it failed, beside Ask Operator. A send that reached another machine's outbox counts as a message, never as a command in the run's evidence row."
- id: ontic.web.threads.req.worker_card
  priority: must
  statement: "A worker thread shows that worker’s card in an initially open fold below its sticky header while the conversation follows its newest entry. It follows activity, status, ticket and PR changes for that worker without loading the workers index. A peer thread uses that machine’s snapshot and actions. Changing threads replaces or removes the card. A direct thread link stays open across focus changes. The card and its actions are available only while the local or peer worker matches the active focus. Stop asks for confirmation and stops the displayed worker independently of stopping a reply."
- id: ontic.web.threads.req.remote_thread
  priority: must
  statement: "An agent, worker or helper thread on another of the owner's machines opens live at /instances/<machine>/chat/<slug> (ThreadLive :remote_show, parent Threads through the agent's #peer-thread-<machine>--<slug> row on /threads and in the rail, which patches there from a thread). ThreadLive knows a thread by {instance, slug}, nil for this machine's, so a patch between /chat/triage-pm and /instances/annex/chat/triage-pm leaves one thread and opens the other, and the rail lights that machine's row alone (Nav.active/3 gives {:thread, \"peer:<machine>--<slug>\"}). A named helper shows its topic with the model and effort below it on phones and desktops. An untitled helper shows its model and effort once. Older peers without a separate label retain their previous header. OnticWeb.ThreadLive.Remote draws it in Layout C: the agent's mark with its presence ring, its name, and under it the presence word, the machine's <.instance_tag>, the folder it works in (req.thread_place) and where it runs, and for a chat agent or a helper the Run free <.switch>; the entries as this machine draws its own (the owner's bubbles, the agent's messages streaming as they come, folded messages from Ontic or another agent, system lines and each finished turn's evidence line), the work row while a turn runs, whose clock counts from when the turn began there (the page's turn_at; a release that does not send it shows no clock for a turn that ran before the page opened), and the composer, whose Send, Stop and Run free go to that machine. A chat thread's composer holds the model and effort menus (ThreadComponents.remote_switch/1) with the rows that machine sent; a pick is saved there and applies after a running turn, which the line above the field says with Stop now beside it. Its switches show as dividers (ontic.web.threads.req.switch_dividers): the stored ones come with the entries, and while that machine names a pick its last session did not run on, this page draws one pending divider once nothing runs, also on a page opened after the pick. The next session's own divider takes its place, over the messages for that session, and a pick of what ran before takes it away. A machine whose Ontic sends no switches shows none. A machine whose Ontic sends no rows shows no menus. A waiting message says when that machine's agent will read it (req.queued_mid_turn). Dispatch updates that message on the remote page, removes its queued label and Cancel button and shows when it was read. Cancel on a queued message asks that machine to withdraw it and restores the text only on success. The asks, questions, decisions, routines, holds and sign-offs from that machine's snapshot stand in the thread as their objects, matched by the thread each names, so one whose session ended still shows, or by the session that raised them (each waiting item, the page and each status event name it), never by name, so a worker's, a helper's and a project thread's stand in their own thread, decided through Home's att_ taps (ontic.attention.remote_approvals). The page reads the thread's stream (Ontic.Fleet.Remote.stream_thread/3): its first event is the newest page of at most 50 entries, and a stream that ends reconnects with backoff onto a fresh page, so a reconnect never replays a whole transcript; Show earlier reads 50 entries before the oldest shown. A fact its agent cites shows the fact's words as text with no link, and one that machine did not send reads Unknown fact. While the machine is out of reach a calm strip under the header (#remote-offline, a quiet Offline lamp, 'Can't reach <machine>. What you send waits here until it is back.' and Retry <machine>), apart from the reconnect banner and with no red, says so, while Session info stays open to a tap and the composer stays on: a message sent then waits here for that machine (req.kept_messages). A thread with no title whose agent the link may not see (ontic.access.req.one_domain_link) goes by its project's name there."
- id: ontic.web.threads.req.linked_late_answers
  priority: must
  statement: "Every answer of a linked machine belongs to the thread that asked. One that comes after the page went to another thread changes nothing on that one: no message, no error line, no switch. A message its machine did not take in time waits for its own thread (req.kept_messages). One it refused stays with its own thread as not sent, with the chips it carried, and one line names the thread. Words that a late Cancel or Edit returns go to the draft of their own thread, after what waits there."
- id: ontic.web.threads.req.remote_first_page
  priority: must
  statement: "A thread on a linked machine opens with its last messages at once, before that machine answers. `Ontic.Fleet.Pages` reads the newest page of the 12 most recent open threads of each machine in reach, one read at a time, once each time a thread's last activity moves. A thread at work is read when it rests, or once when no page of it is kept. A failed read waits for the thread's next activity and nothing reads on a timer. Reading a page marks nothing as read there. An open thread keeps its page current with each finished entry. The pages stay in memory (`Ontic.Fleet.Store`) and go when the machine no longer lists the thread. Older entries they loaded stay with the kept page, at most 200 in all, so coming back finds the message they were reading. The machine's page joins the kept one when it arrives, or replaces it when the two do not meet, and Show earlier waits for it. When the stream comes back on an open page, the rows above that machine's page stay, however many older ones they loaded, so the message they read keeps its place."
- id: ontic.web.threads.req.remote_find
  priority: must
  statement: "/instances/<machine>/chat/<thread>?find=<query>, where a message hit from the palette points, lands on the newest message that holds the query's words (ontic.ontology.req.search_whole_words): in the newest page, else it reads older pages of 200 entries, at most 60, until one has it, then scrolls it into view and flashes it. When none has it a line says so and the thread stays where it is."
- id: ontic.web.threads.req.remote_thread_api
  priority: must
  statement: "OnticWeb.Peer.OperatorController serves another machine's view of this machine's threads, by the slug /chat/:slug takes, behind PeerAuth's operator key; an agent's peer key gets 403 and an unknown slug 404. GET /peer/v1/operator/threads lists standalone and project choices within the calling focus and both machines’ allowed domains. Listing includes an eligible personal starter before activation and writes nothing. POST to that collection creates a blank thread with the default agent or the selected project lead, checks its actual domain before commit and returns its slug and path. An optional starter, the name of the agent or program that calls, makes it an agent's thread with an optional parent_thread_id of a thread the caller may see; without a starter it is the owner's (ontic.runtime.session.req.thread_starter). Neither collection call follows redirects. The first accepted message names an untitled thread on the receiving machine. The caller opens /instances/<machine>/chat/<slug> and reports an offline machine without retrying or creating locally. GET /peer/v1/operator/threads/:slug answers a page (OnticWeb.ThreadLive.Remote.page/2, read the way ThreadLive reads its own window, live ring and queued messages): the thread's name, optional helper_label (the helper model and effort), kind, mark, harness, model, profile, domain, permission, cwd and next_step (whether its harness takes messages during a turn), at most limit entries (50, never over 200) before the before cursor, newest last, the cursor of the page before them, and the session's status and mode. The entries hold the thread's switches (type switch, with harness, profile, model, effort, service_tier and at), and a session that takes over on the stream sends its own before the messages that waited for it; the thread's next_switch is its saved pick while its last session ran on another, else null; the profile is left out where the link may not hear of that login, and an opened thread leaves both out. An agent's message carries the facts it cites, here and on the stream: each fact's words and review state, only when the calling machine's allowed domains cover the fact. GET .../:slug/stream sends server-sent events on the stream channel (StreamFinch, 45 s between chunks): page first, then entries with each entry the session adds or changes and what the work row says, status, unsaid, thread after a permission or harness change, and a heartbeat comment every 15 s. With visits=page the page and each status event carry `at`, the time here, and the calling page says with the act read when the owner saw it, since only that page knows whether its window is in view (req.seen_while_visible). Without it, as from an older Ontic, and on an opened thread, opening the stream and a turn that ends while it is open count as the owner's visit. A send always does. So what they read on another machine reads as read here. POST .../send (text, message_id, and an optional starter that says a program and not the owner wrote it) delivers the owner's message once by its id and shows their bubble on this machine's pages, starting the thread's session as a first message here would, picking an ended worker's session up again where its harness can, and answering the outcome kept while this machine updates (req.kept_messages); POST .../cancel takes a message_id and returns the withdrawn owner text or gone without starting a session, and the same call again within 10 minutes returns the same text. It returns 403 without withdrawing or revealing text when the peer lacks access to the session domain. POST .../stop stops the running turn; POST .../permission rejects both Ask and Run free with 422 on a native host or live native session, even when a thread is idle, before writing any change. On the Operator's own chat it moves the live session alone and never the definition, and answers 422 with the words of the page there while no session is live. Otherwise it saves the pick through Agents.update/4 for a chat agent, Ontic.Threads.update/3 for a project thread or Ontic.Helpers.set_permission/2 for a helper, and moves the live session at once through Ontic.Runtime.Session.set_permission/2; POST .../switch takes pick (harness:profile:model) or effort, saves it as a pick on this machine's own page would (Thread.picked/2, Thread.save_switch/3), lets a running turn finish first (Thread.end_for_switch/2) and answers 422 in words for a pick it does not offer and 403 for a profile that moves it to a domain outside the allowed ones; the thread's switch rows (the models of its harness and profile, the other profiles and harnesses it may run on, and the efforts) and, while a switch waits for the turn, what it switches to come with the page and the thread event; POST .../end ends the session. Each change names {:owner, \"peer:<machine>\"} in the ledger."
- id: ontic.web.threads.req.thread_acts
  priority: must
  statement: "A tap that changes a thread's record is an act by name in OnticWeb.ThreadLive.Act: rename, suggest_name, restore_name, settle, unsettle, snooze, wake, archive and unarchive. The thread's own page runs it here, and a linked machine's page sends it to POST /peer/v1/operator/threads/:slug/act/:act, where the same function runs it, inside the calling machine's allowed domains, and answers the record. The linked page draws the same controls with the same words in the same places: Rename by the title and in More on the phone, Settle and Snooze in More and in Session info on the phone, Archive thread in More and Session info, Bring back thread in Session info, the archived line, and More with Jump to a turn and Copy link. Settle and Snooze open Home, and they, Archive and Suggest a name come with an Undo that runs on that machine. A snooze ends by the clock of the machine the owner looks from. A machine that does not know an act answers 404 without words, and the page then says that machine runs an older Ontic; its other actions keep working. Stop and send and Cmd+Shift+Enter (send_now), Option+Up (take_back) and Retry with its list (retry_list, retry) are acts too. A turn that ended early shows its object on the linked page, from the page and the stream's ended event (OnticWeb.ThreadLive.TurnEnd), and offers only the logins of domains the calling machine may see and of the thread's own. Session info ends a session there with the same words as here: that it stops the active watches. A flash with a checkmark only says that something happened: what did not is an error. A tap the linked page has no answer for says so in one line, as an error, and never ends in silence. What the browser reports by itself is no tap, so it never raises that line: a pull request card that left the page with the thread shown before, or whether the window is in sight. Import CLI session opens the import on Sessions from a linked thread. The stream sends the thread again when its record changes there."
- id: ontic.web.threads.req.linked_owner_words
  priority: must
  statement: "The owner's plain words from a linked machine do what they do on the thread's own page. A start, hold or other instruction to a project's PM is recorded there and is no message to the PM: the answer has no session, its receipt says what was recorded, the stream shows the owner's words and the page there shows the receipt. The same message id again records nothing and answers duplicate with the receipt. A plain sentence that decides, in a project's thread, is sent and saved as a decision once, and the answer's saved gives the linked page the receipt with its Undo. Words of an agent (starter), words with files and words over a link that sees one opened project are messages alone. An older Ontic on the asking side reads each answer as sent."
- id: ontic.web.threads.req.linked_commands
  priority: must
  statement: "The composer of a linked machine's thread has the slash menu and its phone button, with Ontic's own commands: /btw, /remember, and /decide in a project's thread. The commands of the agent's own session there are not listed, since the page does not read them, and a typed one goes to the agent as before. /btw asks the side chat on the thread's machine (act side_ask) and opens the same drawer: that machine's stream sends the side chat's view as a side event, and the page carries the running one. A page whose drawer is closed ignores the event, and Close ends the side chat there (side_close). /decide saves the decision in the project on that machine (act decide) and /remember keeps the sentence there (act remember), each with the same receipt, whose Undo (undo_saved) takes back only what was saved for that thread's project. The receipt has no See effects, since the linked page of a project lists no decisions. The composer clears once that machine took the command. While the machine is offline, runs an older Ontic or refuses, the words stay in the field and one line says why. Nothing about the command reaches the agent's thread."
- id: ontic.web.threads.req.linked_find
  priority: must
  statement: "A linked machine's thread has Find in this thread (req.thread_find) in the same places: More, Cmd+F and Ctrl+F, and Session info on the phone. The act find runs the same search on the thread's machine and answers only the ids of the entries that hold the words, newest first, and whether there are more; the page reads the messages themselves as it always did. A match the page has drawn is shown at once. For an older one it reads pages of 200 entries, at most 60, until the entry is there. While that machine is offline or runs an older Ontic, one line says so."
- id: ontic.web.threads.req.linked_info
  priority: must
  statement: "Session info of a linked machine's thread has the controls of a thread of this machine, by the same names and in the same order: Open session (the session's page of that machine), the Project picker, the Group picker, the login picker, Refresh models, Fresh session (keep memory), Archive thread, and End and stop watches. Fresh session (act fresh), Refresh models (refresh_models) and the Project picker (projects, attach_project) run on the thread's machine; the picker lists and takes only projects of domains the calling machine may see. The Group picker keeps the thread in a group of this machine. The login picker offers what the quick switches got from that machine, and the composer has Fast where the thread's model offers it there. The session's usage, MCP servers and skills are not read over the link, and one line says they show on that machine. Its watches stand in Ledger, or in that line for a machine that does not answer Ledger. The folder has Copy and no Open, since an editor here cannot open it. A machine on an older Ontic shows no Project picker and no Fast."
- id: ontic.web.threads.req.linked_messages
  priority: must
  statement: "A finished reply of a linked machine's thread has Copy reply and More actions, and a right click on a prompt or a finished reply opens the message menu (req.message_menu) with the same items: Quote in reply, Comment, Copy message, Copy reference, Send to another agent, Ask in side chat, Make decision in a project's thread, and Ask Operator about this. The machine marks a turn's last reply with reply in the page and the stream; one on an older Ontic sends none, so its replies have the menu on prompts only. The reference is the linked thread's address with ?message=, which opens the thread on that message, reading older pages up to it. Make decision is the act decide with the message's side and time, by which that machine names the session and turn as evidence. Send to another agent goes to a thread of this machine or of a linked one (req.message_menu) and the Operator to this machine's, each with the message as a quote in the message field and nothing sent."
- id: ontic.web.threads.req.linked_header
  priority: must
  statement: "The header of a linked machine's thread names the project, which opens that machine's project page. Nothing in its second line reaches under the controls beside it: the folder gives way first, then the tags of what it runs on, each whole and the login before the model and the harness, and then the names shorten. A control that does not work from here is not drawn: no Open preview, and no Edit agent, Artifacts or Diff (req.linked_agent, req.linked_artifacts, req.linked_diff) from a machine that does not answer them, where Cmd+Shift+D does nothing. A project of the same name and domain on this machine opens here instead. Watch PR in More opens the sheet of req.linked_tabs. A line in Activity says that (a machine that does not answer work/:id yet: subagent transcripts,) councils, helpers and the turn's diff show there. Cmd+Shift+I and the header's Activity open Activity. The message field shows the limit gauge (req.composer_quota) when the login the thread runs on there is near a limit, by the reading of req.remote_thread_usage, and its sheet lists the limits with no switch and no link to this machine's Usage."
- id: ontic.web.threads.req.linked_speaker
  priority: must
  statement: "On a linked machine's thread the agent is named as on that machine's own page: on its replies, its turns, its asks, in Activity, on a quote of its words and in the message field ('Message the Harbor PM'). The header, the row and the tab keep the thread's title. The machine sends the name as speaker and the field's words as placeholder, both nil for an agent the link may not name. A thread that leads its project speaks by its title, as there. From an Ontic that sends neither, the name of the agent that Edit agent opens stands in, and without one the thread's title stays."
- id: ontic.web.threads.req.linked_agent
  priority: must
  statement: "Edit agent on a linked machine's thread (#thread-definition, a pencil after the title of an agent's own chat and the adjustments icon after #thread-agent on a project's thread, and #thread-definition-phone in More) opens #edit-agent, a sheet (OnticWeb.Components.LinkedAgentSheet) with the agent's instructions, login, model, effort and Run free. Tools, skills and the version history stay on that machine. The page's thread names the agent in agent; without it, as from an older Ontic, from a helper's or a worker's thread and from a thread on the plain agent, there is no button. GET /peer/v1/operator/threads/:slug/agent answers the agent with the logins it may run on there and the models and efforts of each, and POST to the same path saves the whole edit as one new version through Agents.update/4, with the version the sheet read as the expected one and {:owner, \"peer:<machine>\"} as the actor (OnticWeb.ThreadLive.RemoteAgent, both ends). An agent that changed there meanwhile keeps its version: the sheet says at which one it is, keeps the edit and offers to load it. After a save the sheet names the new version and offers Undo, which restores the one before as the next version, only while no other was saved. The sheet says that running sessions keep the old version until they restart. Run free applies at once to the agent's own chat, as from its page there, and a project's thread keeps its own login, model, effort and Run free. Closing the sheet with an edit that is not saved asks first. Archive agent in the sheet's foot (#edit-agent-archive, not while an edit is unsaved) archives the agent there at once, as its own page does, and the sheet then says so with Undo and with how many threads left the sidebar there, which that machine counts and the answer carries as threads_left. In the sheet of an archived agent it is Restore. The same POST takes archive, true or false, at any version, and the answer's archived is null for a core agent, which is never archived. Without archived, as from an older Ontic, there is no button. The sidebar's row of an agent's own chat has no Archive. Both routes take the operator key alone, so no agent reaches them. A machine whose link serves one domain gets only an agent of that domain on which no thread of the other domain runs, never the plain agent or a template, and hears of and picks only logins of that domain."
- id: ontic.web.threads.req.linked_tabs
  priority: must
  statement: "Ledger and Context of a linked machine's thread open in the same Inspector and are drawn by the same components as on a thread of this machine, from GET /peer/v1/operator/threads/:slug/ledger and .../context (OnticWeb.ThreadLive.RemoteTabs, both ends). A thread outside the domains the calling machine may see gets 403, and a row of another domain is left out. Only the fields the tabs draw are sent. The page's thread names both in takes, and a tab that machine does not name is not drawn. Keep and stop a watch, Run now, a proposal's Accept and Dismiss, Undo, Retry and Mark done of a commitment, and Confirm and Retract of a fact are the act inspector with the button and the row, which runs only on a row that tab lists for the calling machine. Check now and Stop of a watched pull request go to pr_watches. A waiting item has Review on Home, which decides it (ontic.attention.remote_approvals). Links go to that machine's threads, and what leads to this machine's settings, memory or schedules is not drawn. Watch PR, in Ledger and in More, asks that machine to watch for this thread and takes a GitHub link. The tab reads again after each of its buttons, at a new page of the stream, and at most every 10 seconds on news of that machine. While it cannot be read, the tab says why in its own place, keeps what it read before and reads again when that machine is back."
- id: ontic.web.threads.req.linked_turn
  priority: must
  statement: "/instances/<machine>/chat/<thread>?turn=<n>&session=<id> opens a linked thread at that turn, as ?turn= does on a thread here (ontic.web.threads.req.message_reference), on opening the page and on a patch. The page asks that machine which entry opens the turn (GET /peer/v1/operator/threads/:slug/turns/:seq, session= or the thread's own) and lands on it as on a message of ontic.web.threads.req.linked_messages: at once, or once the older pages that lead to it are here. The answer is the first entry of the turn that the pages of that thread send: its prompt, else its run, else what follows. A turn of a session the thread no longer goes on from opens that session's page at the turn. A turn that is not there, and one of a session outside the domains of the link, answer the same 404, and a line says that the turn is not in this thread's history. A machine that does not answer, or whose Ontic does not know the question, leaves the thread open where it is with a line that says so."
- id: ontic.web.threads.req.linked_artifacts
  priority: must
  statement: "Artifacts of a linked machine's thread is the pane of ontic.artifacts.drawer in the thread's Inspector, with this thread's artifacts alone, no scope to pick and no link to a turn. That machine answers the rows, then the widgets older sessions showed, at GET /peer/v1/operator/threads/:slug/artifacts (older=1), what one of them shows at .../artifacts/:key, and an image's bytes at .../artifacts/:key/image (OnticWeb.ThreadLive.RemoteArtifacts, both ends). An image comes in pieces of 128 KiB (`from`, OnticWeb.Peer.Piece) and is kept here (Ontic.Fleet.Contents, 512 MB at most). That machine is still asked at each look, with the version of the copy in if-none-match: 304 shows the copy, and any refusal or no answer shows nothing. An older Ontic there sends the whole each time. It answers only for a row of that thread in the domains the calling machine may see, reads each file itself under the guards of its own pane, and never takes a path. A page or a widget runs here in the one sandboxed frame, a chart and Markdown are drawn here from what was sent, and an image comes through this machine at /instances/<machine>/files/artifacts/<slug>/<key>, behind the login. A link that is not http or https is not drawn. The count reads again when a turn ends there. While that machine does not answer, the pane says so in its own place with Retry and no Ask Operator. The page's thread names artifacts in takes, and a machine that does not name it gets no button."
- id: ontic.web.threads.req.linked_shown
  priority: must
  statement: "Pictures, files, charts and widgets that an agent showed stand at their place among a linked thread's messages, drawn by the components of a thread here, live, after a reload and with older messages. The thread's stream carries only a small entry of type shown: its kind, caption and session, and what its place needs, which is a picture's size, a file's name and lines, a chart's title, mark and rows, or a widget's title, height and bytes, with the hash of what is in the call itself. From that the page holds a place of the right height that says what loads. It asks for the content once the place is within one screen of what is seen, two at a time, the last to come near first. GET /peer/v1/operator/threads/:slug/shown/:id (session) answers a chart's data, the lines of files, or what a widget is with a token for GET .../shown/:id/content (token, from), which sends the widget's HTML packed. That route and the attachment route send pieces of 128 KB, each asked for when the one before is here, so the thread's text never waits for more than a piece of each (`OnticWeb.Peer.Piece`). A picture comes at the size it is shown, in twice the pixels at most, and whole when it is opened. That machine answers only for a call that a session of this thread made, in the domains the calling machine may see, as for req.linked_artifacts. What came is kept here by its hash, at most 512 MB, the least recently used deleted first (`Ontic.Fleet.Contents`), so a reload or scrolling back sends it no second time. The lines of a file are read again after a reload, since the file may have changed. What cannot be read says so at its place, with Retry. A machine on an older Ontic only names a picture or a file, and one line says that with a link to that machine. The linked session page draws the pictures alone."
- id: ontic.web.threads.req.linked_diff
  priority: must
  statement: "Diff of a linked machine's thread is the drawer of ontic.git_diff.drawer, from the header, More and Cmd+Shift+D. That machine finds the thread's folder itself and reads git there under the same limits, held files and secret screen: GET /peer/v1/operator/threads/:slug/diff (scope, limit) lists the changed files, 80 at first, and .../diff/file (scope, files, path, limit) answers the lines of one listed file when it opens, 1,500 at first (OnticWeb.ThreadLive.RemoteDiff, both ends). A picked line goes into the message as on a thread of this machine. There is no Open in editor and no Last turn. A machine outside the thread's domain gets 403. While that machine does not answer, the drawer says so with Retry and no Ask Operator. The page's thread names diff in takes only while the thread has a folder with a git repository, and a thread without it gets no button."
- id: ontic.web.threads.req.linked_plan
  priority: must
  statement: "A turn that runs on another machine shows its step list as one of this machine does (req.plan_bar), over the work row and on top of its Activity drawer. That machine's page holds `plan`, and its stream sends a `plan` event with the whole list each time it changes, empty once when the turn is over or a new one starts, and always for a new session, after that session's status. A machine on an older Ontic sends no `plan`, so the page draws no bar. A list that cannot be read changes nothing. The stream also sends a status when what the agent does now changed and no entry did, so the work row keeps up through a run of calls. A thread of a project opened to a link (ontic.access.req.shared_project) sends neither. While the turn runs the open Activity drawer reads it again when an event of the stream came, one read at a time and at most once a second, every 10 seconds while none comes, and once more when the turn ended during a read. While the machine is out of reach the bar and the clock go, the state in the header is grey and the mark has no ring, since nobody knows how far the turn is."
- id: ontic.web.threads.req.remote_activity
  priority: must
  statement: "Activity on another machine's thread opens the drawer a thread of this machine has (ThreadComponents.evidence_drawer/1, read through OnticWeb.ThreadLive.RemoteActivity). #inspector-toggle in the header opens the running turn, else the newest one that used a tool, at ?evidence=latest, and each finished turn's evidence line opens its own at ?evidence=<run>. A call opens its detail inside the drawer at ?call=. GET /peer/v1/operator/threads/:slug/activity (run, optional) answers one turn: its calls' words, its subagents and its sources, never what a call was asked or answered. GET .../calls/:id answers one call with both, its output cut at 256 KB. The turn also carries what the program runs by itself (subagents, workflows with their phases, agents and answers, and jobs), and GET .../work/:id (kind job or agent) answers what a background command printed or an agent's transcript, opened at ?work=. The same answer names the newest 20 helpers and council members the thread's sessions asked (`helpers`): id, title, model, program, council topic, state and times, never the brief, the answer or the login, and only those of a session the link may see (`OnticWeb.Peer.Scope.sessions/2`, which asks once for all that share a project and an asker). #linked-helpers lists them under the turn, also when no turn used a tool, and each opens its own thread at /instances/<machine>/chat/<id>. A machine on an older Ontic sends none, and the drawer says that they show there. The stream says what goes on beside the turn and after it: the rows of the strip, and whether the program works, which the header reads as Working. A running turn reads again at most once a second. A finished turn that machine has not saved says so, and never that no turn used a tool. The drawer has the tabs Activity and Usage, and Ledger and Context from a machine that answers them (req.linked_tabs). A machine outside the thread's domain gets 403 on both. A source file's excerpt stays on the machine that runs the thread. The page's thread names what that machine takes and answers (takes), and a machine on an older Ontic shows no button."
- id: ontic.web.threads.req.remote_files
  priority: must
  statement: "The composer of another machine's thread attaches pictures and files as a thread's own does (req.image_attachments, req.file_attachments), with their previews from this machine. On Send the message is kept here (req.kept_messages) and reads Sending to <machine> until that machine has every file, and the message goes only with all of them. A machine whose Ontic takes no files gets one picture with its message, and more than that waits with the reason on its bubble. Each goes as the body of its own POST /peer/v1/operator/threads/:slug/files?name=, never through memory whole, and the send then names the files it took. That machine takes only files stored for that thread, by their content and never by a path it was sent. Bubbles carry their attachments, and this machine serves one from there at /instances/<machine>/files/a/<id>, behind the login, for the domains that machine allows."
- id: ontic.web.threads.req.remote_thread_usage
  priority: must
  statement: "On a linked machine's thread the usage ring shows the account the thread's login is signed in to there (ontic.platform.account_usage), never another account that has the same profile name here. The toolbar's rings and the Usage panel show it first and then that machine's other logins (ontic.web.shell.req.ring_machine). The panel names the account and where it is signed in, and has no link to this machine's Usage page. The thread's machine sends its login as a usage event on the thread's stream: when it opens, after a harness or profile change, after a catalog scan and every 5 minutes, only to a machine whose key serves the login's domain, a login with no domain only to one that serves both, and never with a token, a login file or the text of a failed read. The page shows the newest reading of that account from any machine. With no numbers for it, or with numbers sent for another login than the thread's, it has no ring. In this machine's own threads the rings and the panel name the account too, and where else it is signed in."
- id: ontic.web.threads.req.agent_message_link
  priority: must
  statement: "ThreadLive pairs messages.send and messages.reply calls other than failed or denied calls with the sender's inbox deliveries by the tool result's message id, or in delivery order within the sender's turn when the result has no id. Each reads Sent to <agent>, carries a paper airplane and the recipient's mark, and links to the receiving session. Under it the row says Not read yet, then Read and the time once the recipient got the message. A message to an agent on a linked machine says neither. The name wraps on a phone. When the sender's or the recipient's thread moves to another project, an open page links its messages again at once, so one the focus no longer shows closes and loses its name. The receiving thread keeps its folded From line."
- id: ontic.web.threads.req.sent_messages
  priority: must
  statement: "Peer and Ontic prompts show folded live and after reload. The fold opens in place. Its summary shows a focus outline for keyboard navigation and stays outline-free on click or tap. A folded peer prompt shows the sender's mark and name. Its body links to the sender's session when opened. A folded system prompt shows Ontic's mark and a preview of the prompt. A peer command keeps its sender after reload even when a harness stores its timestamp at lower precision than the turn start. The folded row shows the command. The owner's prompt stays a bubble. Grok's first prompt strips the launch instructions and context before folding. Claude's own wake turn does not get a peer sender."

- id: ontic.web.threads.req.home_placeholder
  priority: must
  statement: "/ mounts `ThreadLive` with action `:home` and no thread (ontic.decision.home_and_chief_of_staff): Waiting on you and Your agents, with no messages, no composer and no Show earlier. Its header has a house, the word Home and, while the agent chief-of-staff exists and is not archived, #home-ask-chief, a patch link to /chat/chief-of-staff (its icon alone on the phone, with its words for a screen reader) that stays while that chat is settled or snoozed. Archived, Home offers Restore instead (#home-archived), and a host without that agent shows neither. A file dropped where nothing takes it leaves the page as it is. A Scribe approval keeps Home responsive while it checks the source and disables the pending row’s actions until the check returns. With nothing waiting on the owner, an agent that can run here and every source answering (ontic.attention.no_agent) it shows the lamp \"All clear\" and the line \"Nothing waits on you.\", the copy `OnticWeb.ThreadLive.all_clear/0` holds. A thread that could not open says the real reason (`OnticWeb.Live.Shell.thread_error/1`), never only to try again."
- id: ontic.web.threads.req.home_place
  priority: must
  statement: "No patch moves the reader on Home, which opens at its top with anything waiting or nothing. The `.ThreadScroll` hook holds the Home row they read first. At the top it holds `#home` itself, so rows that come, go or grow leave them there. At the end of the list a refresh leaves them at the end. When they settle the row they read, the next one takes its place, under the header if the settled row began above it, and after the page's last row that is the one pulled in from beyond it. The first item to wait arrives above them and moves nothing. The hook measures on `ontic:patch`, which app.js sends from LiveView's onPatchStart, because the reset of the waiting stream has emptied the list by beforeUpdate. Home and each thread remember their own scroll place, and a patch from one to the other opens the new one as a thread switch does. Every thread, a linked machine's included, reopens in the same tab at the message they were reading. When that message sits above the newest page, the hook loads as many older pages as they had loaded, or up to five, for at most 3 s, and shows the messages once they are in place. After a lost connection Home comes back at the row they read, or at the one that took its place when that row was answered meanwhile. Only a new visit opens Home at its top."
- id: ontic.web.threads.req.quiet_answers
  priority: must
  statement: "Home, a thread and a linked machine's thread send the browser nothing when a value changes that no part of the page reads. A value a render works out itself counts as changed only when it differs from the one before (`ThreadLive.derive/3`), so a new snapshot of a linked machine sends its thread nothing when nothing there is new, since the browser goes over the whole page for each answer, however short."
- id: ontic.web.threads.req.one_socket
  priority: must
  statement: "A chat opens by agent slug or hyphenated UUID. A 16-byte slug opens the same chat from its URL and from a message link. `ThreadLive :home` at / and `:show` at /chat/:slug share one LiveView process with zero-flash navigation, long-history continuity (`Ontic.Harness.History.OffsetIndex.pread/3`, `prompts/2`, `Ontic.Harness.History.Search.centered_window/3`, `window_after/3`, `window_until/2`, `OnticWeb.ThreadLive.Thread.window_offset/2`), external CLI session import (`OnticWeb.Components.ExternalSessionSheet`), and streamed `/threads` pagination (`OnticWeb.ThreadsLive`). Moving between / and a /chat/:slug thread, or between two /chat/:slug threads, through a thread row, the back link or a deep link, keeps the same process and does not remount it. A thread of another machine (/instances/:instance/chat/:slug) draws inside the same root, so a move between it and / or a local thread sends no sidebar again. After the move the page shows only the new thread's entries, and an event broadcast on the thread it left adds nothing to the page."
- id: ontic.web.threads.req.entries_and_chips
  priority: must
  statement: "The session reader filters fact chips by focus on initial load and on every focus change. Corrected chips show the visible replacement value when available. When project acceptance uses the thread chip reader, it filters facts and sources by project domain before choosing a label. A thread shows its entries in order: the owner's bubbles, the agent's messages, system lines, objects, each finished turn's run under its last message, a day divider where the date changes, in a linked machine's thread too, and while a turn runs one work row after the open message (req.one_line_tool_rows). A bubble that holds the Operator's brief (Ontic.Diagnose.fold/1 reads its lead line) draws folded to what failed and the error, and Show brief opens its whole text. Text of the running turn appears in the agent's message as each paced release arrives (req.paced_page), before the turn ends. Every `[[f-...]]` marker in an agent's message renders as a citation chip linking to the fact's panel at `/projects/<slug>?fact=<ref>`, and the marker's raw text never shows. A chip for an unreviewed fact is dashed and a chip for a confirmed fact is solid. `OnticWeb.Markdown.parts/2` splits a rendered message into HTML and the refs drawn as chips, and `OnticWeb.ThreadLive.Entries.refs/1` lists the refs it cites from the raw text."
- id: ontic.web.threads.req.one_line_tool_rows
  priority: must
  statement: "`OnticWeb.ThreadLive.Entries` folds every tool call of a turn, while it streams and after a reload, into one run, which comes out when the turn ends, after the turn's last message, so a turn that talks, works, talks and works yields one run. While a turn runs the thread shows its calls in one work row only, `OnticWeb.ThreadComponents.work_row/1`, after the open message: the green breathing dot and clock with what the agent does now (`Entries.live/1`: the oldest running call's words, \"Running the backoff tests\", so a parallel batch's later starts never swap the row (`Ontic.Activity.live_text/1`), Writing while a message is still open after the latest call, else Thinking). Local work rows keep a count of finished visible steps and replace Thinking between calls with the most recently settled action. When finish times tie or all are missing, the last finished call in list order wins. The count opens and closes live Evidence without inserting a run into the transcript. Each write result updates the visible steps, facts and open call detail before the turn ends, including when a conflict first reveals a hidden fact. When the runtime or an open call waits on the owner, the row shows an orange diamond and Waiting on you with a muted clock. A pending draft elsewhere can change the header and rail without replacing the running call's words. Plumbing calls never show. The work row and pinned failures omit writes with hidden facts, including their targets and error messages. A finished turn's run draws its evidence row (req.evidence_fold), and in the session reader one closed line, `OnticWeb.ThreadComponents.activity/1`, a sentence of what it did (\"Checked Jira, searched the graph, and 3 more steps\") with its failures counted (\"1 failed\") and the time the run took; a tap opens one line per call. A run of one call is that call's line. A call line reads the call's words from `Ontic.Activity` (\"Read Jira REM-4127\", \"Ran the backoff tests\" with its command head in mono), never a tool name or JSON, and ends with what came back (\"1 issue\", \"9 matches\") and its time, or Failed with one error line under it, Denied, Stopped, Waiting on you or Held for your sign-off. A failure nothing came after stays pinned above its evidence row. An ask or hold stands in the thread as its object where its call ran, live and after a reload, and never folds into the run; the call that owns it reads its hold the same live and after a reload: Waiting on you while its ask waits, held while another hold waits, Denied once denied, Stopped for an ask withdrawn before the owner answered, and what the call did once allowed or sent. Each call line is a patch link to ?call=<id>, which opens the call's detail. The agent's name and icon head the first entry of a turn only, the run of a turn that wrote nothing included, and the turn's run offers Copy reply for its last message, once per turn, under its evidence row. The page sends the reply text for the clipboard only on Copy reply."
- id: ontic.web.threads.req.plan_bar
  priority: must
  statement: "While a turn runs and its agent keeps a step list, `OnticWeb.Components.ThreadTrustComponents.plan_bar/1` shows it above the work row and in the Inspector, folded to one line that names the step the agent is on; it never opens by itself. `OnticWeb.ThreadLive.Entries` keeps one list per turn (`plan`), and the newest whole list wins. It comes from a tool call (Claude's TodoWrite, Antigravity's update_steps) or from a `plan` event (Codex's turn/plan/updated, the ACP plan update Grok sends), both read by `Ontic.Activity.plan_steps/1`. An empty list clears it, a list that cannot be read changes nothing, and it goes when the turn ends. A subagent's list and one of a turn that is over never touch it. A step is pending, in progress, done, skipped or failed, and a word Ontic does not know is pending. Only done steps count. Failed and skipped steps say so in words, and a plan with one never reads as complete. Antigravity's manage_task is about its background tasks and is no plan. Grok's todo_write names some steps by id alone, so it draws no line and gives no list."
- id: ontic.web.threads.req.rendered_markdown
  priority: must
  statement: "An agent's prose renders as HTML through `OnticWeb.Markdown.parts/2` in the thread, while it streams and after, on / and in the session reader: headings scaled to the body type with no ids, bold, italics, strikethrough, ordered and unordered lists, links and bare URLs, inline code, fenced code, tables and blockquotes. Agent text is untrusted: raw HTML in it shows as escaped text, a link keeps only an http, https or mailto destination and opens in a new tab with rel \"noopener noreferrer\", an image shows as a link, and the output is sanitized. Fenced code wraps inside its box line by line, each line a span hanging 2 ch inside its own indent (`--i`), under a bar with the language and Copy, and a fence over 30 lines shows 20 and \"Show all n lines\". While a message streams, the fence still being written keeps every line and shows its last 20 rows at a fixed height, so it never shrinks and each new line comes in at its bottom; past 30 lines it reads \"Show all n lines so far\", and once it closes it folds like any other. The expanded fence pins Copy and Collapse below the thread header and any open Find bar with 44 px targets. Collapse preserves the first visible entry within 2 px when the scroll range allows it. Otherwise it keeps the folded header visible. A tap on Show all keeps the fence open through later patches until Collapse, and it opens the fence where it sits, so the page stops following the reply until they scroll to its end and a later patch never scrolls the fence's first lines away. A table carries `cols-N` and every cell after the first its header as `data-label` (`data-short` for a column whose header is 12 characters or fewer and whose cells are 18 or fewer), so it reads as a table while each column gets 92 px and as records narrower (always at 9 or more columns). Paths and ids outside fences read as references (ontic.web.threads.req.prose_references), and inline code carries no fill or padding. A bare URL shows without its scheme and www., cut to host, first segment, … and the last two segments past 60 characters, with breaks after each slash and its full href. Every link to the web, named or bare, ends in the mark of a link that leaves Ontic, and its whole address shows beside it on hover and on keyboard focus, read from the link itself with nothing fetched. A link to one of Ontic's own pages or to a mail address has neither. Inline code over 24 characters breaks after each / . _ and ::, shorter inline code moves to the next line whole, link text wraps anywhere, and headings read at the lead size or smaller in two levels. A link keeps its destination when the scheme is http, https or mailto, brackets, braces, pipes and non-ASCII included, and a marker inside link text stays text, so a chip never nests in a link. Prose that holds =\" leaves every tag, link and chip around it intact. While a message streams, a table shows once its header and a whole delimiter row have arrived, never its header as a paragraph of pipes, and grows a whole row at a time. In the thread and session reader, agent prose citations render as chips inserted after sanitizing. A citation opens the fact's panel, or reads Unknown fact with its ref when the fact is gone. A marker in inline code or a fence stays literal. An open message renders with its open syntax closed, so no prefix of a streaming reply shows fence backticks, emphasis marks or half a marker as text, and the finished message renders the same as its stored text. Only the end of an open message drops a half marker; a [[ that never closes keeps all the text after it. The owner's bubbles, the reader's prompts and every object payload stay raw text. Across the app the browser colors closed fences with a supported language using the same line spans and keeps unknown languages, open fences and lines over 1,000 characters plain. Highlighting changes no line height, wrapping, fold or copied text."
- id: ontic.web.threads.req.thread_lane
  priority: must
  statement: "The message renderer and composer hooks must contain no installation-specific owner name. They identify the owner by role. A thread's entries sit in one lane on one text edge: prose to the measure, code and tables to the lane's width, objects to their own frame. From the desk breakpoint the composer card's inner padding (`OnticWeb.ThreadComponents.composer/1`, #composer-card) brings its field's text onto that same edge, the lane's 24 px inset. An agent's first entry of a turn opens with one head line, its name and time, with a 24 px mark hung in the margin left of the text edge from the hang breakpoint (81rem, where the 960 px lane beside the rail leaves it room) and a 20 px mark inline below that breakpoint or whenever the available margin is narrower than 36 px. The owner's bubble reads at the prose size (17/26) with its time under it. No entry wrapper carries padding or a margin of its own: app.css spaces #entries by data-entry with the gap tokens, gap-block between entries, gap-turn above a bubble that follows anything else, gap-para between two of the owner's bubbles or two agent messages of one turn, and the phone tokens under the phone breakpoint."
- id: ontic.web.threads.req.prose_references
  priority: must
  statement: "In an agent's prose, inline code that is a path (two or more segments with a leading /, ~/, ./ or ../ or a file name with an extension, one segment after ~/, ./ or ../, or a top-level folder such as /tmp or /Users, with an optional :line or :line-line) or an id (a UUID, 12 or more hex digits with a digit and a letter, or an opaque token), and a bare word that is an id, renders as a reference with the ref-fill behind it, never as code; a bare path stays text. A path over 24 characters reads as its file name and line, with its parent folder when another path in the reply shares its file name, and a name still over 24 characters is cut in the middle to 24, keeping its last word with its extension and line (202612071200…_tokens.exs), so a reference never wraps and always sits on one line. In the thread, paths and ids open the same reference sheet. It shows the full value and Copy, opens under the selected reference on the desk (or above when room down to the dock is short), and rises from the bottom on the phone. Escape closes it and returns focus to the reference that opened it. Other pages place a path's sheet after the block that names it. On the phone a reference inside a sentence takes taps only in its own line, so a link right over it keeps its tap, and one alone in its paragraph, list item or cell takes 44 px. An id reads as its first and last four characters (dashes dropped, 0f3a…9c21), and outside the thread a tap copies it whole and shows Copied next to it. A ticket chip (ontic.web.threads.req.ticket_chips) reads the same way, inline after its glyph and in the line's own height. A fact marker renders as inline text with its kind glyph, its words wrapping with the sentence, underlined solid when confirmed and dashed in the mark color when unreviewed, with a 44 px hit area on the phone. Inline code is unfilled mono at 0.88em and nothing inline grows the line box; fenced code reads at fs-code-block on the well, and pre code takes the pre's size once."
- id: ontic.web.threads.req.turn_outcome
  priority: must
  statement: "The line under a finished turn's last message says what came of the turn, from its calls' own records and never from the agent's prose. Files: the names and count of the files its completed edit calls touched, with the added and removed lines those calls carry; a tap opens the diff on them where the thread has one. A failed or denied edit, a write to Ontic and a file a shell command changed are not named. `Ontic.Activity.edited/1` is the one count of a turn's edited files, so this line, the drawer's Work line and a linked machine's page give the same number. Tests: what the last command that ran a known test runner came to. `Ontic.Activity.Tests` reads the runner's own summary line, since a pipe hides the exit status and not every harness reports it: a summary with failures reads Last tests failed, one with none on a completed call reads Last tests passed, and anything else reads Tests ran, result not seen. A file edited after that command adds files edited since. Questions: how many the turn asked, by the harness's question or decisions.ask, that still wait on the owner; the count drops as they are answered. A part with nothing to say is left out, and Zen hides the line. A linked machine's thread reads the tests and the file count in its evidence label."
- id: ontic.web.threads.req.evidence_fold
  priority: must
  statement: "Upload previews stay within the thread project’s upload directory before and after resolving symlinks. Copy reply removes grouped fact markers, their backticks and intervening commas. On phones the large Evidence sheet clears the thread header. Switching Inspector tabs preserves the selected turn, expanded work groups and call outputs, and the scroll position of the list and each detail separately even when another turn finishes. In a thread with workers, flows or helpers, Work shows their list or a turn's evidence: Work on one switches to the other, and Work after another tab returns to the one left. Changing threads clears this memory. Latest turn jumps from older evidence to the newest turn, including local work in progress. The active drawer follows visible calls, supports call detail and Back, and stays on the same run when it finishes. Changing domain focus refreshes receipt counts on the row and in the open drawer. An opened thread draws its messages without waiting for the receipts of rows that hold something else: those come after, inside their row, so nothing moves, and a row the page has dropped stays away. A row that only a receipt makes comes with the messages. The written fact tally, labels and links follow the same visibility rules, including when switching back. A visible written fact still counts when its call is hidden. A queued reply uses its recorded turn identity, or the ending turn at a shared timestamp at transcript precision. Undo restores retracted brief and read counts in the open receipt even without a citation or write. A fact correction updates the open receipt and row for brief, read and cited facts, even when the turn wrote none. Compact marks show nonzero citations, changes and evidence. A brief alone adds no footer. The Evidence tab skips brief-only receipts when choosing the latest turn. The drawer shows distinct cited facts and a decision subtotal. Clickable chips put changed facts first, then decisions before notes. A closed How the agent knew disclosure separates brief, retained and read counts and shows changes to uncited context separately. When an agent's message holds a section titled Evidence or References (a markdown heading, a bold line or \"Evidence:\", outside fences) with no heading after it, `OnticWeb.Markdown.evidence/1` splits it off as items of a ref and what it shows (a list item, or a line that opens with a path, filename, web or file link, fact group, id or inline code, as `ref` - what, preserving fact markers in the ref). The section ends at the first line that is no item: a closing question, a paragraph or a fence after the items stays in the prose, after the text before the heading. A section followed by another heading, inside a fence or with no items stays in the prose. The thread withholds a trailing Evidence or References heading and its section while the message is open, including before its first item arrives. Notes between calls stay inline. The turn keeps its place when the message ends and nothing folds in place: under each finished turn's last message its run draws one evidence row, `OnticWeb.ThreadComponents.evidence_row/1`, \"Evidence · 6 refs · 11 commands · 2 facts\", naming only what the turn holds (`Entries.tally/1`): the items of its messages' Evidence sections, or with none the paths and ids its last message names in inline code outside fences; the calls it ran, plumbing left out; and the facts they wrote. A turn that holds none of them draws no row. The row is 32 px on the desk and a 44 px tap on the phone, its glyph hung in the margin from the hang breakpoint; a run that ends a turn while the page shows it fades in over dur-block-in, and nothing above it moves. The row is a patch link to ?evidence=<run id>, which opens the turn's drawer, `OnticWeb.ThreadComponents.evidence_drawer/1`, in `OnticWeb.Components.Surfaces.sheet/1`: the Inspector splits beside the thread from 1120 px and overlays it below that width, with a 92 percent sheet on the phone. Its tabs are Usage, Evidence, Context and Artifacts. Sources lists fact groups, focused entity and ticket links, HTTP(S) links and local previews before a closed Copy details disclosure with full inert values. Empty or punctuation-only values have no Copy. Facts written precedes Work. Only a local thread can open ?file=<index> inside a selected run. It reads an excerpt asynchronously after checking the listed path, its real destination, allowed roots and secret rules. Back or Escape returns to the list. Opening the list reads no files and adds no mount queries. A call opens its detail inside the same drawer (?call=<id>&evidence=<run id>) with Back to the list, so the drawer and the call detail never both open. Escape closes one layer at a time: a call's detail goes back to the list, and the list closes the drawer. While the drawer is open its row reads aria-expanded and carries the 2 px ink bar. Elsewhere, the session reader and an acceptance answer, the section folds in place as \"Evidence · N\", one row per item with chips for fact groups and Copy for other refs. Its evidence link stays within the prose measure and reads in graphite on the page canvas, without a border or fill."
- id: ontic.web.threads.req.subagent_strip
  priority: must
  statement: "Each subagent a thread's harness runs (`work_started` to `work_done`, helpers left out) shows in one strip, `OnticWeb.ThreadComponents.subagent_strip/1` (#subagent-strip), outside #entries: under the work row while its turn runs and under the thread after the turn ends, until every subagent finishes. A row (`subagent_row/1`, 32 px on the desk, 44 px on the phone, its glyph hung from the hang breakpoint) reads the breathing live dot, the subagent's name (Subagent when it has none), then on the desk its type and what it does now in words that stand without a target (`Ontic.Activity`'s, a shell call reading Running a command and a code search Searching the code), never a tool's wire name, so a tool `Ontic.Activity` does not know shows no words at all, then its tool count, its tokens on the desk and its running clock. Its start and progress change only the strip: no #entries insert. While any subagent runs, an idle thread reads Working. A reload or reconnect reads the live ones from `Ontic.Runtime.info/1` (`Entries.reattach/6`), so the strip comes back at once. A subagent leaves the strip when it finishes, and when its session ends or dies it stops there. The strip steps aside while the socket is down past the reconnect grace."
- id: ontic.web.threads.req.subagent_evidence
  priority: must
  statement: "A turn's run carries the subagents it started, live, from storage (an Agent, Task, invoke_subagent or spawn_agent call, with the id, status and usage Claude or Codex stored beside it, its name and type read as the live launch reads them through `Ontic.Harness.Subagent.identity/3`, and an invoke_subagent with no stored id keeping its call's id as agy's live launch does) and from the session's finished subagents on a reattach, so each subagent shows once with the same name, type and id live, on a reattach and after a reload. Its evidence row counts them, \"Evidence · 2 refs · 1 subagent · 3 commands\", and a turn whose only work was a subagent still draws one. A call that started a listed subagent counts as that subagent, never again as a command, and its drawer's Work leaves it out. The drawer lists them under \"Subagents · n\" (#evidence-subagents): each its name and a text lamp, Running with its clock, Done, Failed in stuck or Stopped, then its type, duration, tool count and tokens, then its summary on two lines at most. A subagent that finishes after its turn ended settles into that turn's run, which draws again in place with its new state. A turn opens on the page when its session moves into running, since Claude, Codex and ACP stamp no turn_started on a prompted turn, so a subagent always lands in the turn that started it, never the one before."
- id: ontic.web.threads.req.subagent_transcript
  priority: must
  statement: "A subagent's row in #subagent-strip and its row in the turn drawer's #evidence-subagents are patch links that open its transcript: ?subagent=<work id> from the strip in a drawer of its own, `OnticWeb.ThreadComponents.subagent_drawer/1` (#subagent-drawer, `Surfaces.sheet/1` over the page from the right on the desk and at the 92 percent detent on the phone), and ?evidence=<run id>&subagent=<work id> inside #evidence-drawer with Back to its list, so Escape steps back to the list first and then closes the drawer. The open strip row reads aria-current and carries the 2 px ink bar. The page reads the transcript lazily in `start_async` through `OnticWeb.ThreadLive.Thread.subagent_transcript/2` and `Ontic.Harness.Subagent.read/3`, from the harness's storage only and with no SQL on open, waits for history when the link opened the page, and drops a result whose request is stale. The head reads the subagent's name, its state in words, then its type, time, tool count and tokens, with Refresh while it runs. The body reads Loading transcript; with nothing saved, its summary and that the transcript shows once the subagent saves it, with Refresh transcript while it runs, or that none is saved; a failed read through `<.failure>` with Retry and Ask Operator; or the transcript: the first prompt as Brief, replies in prose, and each call one line, a failed one in stuck-ink with its word, that opens to its input as rows and its output clipped to 2,000 bytes, under a note when only the newest part shows. When the open subagent finishes, the drawer reads its transcript again once with no tap. The transcript stays in the page's assigns only while its drawer is open."
- id: ontic.web.threads.req.own_work
  priority: must
  statement: "A turn's Activity lists what the program runs by itself beside the subagents, under In the background: background commands, monitors, timers and loops, each with its name, its state and how long it runs, or its rule, next time and rounds. The latest turn also lists what earlier turns left running. Activity's first page lists all that runs now, agents and workflows included, and its button counts it (a timer only waits, so it does not count). The strip keeps subagents and workflows only. A row opens in the drawer the subagents use, under the same ?subagent= link: a command or monitor shows its command and the end of its output with Refresh, a timer or loop what it asks and its times, a workflow its phases with each agent's brief, last step and answer and a link to its transcript, from which Back returns to the workflow. Where the program keeps nothing Ontic can read, the drawer says so, and a call of Grok's whose work goes on unreported reads Ontic cannot see inside."
- id: ontic.web.threads.req.phone_width
  priority: must
  statement: "At 320, 390 and 1440 px wide, on every route, the document and #main are no wider than the viewport: long tokens and URLs wrap or middle-cut, fenced code wraps, a table turns into records when narrow, a call line's words shrink and truncate so no tool name widens it, a system line and the composer's error wrap, an ask or hold object fits its frame whatever the tool name's length, its If rows stack under 761 px and its controls put the secondary actions in one row of equal columns over the primary, and on the phone every input, select and textarea reads at 16 px or more. `scripts/phone_check.sh` checks every route in a light and a night browser session at 320, 390 and 1440 and exits non-zero on a miss; on a thread it also holds every line box in .md-prose paragraphs to the prose leading within 1 px, prose lines to 100 characters on the desk and thread text to two left edges at most, finds at most one evidence row per finished turn, each 32 px on the desk and 44 px on the phone, no box in #entries past its frame, checks that a tapped evidence row opens its drawer (360 px from the right on the desk, 92 percent of the screen on the phone), that a call in it opens its detail with Back and Escape goes back to the list, then closes the drawer, and taps a file reference brought to just above the dock at the thread's end and finds its sheet between the header and the dock, on the desk within 16 px of the reference."
- id: ontic.web.threads.req.activity_copy
  priority: must
  statement: "`Ontic.Activity` gives every tool call its words from its name and input alone, the same on Claude, Codex, Antigravity and Grok: a verb and a short target per family (files, code search, shell, the web, the graph, the board, MCP services by name), a shell call's description as its words with its command head (program, subcommand and first plain argument) beside them, a result hint from its output (lines, matches, results, hits, issues, facts; a write's lines; \"No matches\" for a grep or rg that found nothing, its exit 1 included; \"n+\" once the output was cut, which `Ontic.Activity.result/5` hears as `truncated?`) and one error line from a failure. A call that has not run never reads as done (`Ontic.Activity.verb/1`): while it waits on the owner or is held it reads \"Wants to send ...\", and once denied or withdrawn \"Did not send ...\"; a draft or a proposal, whose call made what the owner decides on, keeps its past form. A linked machine's calls read the same. A run reads as one sentence of clauses, writes first, then by count, failed calls and calls that did not run left out, at most two clauses and \"n more steps\"; a patch of several files counts each of them, and a restore names its version (\"Restored Triage PM to v5\"). A collection's preview lines (`Ontic.Activity.preview/1`) and an ask's title never show JSON or Elixir terms: a description that reads as JSON gives way to the command head or the service. Durations read 1.5s, 21s, 1:42 or 12 min. An ask's tray reads \"Allow <words>\" and its Home row reads what the agent wants (`Ontic.Activity.ask_title/2`, \"Wants to run git push\")."
- id: ontic.web.threads.req.code_mode_script
  priority: must
  statement: "A Claude Code Mode script, the REPL call, reads \"Ran a script\" in `Ontic.Activity`, never \"Used REPL\", and adds no clause to its run's line while the calls it ran sit in the same run, so a turn with one script that ran three calls draws one work row whose line names those calls (\"Read 2 files, ran a command\"). With no calls of its own it reads \"Ran a script\". Poll, which only waits on a running script, is plumbing. A script that failed with the call it ran counts once, as that call, in the run's line and its failed count. The script stays a row of the turn's evidence drawer with the calls it ran under it behind a hairline, each with no time of its own, since Claude stamps them with the script's end (`script_id`). Its call detail shows the code under Script and what the script returned under Output, never Code Mode's `<repl-output>` framing."
- id: ontic.web.threads.req.call_detail
  priority: must
  statement: "?call=<id> on a thread opens that call's detail in OnticWeb.Components.Surfaces.sheet/1 (desk :drawer, detents :medium and :large): over the page from its right edge at every desk width, so the thread's centered column never moves or rewraps under the line the owner clicked, in a bottom sheet on the phone, and on the session reader over the page: the call's words and time (through Ontic.Stamp), what it asked (each key breaking only after a dot, with a <wbr> there) (a shell call's description and exact command, an edit as its diff, any other input as rows at any depth) and what came back (a JSON collection's count and first three items, one object's rows, raw JSON behind \"Show raw JSON\", a shell's last 12 lines, other text's first 12, an error in full) with Copy output. On ThreadLive, a successful output over 64 KiB sends a bounded preview first. Show full output reveals the original and makes Copy output available. Smaller results carry one raw copy for the clipboard. Show raw JSON displays formatted JSON below the digest and Hide raw JSON folds it again. The sheet shows the harness's full tool name, such as an MCP id, behind \"Show raw\". It reads the live session's record of its last 50 calls first and loads a cache miss from the harness's storage in the background while the sheet shows Loading, and a call neither holds reads \"This call is no longer in the session's records.\" Close, Esc and a drag down on the sheet remove ?call=, and the open call's line, where the page shows it, is the selected row: it carries aria-current and the 2 px leading ink bar (ontic.web.shell.req.current_state), never the fill a hovered line takes, and loses both when the detail closes. With ?evidence=<run id> as well the detail opens inside that turn's drawer with Back (req.evidence_fold), and Esc goes back to the drawer's list. Switching focus closes a write detail if any fact it includes becomes hidden, including input premises and the previous fact in a replacement. The same input checks apply while a write runs and after it fails. A failed write also checks fact refs and IDs in its error. Narrowed focus hides cut errors. Even in All, an incomplete result must pass the visibility checks for every known input and error ref. A narrower focus also hides completed fact writes with truncated, undecodable or unidentifiable results. Direct links cannot reopen that detail while the fact is hidden. Retracting a premise or a fact named only in an error closes the detail and hides the call immediately. Undo restores the call without reopening the detail."
- id: ontic.web.threads.req.composer_keys_and_draft
  priority: must
  statement: "At keydown, Return adds a line where html carries data-phone-keys, which app.js sets on a touch screen with a coarse pointer and no hover whose viewport width or shorter screen edge is at most 760 px, so a landscape phone counts. Elsewhere Enter sends, including on desktop and larger iPads with or without a hardware keyboard. Shift+Enter adds a line. Cmd+Enter and Ctrl+Enter send everywhere, even with a slash option highlighted. Alt+Enter never sends or picks. A tap on Send keeps keyboard focus. A single finger moving down at least 36 px and more than 1.6 times its horizontal travel dismisses the keyboard, except over the dock, horizontal scrollers, overlays or a selection. Send dispatches thread:send with the message id on #main. With #thread-pending, every message immediately appears there with a clock and the focused field starts a new draft. The bubble previews each attachment by name, a photo with its thumbnail, and notes a /btw or /decide (Asking on the side…, Saving decision…), a cold start (Starting session…) or a steer (Steering…). Attachments stay in the composer until composer:sent. The matching entry or composer:sent removes the local bubble before the next paint. A provisional peer entry keeps the recovery text until the peer accepts or refuses the send. Pending bubbles use the same spacing as confirmed entries. A matching draft:sent or confirmed history entry clears the saved Restore chip even after switching threads. Confirmed owner history clears an untouched recovered draft by id or by matching text under a new id. Earlier identical prompts and provisional echoes leave it intact. Recovery preserves focus in other fields. With the keyboard open the composer caps its height at whole lines and shows the quota gauge only near or at the limit. A refusal or eight seconds without acknowledgment returns the text to the empty composer or offers Not sent with a plain Restore button beside a newer draft or a kept attachment. Eight seconds without acknowledgment drops a local command's bubble and returns nothing. Pages without the slot wait for a matching composer:sent to clear the draft and close the slash menu. A refusal keeps both. A keydown with isComposing or keyCode 229 leaves input to the keyboard, and the Send button submits on every device. Above 760 px a line under the card, #composer-hint, reads \"Enter sends, Shift Enter adds a line.\" while the thread holds no message, and leaves with the first. Key hints follow the same test (the phone-keys variant): where Return adds a line, #composer-hint and #composer-running-hint leave, and where Enter sends, an iPad included, they show. A draft that contains only whitespace or nothing at all sends nothing unless it carries an attachment or chip. While the socket is down, a sent message with no attachment waits in the thread as \"Sends when the connection is back\", also across a reload of the page, and goes out once after the reconnect with its own message id. A /btw, a /decide or an attachment stays in the composer meanwhile. Past the reconnect banner's 2 second grace the composer reads \"No connection. What you send goes out when it is back.\" with no spinner; a shorter drop does not. Text that was typed and not sent is still in the composer after the reconnect and was not sent. Coming back to a thread in the same tab puts the caret where it was in the draft, and returns the focus when they left while writing, with no press on the messages since. The draft is kept in the browser and never written to the database."
- id: ontic.web.threads.req.draft_copies
  priority: must
  statement: "The browser keeps a thread's draft, its chips, the stash and the messages held for the connection twice (assets/js/stored_drafts.js): in localStorage, which its tabs share, and in the tab's own sessionStorage, since WebKit can lose every localStorage write a second later and throw nothing. Each write and each clear leaves its time beside the shared copy (`ontic:at:<key>`), so a read takes the shared copy when it has a write at least as late as the tab's, and the tab's copy, an empty one included, when the shared one lost it. Typing writes the tab's copy at each keystroke and the shared one once it pauses for 400 ms, since the browser commits each localStorage change to disk. The shared copy is written at once when the field loses focus, the page is hidden or left, or the thread changes, and a send, a clear or a stash ends the wait. A waiting draft gives way to a later one that another tab wrote, and outlives a clear there. So what was sent, cleared or accepted never comes back from an old localStorage entry, a held message goes out once, and what one tab sends or clears is gone in the others. A page writes only the draft and the held messages it changed itself, and empties its field once another tab sent or cleared that draft or a later version of it. A draft changed here is stored again then, so a reload keeps it. A held message goes out by itself from the tab that held it, or from another within 5 minutes. An older one, as after a restart, waits as Not sent with Restore and stays stored until they restore or dismiss it. After a write, a key of this page alone is read back 2 seconds later. After a good check the next one waits a minute, and then runs if anything was written since. When it is missing or a write throws, #drafts-failing says once among the toasts 'This app cannot save right now. Copy unsent text, then quit and reopen it.' It stays from page to page until Dismiss, moves nothing, and does not come again in that tab. A change by another tab, one that empties localStorage, or a draft sent or cleared meanwhile never raises it. What a tab empties so is gone in the others too."
- id: ontic.web.threads.req.message_once
  priority: must
  statement: "Every message the composer sends carries a message id chosen for that draft. For a draft still in the field awaiting acknowledgment, the composer resends the last unanswered push once after reconnect with the same id and text if the draft has not changed. A second reconnect sends nothing again. A refusal answers the push and leaves the draft for the owner to send again. Every edit gives the draft a new id, so an id belongs to one text: a late reply leaves an edit in place, and two tabs that change one draft send two messages. From the send on the id stays. A submit repeated with the same id, from a double tap or a resend after a reconnect, renders one bubble on every page open on the thread and reaches the session once, as one turn or one queued message."
- id: ontic.web.threads.req.kept_messages
  priority: must
  statement: "A message the owner sends while Ontic updates, or to a thread on another machine that is out of reach or updating, is kept and never refused (OnticWeb.ThreadLive.Kept). It is one Oban job per message id, so it outlives the restart. It goes out once, by its message id, after the messages kept for the same thread before it, and a later send waits behind them. Every page open on the thread shows its bubble marked \"Sends after the update\" or \"Sends when <machine> is back\" with Cancel, which returns the text to the composer. If the thread then refuses it, the bubble reads \"Not sent yet.\" with the reason, and Ontic tries again every 30 seconds until it is sent or cancelled, unless the thread's machine closed it to this one, which ends the tries. A message behind it reads \"Waits for the message before it, which <machine> refused\", with Cancel the one before beside its own Cancel."
- id: ontic.web.threads.req.send_in_new_thread
  priority: must
  statement: "In a chat on this machine an arrow beside Send opens a menu with Send and Send in a new thread, which Cmd or Ctrl with Option or Alt and Enter does too. It opens a thread under this one with the typed text, its attachments and chips (ontic.runtime.session.req.child_thread), whose first message is kept and goes out at once (OnticWeb.ThreadLive.Kept). The page stays on the thread, and for 8 seconds a toast names the new one with Open. The composer empties once the thread and its message are stored. Until then the text stays, and a refusal says why. A second tap opens nothing more. Without a connection nothing is sent, and after one that broke before the answer the page asks whether the thread is there, never sending again by itself. /decide, /remember and /btw are refused, since they act on this thread. For a thread in a worktree the entry says that the new one gets its own from main and does not see the changes made here. When its session or its worktree cannot start, the message stands in the new thread with the reason and is tried again. A worker's or helper's thread and a side chat do not offer it."
- id: ontic.web.threads.req.linked_new_thread
  priority: must
  statement: "The composer of a linked machine's thread offers Send in a new thread as a thread here does (req.send_in_new_thread), when that machine's Ontic says it can (new_thread in the thread's JSON: folder or worktree). The new thread opens on that machine, under the one the page shows: this one first sends the files, then POST /peer/v1/operator/threads/:slug/children (OnticWeb.Peer.ChildController), where the same function runs that a thread's own page runs (OnticWeb.ThreadLive.NewChild). The page does not wait on it. The text stays until that machine has the thread and its message, and Open in the toast goes to the thread there. When the answer is lost, the page asks with GET .../children/:message_id, which knows only what was opened from that thread. A machine out of reach takes nothing, and the text stays with the reason. A thread of a project that is only shared does not offer it."
- id: ontic.web.threads.req.seen_while_visible
  priority: must
  statement: "The thread records its last visible output as the owner's visit. A page that first reports itself hidden clears its opening stamp. A page that was visible keeps its last stamp while hidden, even as new output renders. Becoming visible again stamps the current time. Opening another thread while hidden does not stamp a visit. A send still stamps a visit. A linked machine's thread follows the same rule: its page marks it read there as it opens and as a turn ends while the window is in view, and for what came while it was hidden once it is in view again. So a window in the background, also one that connects again by itself, never takes the mark off a reply they have not seen."
- id: ontic.web.threads.req.since_card_before_session
  priority: must
  statement: "Opening a thread whose agent has no live session renders the since card from Ontic's records, with the same items as the since list `Ontic.Context` builds for that moment, and starts nothing until the owner sends a message: no `start_session/2` call, no bearer, no `sessions` row and no harness process, however many threads they open, and a focus, a tap or typing in the composer starts nothing, so a draft never leaves a session record that could fail and hide the thread's history. When the agent had an earlier session, the thread links to that session's reader at /sessions/<id>. With no earlier session the thread reads \"No sessions with <agent> yet. Your first message starts one.\" On a phone-width page the since card shows as a one-line summary that opens to the full list. `OnticWeb.ThreadComponents.since_items/1` renders the card's items from that list."
- id: ontic.web.threads.req.history_across_sessions
  priority: must
  statement: "With no live session, a thread shows its newest session's conversation, passing over starts that failed before the harness answered (ended crashed or in error with no harness id or pointer; `OnticWeb.ThreadLive.Thread.history_session/1`), so a failed start never hides the history before it. A live session that goes on with an ended one has no store until its harness answers, so until then the thread, here and on a linked machine, reads the store of the session before it (`Session.resumed?/2`), and what is new stands below, the message that runs now among it: the session process keeps its words in memory until the turn ends, and they are drawn from there while no store exists. A passed-over start that ended stuck (`Thread.history_sessions/1`) still draws its turn end, with Retry and Ask Operator, under that history, so the header reads Stuck as the rail does. Its pending asks, holds and drafts from any of its sessions, and from the helpers those sessions started, stay in the thread (`Thread.holds/4` with `thread:`, in the same read as the chain's) while the rail counts them."
- id: ontic.web.threads.req.first_message_starts_session
  priority: must
  statement: "the owner's first message in a thread starts its session: when no session is live or starting, the message calls `Runtime.start_session/2` once for that agent's chat, and becomes its first turn; when one is starting, the message waits for it. Either way the thread shows \"Starting a session on <harness>\" from the send until the first turn starts. When `start_session/2` refuses, the thread shows why and what to do, such as \"Claude k3 is disabled. Enable it in Settings → Profiles and models.\" or \"work is not signed in. Sign in to Claude on this machine, then send again.\", the text stays in the composer and no turn starts."
- id: ontic.web.threads.req.one_session_every_device
  priority: must
  statement: "Every page open on an agent's thread attaches to the agent's one live session. Two pages on the same thread, such as the phone and the desk, show the same entries in the same order as events arrive, and a message from either page goes to that session. While a session is live, no page starts a second one for that agent."
- id: ontic.web.threads.req.queued_mid_turn
  priority: must
  statement: "A message the owner sends while a turn runs shows at once as their bubble on every page open on the thread. While the agent has not read it, it is marked \"Read at the agent's next step\" where the harness takes messages during a turn (ontic.runtime.session.req.next_step), otherwise, and for a command, \"Read after this turn\". Once the agent read it in the running turn, every open page shows Read and the time under it, and it stays in that turn's place in the conversation, also after a reload. When the running turn ends, the messages it did not read go in the order they sent them, each starting the next turn, and each bubble loses its mark when its turn starts. Cancel removes a pending owner message from every open page and restores its text in the empty composer on the requesting page. If text, an attachment or a pending send occupies it, Cancelled with a plain Restore button shares one row with failed sends. Restore inserts at the caret without sending. Dismiss drops the offered text. After dispatch a late click leaves the turn intact and shows a notice. Only a delivery event clears the queued mark. Cancellation on another page can never produce a delivery update. Each queued bubble offers Stop and send, which stops the running turn as Stop does and sends that message as the next turn, ahead of the other queued messages. Stop and send and the turn's Copy reply are text buttons (`<.button intent={:tertiary}>`), each a 44 px target on the phone."
- id: ontic.web.threads.req.stop_redirects
  priority: must
  statement: "The composer renders both buttons. Stop appears only while a turn runs with no trimmed text, attachment, chip or upload. Send stays visible but disabled during preparation and upload, including when the socket reconnects while an image is still being prepared. When Stop replaces Send in an open thread, it ignores taps silently for 600 ms. In a thread just opened it takes the first tap. A message sent during the turn queues as usual. Stop sends the session a cancel, the turn ends with stop reason cancelled, and the thread reads \"You stopped the turn at <HH:MM>. Send a message to redirect it.\" (its time through Ontic.Stamp.at/2, so another day reads \"on Thu at 09:13\") The session stays live with the same id, and their next message starts a new turn in that session."
- id: ontic.web.threads.req.end_session
  priority: must
  statement: "Session info offers End session while the agent has a live session. It ends the session with end reason ended_by_owner, the thread reads \"You ended this session at <HH:MM>. Your next message starts a new one with a handoff from this one.\", no toast repeats it, and their next message starts a new session through `start_session/2`."
- id: ontic.web.threads.req.never_interrupts
  priority: must
  statement: "Closing the page, losing the connection or locking the phone while a turn runs never touches the session. A page's exit or disconnect sends no cancel, ends no session and changes no session status, and the turn runs to its own end."
- id: ontic.web.threads.req.reattach_once
  priority: must
  statement: "A page that mounts or reconnects on a thread shows every event of the live session's turns exactly once: finished messages read through the harness module's `history/1` for the session's pointer, then the running turn's ring. A message in both storage and the ring, matched by harness message id, renders once. Where the ring carries no message id, storage supplies the turns before the running turn and the running turn's prompt, which the ring lacks, and the ring supplies the rest of the running turn; storage that has not yet written the running turn's prompt (fewer prompts than the running turn's place among them) supplies every turn it holds. Where storage names messages by other ids than the ring, as Antigravity's numbered steps do, an answer stored since the running turn began is the ring's own and comes from the ring alone. Every event the session broadcast while no page was connected appears after the reopen. When the same LiveView rejoins, the thread stays drawn while history loads and keeps its reading position when the new entries arrive. This holds on Claude, Codex, Antigravity and Grok. `OnticWeb.ThreadLive.Entries.reattach/3` does the merge, and `OnticWeb.ThreadLive.Entries.step/2` folds in each later event."
- id: ontic.web.threads.req.per_thread_state
  priority: must
  statement: "A thread's start, the messages sent into it and its topic's messages belong to that thread. ThreadLive keeps the slugs whose start is running and the messages sent into each start by slug, so a start that answers after the page moved to another thread changes nothing of the thread on screen and never clears that thread's start, and a send there starts no second session. A message sent while its thread's start ran still reaches that session when the start answers after the move: the thread's other pages show its bubble and the browser drops its draft (`draft:sent`); if the start fails, the text stays in that thread's composer and an error toast reads \"Your message to <agent> did not send. It is still in that thread's composer.\" Every message on a thread's topic is `{:thread, topic, message}` and a page drops one whose topic is not its thread's, so one left in the mailbox at a move never lands on the next thread or attaches it to the last thread's session. The page monitors the session process it attaches to: when that process dies, its turn ends on the page as a failed turn would: open runs and messages close, an open call detail reads Stopped, and Working leaves. When the process died without ending its session, a failure in stuck-ink reads \"The session stopped at <time>. Your next message starts a new one.\" with Ask Operator, briefed with the session, the thread and the runtime modules. If a worker send finds the session gone before the page hears, the page detaches and updates presence with the send refusal. A chat send whose relaunch also ends before taking the message clears Working and leaves the message in the composer to send again."
- id: ontic.web.threads.req.chips_follow_facts
  priority: must
  statement: "A thread page acts on a ledger notice only for the tables it shows, and once per change however many of its topics the change reached: a hold notice refreshes the rail and redraws only changed asks or holds and the runs that own them; a change to facts, nodes, fact sources or sources reloads the facts it cites and redraws only the runs and agent messages that cite a fact that changed; an unchanged fact map, an unchanged hold and an unrelated change such as an attention ack each insert zero entries. The header and Session info read presence from the socket, assigned when the thread, its session, helpers or hold count change. The page subscribes to each tracked fact’s project topic and to the global fact topic for projectless facts, so a fact reviewed anywhere turns its chips, in prose and in runs, from dashed to solid with no reload."
- id: ontic.web.threads.req.linear_scanners
  priority: must
  statement: "Every scan over text that grows with a turn does work linear in its length. Rendering an open message (`OnticWeb.Markdown.parts/2` with `open: true`) that ends in a run of emphasis markers or backticks, or that holds a table whose delimiter line is a long run of spaces, reading the error line (`Ontic.Activity.error_line/2`) of a line of spaces before a trailing parenthesis, and reading a finished turn's Evidence (`OnticWeb.ThreadLive.Entries.evidence/1`) from a reply that is a run of backticks or tildes, finding ticket ids (`OnticWeb.Markdown.ticket_ids/1` and the ticket pass of `parts/2`) in text of ids, dashes, near misses or inline code, and finding entities (`OnticWeb.Markdown.entity_keys/1` and `parts/2` with `entities`) in text of slugs, dashes, near misses, links or UUIDs, each take fewer than 20 times as many reductions at 100,000 characters as at 10,000. A call's label made from a prompt or a description, such as \"Delegated: ...\" or an ask's title, is one line of at most 120 characters, and a longer one ends in an ellipsis."
- id: ontic.web.threads.req.honest_connection
  priority: must
  statement: "/live's WebSocket negotiates permessage-deflate, and no page falls back to long polling: app.js sets no long-poll fallback, and the long-poll transport stays only for a tab loaded before this, until it reloads. A drop shorter than 2 seconds changes nothing on the page. Past 2 seconds the reconnect banner says the connection is lost (ontic.web.shell.req.reconnect_banner) and html carries data-offline, which app.css's `offline` variant reads until the socket is back: the work row steps aside, since the banner speaks for the turn, run clocks hide, live dots stop and lose their glow, and every shared control in #main that sends an event to the server dims and takes no tap: buttons (data-intent), icon buttons such as Stop and Session info, switches such as Run free, segmented choices and menu items such as the harness picker's picks (data-control). After five seconds or more hidden, returning to the page pings the existing connection. If the socket is already disconnected, Phoenix handles reconnecting. If the ping goes unanswered for two seconds, the hook retries the connection through the banner's Try now path. LiveView's page load for a dropped socket draws no topbar."
- id: ontic.web.threads.req.one_home_tick
  priority: must
  statement: "Home keeps one minute tick while it shows. Entering home starts the tick under a fresh token and leaving home cancels it, and a tick that carries any other token does nothing and schedules nothing, so after any number of round trips between / and a thread one tick a minute reloads home."
- id: ontic.web.threads.req.approval_object
  priority: must
  statement: "A workspace limit Ask on Home and in the thread shows the current count, requested total and limit. It offers Deny, Allow once, Allow for this session and Raise to N permanently. An ask hold renders in the asking agent's thread as one line, and in the workbench beside it (ontic.web.threads.req.workbench) as an approval object: the agent's icon, the tray \"Allow <words>\" (`Ontic.Holds.ask_words/1`: \"git push\", \"Slack post message\"), the lamp \"Your call\", the title \"<agent> wants to <description>\" only when the call carries a description, since the tray already names the call, the line \"<agent> asked at <HH:MM>.\" (\"Asked at <HH:MM>.\" under a title), a shell call's exact command in a Command well or any other call's input as rows with its exact JSON one tap away, and where it runs, and its controls drawn on the `--o-safe-*` scope. When `Gate.classify/2` allows the call, the controls are Deny, Allow once and Allow for this session; when it holds or denies the call, they are exactly Deny and Allow once. Harness permission controls never offer permanent approval. Allow once resolves that hold as allow by the owner, Allow for this session resolves it as allow and records the session allowance, and Deny resolves it as deny; the object folds to its receipt on every page open on the thread, and the toast has no Undo. A settled ask, including one settled because its session ended, shows its receipt and no decision control, and a decision sent for it afterwards changes nothing. A receipt names a shell call's command, or reads any other call's input as rows, never its JSON."
- id: ontic.web.threads.req.workbench
  priority: must
  statement: "Whatever waits for the owner in a thread, and what they answered there, is one line in it: `ObjectComponents.object_marker/1`, 52 px high and 58 px on the phone, waiting or answered, so an answer moves nothing. It keeps the DOM id, the state and the pill words its card had. A tap anywhere on it opens the card in the workbench (`OnticWeb.ThreadPanel`, `#thread-workbench`) beside the thread, a sheet on the phone, with the card's buttons in sight however long the card is. The workbench draws no card of its own: `object/1`, or `remote_object/1` on a linked thread, whose taps go to the page as from any other place, with the same Undo, and the card takes questions there as on Home (ontic.attention.card_chat). The line they press stays where it is as the workbench opens, as they answer and as it closes. A linked thread keeps its lines in the order they were asked, and where one goes once it is answered, the next one stays. With no item open it lists them under Needs you, what waits first and the oldest on top, and the widgets and shown files of the page under Interactive, the newest on top. A section with nothing in it is left out. An answered row stays in its place until Reset order or until the workbench opens again, what was answered before stands behind a button, and after an answer Next waiting leads on, never by itself. A page that comes back after a dropped line opens again what was open. The thread's header counts what waits, the pill above the composer opens what waits longest, and a link to an item that waits opens it. The workbench stays in the page while it is closed, off screen and inert, and so does each card opened in it, so typed words and picks are there when they come back. Where it stands is ontic.web.threads.req.workbench_place. With focus in it j and k go to the next and the previous item, ] and [ to the next and the previous one that waits, a digit to a choice without sending it, never on a call or a draft, a and d to Approve and Deny, and t to its place in the thread. Escape goes one step at a time: out of a field, whose words stay, back to the list, and then it closes, with focus back on the marker. No plain key pressed in it or on a marker reaches the page, so none stops the agent."
- id: ontic.web.threads.req.workbench_frames
  priority: must
  statement: "The frame of a widget that was opened in the workbench goes on running while something else is open there, while the workbench is closed and after a dropped line: it loads once and keeps what they did and typed in it. The frames stand in `#workbench-frames` (`OnticWeb.PartComponents.workbench_frames/1`, assets/js/kept_frames.js), first in the workbench so nothing moves it, and LiveView leaves alone what is in it. Each has a holder that never moves, laid over the place the workbench leaves for the open one. The others are parked off screen, hidden and inert: they draw nothing, and Tab and a screen reader do not reach them. At most four live, two on the phone. For one more the one shown longest ago goes, and one with typed words goes only when all have some. One that went starts from its beginning when it opens again. A widget of the other domain is taken away as the page turns, and another thread starts with none."
- id: ontic.web.threads.req.workbench_place
  priority: must
  statement: "The workbench is a panel with 12 px (sp-3) on each side at the right of the thread, 420 px wide (layout-panel), and a grip on its left edge sets 360 to 560 px, kept in the browser and there from the next page's first paint. The room beside the sidebar decides where it stands, not the window, since they drag the sidebar or hide it. Beside the text it stands on a track of its own while the text keeps 540 px (layout-text-min), and it gives way to 360 px first. A thread where something waits, or that shows a widget, keeps the track from its first paint, so opening and closing the workbench moves nothing. Any other thread keeps none, also one with shown files or a Lineage alone, and what comes while they read moves nothing: the track comes when they open the workbench, or for a card or a widget the thread the next time. With less room it floats over the thread, which stays as it is, between the header and the composer, which stay in reach. The Inspector and the Diff stand beside it while the text still keeps 540 px, and then the text wraps anew once. With less room they take the whole track and move nothing, and the workbench waits under them, inert, with its item, its words and its frames, until Return to Workbench at the top of the Inspector, the header's button or the Inspector's Close brings it back. Escape closes the Inspector first. A thread with no track keeps the Inspector as it was. The thread's commands have their grip in the gap at the workbench's right and come out over it, and on the track they are away while the Inspector is open. On the phone it is a sheet of 64 percent for the list and of 92 percent for an item, with All items and the back gesture leading to the list. `?workbench=all` (also decisions and artifacts) opens it on its list, on a linked thread too. All widths are CSS, so no script measures before the first paint. test/browser/phone/wave38_workbench_place.js holds the places at 1728, 1440, 1248 and 390 px."
- id: ontic.web.threads.req.lineage
  priority: must
  statement: "Under Needs you and Interactive the workbench's list has Lineage (`OnticWeb.ThreadLineage`): Spawned by with who started this thread, Running with what it started that works, waits on the owner, is stuck or waits for its start, Idle, Native subagents, and Show N completed, which is folded. A part with nothing in it is left out, and so is the section. It counts threads, workers, helpers and flows on every machine: `Ontic.Threads.Lineage.for_thread/2` reads who runs off the rows the sidebar draws, so it names nothing the sidebar would hide under the domain focus, and never the project's lead in place of the real starter. `Ontic.Threads.Lineage.record/2` adds what has no row there: what is over, the newest first and 20 at a time, a queued worker, a snoozed thread and a starter that was put away. A row says the name, the harness, the model and effort, a worker's tool as it runs, the machine's tag when it is another one, and how long the turn takes. A tap opens that thread on the same socket with its own workbench open, where Spawned by leads back; on the phone the workbench stays shut there, since it would cover the thread. A native subagent has no thread, so its row opens in place on its summary: the running ones and those of the newest turn. While the list shows, the section looks again every 5 seconds, redraws itself alone, and asks nobody else while it is closed. On a linked thread its machine answers `GET /peer/v1/operator/threads/:slug/lineage` with what is over there. A link that serves one domain gets no name, no parent and no count of the other one or of what a session of the other one started, and a machine on an older Ontic still shows what runs. Lineage alone reserves no room beside the text. The header's Workbench button stands in every thread, with a number only while something waits. On the phone and at half a screen, where the title needs the room, it stands there only then, and More has a row for it at every width."
- id: ontic.web.threads.req.answer_buttons
  priority: must
  statement: "The buttons under a card keep to the width of the card, whatever the width of the window: no button passes the card's edge, and a label with no room for it takes another line. In the workbench they stand one under the other over the whole width, with Dismiss last, as on the phone. In a wide thread or on Home they stand in one row while they fit. The night check \"no button passes the edge of its card in the workbench\" (test/browser/night/run.cjs) looks at this with a label of 63 characters at 1966, 1440, 1324, 1100 and 390 px, light and dark, here and in a linked thread."
- id: ontic.web.threads.req.turn_end_lines
  priority: must
  statement: "When a turn ends crashed, hung, host_restarted, quota or login_expired, the thread shows one system line or object naming the reason and the time, and one sentence saying what their next message does: \"Your next message resumes it on <harness>, <profile>.\" when the harness module's `resumable?` is true for that session, and \"Your next message starts a new session and passes it what the turn was doing.\" otherwise. When the hang timer stopped the turn and the session stayed live, the line reads \"<Harness> showed no activity for <N> minutes, so Ontic stopped the turn at <HH:MM>. Send a message to continue.\" When the turn ended with no text and no tool call (ontic.runtime.session.req.silent_turn), the line reads \"<Harness> ended the turn without an answer at <HH:MM>. Ontic does not know why. Send a message to continue.\", and a reload of the live session keeps it. A turn that failed (ontic.runtime.session.req.failed_turn_words) shows the harness's words under its answer (\"Codex ended the turn with an error: ...\"), once, and after a reload, on every page of the history and in a linked thread they stand in the same place. One from before Ontic kept the words reads only \"<Harness> ended the turn with an error at <HH:MM>.\" A quota line also names the reset time. A host restart that Recovery resumed by id reads \"Ontic restarted at <HH:MM> and resumed this session.\" and carries no next-message sentence. A login_expired end on a profile that has no login on this machine reads \"<Harness> is not signed in on this machine\" and says to sign in there or run the turn on another profile. When a deploy attempt receipt (`Ontic.Ops.ShipReceipt`, ontic.deploy.req.ship_receipt) covers a turn on a live or ended session, the thread shows that deploy receipt system line (verifying, verified, rolled back or rollback failed) once and suppresses the duplicate generic restart line; a send attempted while the session's logical key is held for deploy verification shows the calm refusal \"Ontic is verifying a deploy right now. Send again in a moment.\" Their next message then does what the line said. In a worker's thread the object carries no Ask Operator, since the worker's card above it offers Retry and Ask Operator. Retry there runs the worker again where it ran, or, after a used up quota or an expired login, on the pair Retry offers first. Times read on homebox's clock through `Ontic.Stamp.at/2`: \"at 09:13\" today, \"yesterday at 09:13\" or \"on Thu at 09:13\" otherwise (ontic.web.shell.req.stamps). The history places deploy receipts and unmatched restarts by time on exactly one loaded page before drawing day dividers. When a session resumes in an open thread, Show earlier recovers both known and newly discovered deploys before the open page in chronological order, even if the resumed transcript has no cursor. A historical receipt discovered on resume never follows a newer prompt or adds a backdated divider after it. A pending verification stays at the live end without a historical divider. A completed verification takes its own day divider when the date changes. A deploy inbox message stays visible unless its specific receipt exists."
- id: ontic.web.threads.req.retry_allowed_profiles
  priority: must
  statement: "The object of an agent a restart stopped offers Retry on its own login alone, while that login is on. The crash and quota objects in a thread list \"Run it again on\" with every enabled, signed-in profile: the project's defaults first, then by headroom with the most first, then the profile that ended, each as its harness name and its profile tag, tinted by its domain, over the percent of its quota left. A fold lists every profile that cannot run now, such as a signed-out one, with no control, grouped by reason, so each reason reads once after the profiles it covers. Retry on <profile> saves that profile as the thread's pick the way the composer's switch does, a project thread's picks through `Ontic.Threads.update/3` and a chat agent's definition as a new version through `Agents.update/4`, with the model the harness select maps the saved model to and the effort when that harness takes it. The picker, header ring, quota gauge and later sessions then read it. A session live on another profile ends as harness_switched, the thread's pages reload and draw the switch divider, and the thread's session starts on the saved pick with the handoff of the interrupted turn. Its toast has no Undo. The thread's Retry and Home's both go through `OnticWeb.ThreadLive.Thread.retry_on/4`, which runs one retry of a thread at a time and refuses one that finds a turn already running. A row's Retry (ontic.web.shell.req.row_triage) names the session it was drawn for, and is refused once the thread is no longer stuck on it or the owner settled it since. While the object offers Retry, the chief's mount starts no session, so no empty session comes between the interrupted turn and its retry. `OnticWeb.ThreadLive.Thread.retry/2` builds the list and the fold. Once Retry or a message starts a new session, the object settles: its next-message sentence names where the turn started again (\"Started again on Claude, personal at 04:42.\") and it offers no Retry."
- id: ontic.web.threads.req.harness_select
  priority: must
  statement: "The thread header shows the agent's icon and name and an Edit agent link to /agents/<slug>; a thread whose composer carries the quick switches (req.composer_switch) shows where it runs there and nowhere else on screen, and a worker's or helper's header keeps its harness pill. The title and the status line below it each stay on one line. On the phone the pill's harness name ends in an ellipsis where the line has no room for it, after at least three letters, and with less room the mark stands alone while a screen reader still has the name. On the desk, a local thread's status line spans the header below its controls. It keeps the agent, project and autonomy pill as space narrows. The folder gives way first. The guard shows the watch or routine count and, where space allows, the next run. The guard and autonomy pill keep their icons and accessible labels even when only the icons fit. On the phone, Inspector Context shows the guard and autonomy instead. In a linked thread, the project, harness, model and profile leave the header when its text has less than 28 rem. Session info holds the harness picker at every width, which offers every enabled, signed-in harness and profile pair, with its account. With no turn running, a pick saves a new agent version at once with no confirm, any live session ends as harness_switched, the toast reads \"Switched to <harness>. The next session starts there.\" with no Undo, and the next message starts a session on the new harness. While a turn runs, a pick saves at once and the turn goes on. #composer-switching reads \"Switches to <pick> after this turn.\" beside Stop now on every page open on the thread. When the turn ends, or Stop now stops it, the session ends as harness_switched and a message queued behind the turn starts the next session on the pick. Picking what the session runs takes the switch back. `OnticWeb.ThreadLive.Thread.pairs/1` lists the pairs the picker offers."
- id: ontic.web.threads.req.harness_marks
  priority: must
  statement: "Each harness reads apart at a glance by its mark and its color. `OnticWeb.Components.Marks.harness_sprite/1` emits the four monochrome brand logo symbols once in the root layout (Claude starburst, Codex OpenAI knot, Antigravity arch and Grok planetary slash on a 24 unit viewBox), and `OnticWeb.Components.Marks.harness_mark/1` renders a lightweight `<svg>` referencing the matching symbol via `<use href=\"#o-harness-<key>\">` filled in currentColor so list, card and stream pages stay within their HTML byte budgets; it wears its harness's color unless given `color={false}`, as on a lit ink fill, where it takes the canvas text around it. Each harness has one text color, `--color-harness-<key>` in app.css, read from its look token harness-<key>, which holds a light and a dark value, so it holds no literal color and follows a look change. The thread header's harness pill, Session info's Runs on line and the harness picker show the mark with the harness's name in its color. The picker takes the native select's place in Session info at every width: a button showing the pair (mark, name, and its profile with the domain's mark and tint where the pair has a profile label) opens a menu of every pair `OnticWeb.ThreadLive.Thread.pairs/1` lists, drawn the same way, with the current one checked. Enter or Space opens it, the arrows move, Enter picks, and Escape or a click outside closes it, focus going back to the button. It is a Surfaces.menu/1 (ontic.web.shell.req.sheets_and_menus), so its list stops at the room the viewport leaves and scrolls past it. A pick sends `pick_harness` with the \"harness:profile\" value, so the mid-turn confirm works as before, and at 375 px the menu fits the page with no sideways scroll."
- id: ontic.web.threads.req.permission_toggle
  priority: must
  statement: "No install locks the switch, and a switch to Codex keeps the thread's permission. A harness change the host cannot run saves nothing and explains the refusal. A chat thread's More menu carries the Run free switch (`#permission-switch`, the shared `switch/1` with its label in the hit area) on a desktop-width page, and Session info carries the same switch on the phone (`#permission-switch-phone`) with one line saying what the choice means; a worker's thread carries the same switch, here and from a linked machine, and also shows its permission as a pill. A pick on a worker is kept on that worker (`Ontic.Workers.set_permission/3`), applies to its live session at once and starts its later sessions, after a restart too; the Worker template stays as it is. The switch reads on for Run free and off for Ask me, from the live session's mode when one runs, gate-answered reading on, and else from the definition, so a session the floor narrowed to ask-me reads off. One tap saves a new version through `Ontic.Agents.update/5` with the owner as the actor, as the Definition page does, and applies the pick to the live session through `Ontic.Runtime.Session.set_permission/2` (ontic.runtime.floor.live_permission). With no live session the version still saves and a toast reads the line the thread would."
- id: ontic.web.threads.req.session_info_in_view
  priority: must
  statement: "Session info opens where the owner is, at any scroll position. More and the Context tab open Session info in the Inspector; on the phone More's Session info opens it as a sheet over the composer. Another machine's thread opens it from the header's #thread-info too, on the desk alone. The Inspector toggle, Close or Escape closes it. Only an open Inspector or Diff drawer reserves a desktop column, the same one for both. Closing it restores the full thread width. Clicking outside closes an overlay below 1120 px. The desktop pane stays open while the owner works in the thread. It leads with About, the thread's description, when it has one (#session-info-description, ontic.house.req.descriptions_shown), and keeps Runs on with the effort level, the machine and the folder (req.thread_place), the bound worktree badge (#session-info-worktree) when the thread is bound to a worktree, the session's state with Open session, the harness picker and End session. The thread header mounts OnticWeb.DiffDrawer only when OnticWeb.DiffDrawer.available?/1 is true, keeping zero assign or DOM overhead when no diff drawer is available. The shell renders the header sheets and their scrims in #page-overlays outside #main and #thread-top, so opening or closing it moves no entry and changes no scroll position. It opens in OnticWeb.Components.Surfaces.sheet/1, whose shared .Overlay hook moves focus in on open and back to the trigger on close (ontic.web.shell.req.sheets_and_menus). On the desk the panel takes the layout-drawer width (`Surfaces.sheet/1` with `width={:panel}`) and lays Runs on out as `runs_on` tags, so no row runs past its box at 1440 px."
- id: ontic.web.threads.req.pm_workspace
  priority: must
  statement: "In a project's canonical PM chat, the owner can say hold the deploy or resume the deploy even during a busy background turn, without topic-split or decision-reader pilot chrome (`#pm-workspace`, `#pm-topic`, `#pm-action`). The composer confirms the recorded deploy hold or lift after persistence and refreshes the trust ledger. For Ontic it reads the local attempt to distinguish a pending check, a held deploy, an owner shell override that leaves the next deploy on hold, a switch underway and a verified deploy; other projects do not stop Ontic updates. Plain text owner instructions (`Ontic.Workers.OwnerInstruction`) on the canonical PM chat apply cleanly while questions, multiline text and unmatched messages pass through to chat. Inline `:decision_ask` and `:routine_proposal` holds in threads render their own cards (`ObjectComponents.decision_ask_object/1` and `ObjectComponents.routine_proposal_object/1`) with decision choice buttons or cadence and Approve routine plus Dismiss, never falling back to the generic tool hold copy. A proposed command draws `CommandComponents.command_proposal/1` there and in the Ledger, with the whole script and Dismiss, Approve, and Approve and run now, whose `approve_hold` carries `run=now`. An approval that fails says why. Answering or dismissing updates the inline card to its settled receipt immediately."
- id: ontic.web.threads.req.deep_links
  priority: must
  statement: "`?item=<id>` on / or /chat/:slug opens the page at that item. On / an item among the rows Waiting on you draws now is pinned nowhere: its row opens in its own place and scrolls into view, as a tap on it does (`OnticWeb.ThreadLive.Home.open_hold/3`), so the item shows once. An item past those rows, a settled one and a missing one stay pinned there. A page on / that is back after a lost connection moves to no row and pins no settled item. A thread opens at the item in its own place among the messages: what led to it stands above and scrolls up as in any thread, and what came after stands below. When its place is not on the loaded page, one load brings the turns around it, as for `?turn=`. An item whose call stands in no message, one of an earlier session and one that matches nothing stand after the newest message, never above older ones. The shared Reveal hook (`#thread-item-reveal`, or the one in `#pinned-item`) brings the object between the sticky header and the composer, focuses it and flashes it once. The landing keeps the last seen place the thread had (req.last_seen_spot) until the reader comes to the end, and a page that is back after a lost connection moves to no item. On a linked thread, at `/instances/<machine>/chat/<slug>?item=`, the waiting items stand after the newest message, and the page opens at the one named. That machine sends no settled items, so any other id reads \"This was answered already, or it is gone.\" there. A settled item renders as its receipt with no decision controls. An id that matches no item reads \"No item matches this link.\", and on / the Waiting on you index still renders. Neither case raises or redirects. `OnticWeb.ObjectComponents.receipt_text/1` gives a settled hold's receipt line."
- id: ontic.web.threads.req.thread_lists
  priority: must
  statement: "The rail's thread rows (Needs you and Recent) and /threads list only threads of agents of kind chat and of workers. No worker_template or system agent, and no extractor or eval session, gets a thread row. Each row is `#thread-row-<slug>` and links to its thread: inside a thread the rail's rows and `#nav-home` patch, and on any other page they navigate. With no thread, /threads reads \"No threads yet.\" On a desktop-width page /threads patches to /. The browser marks a local or peer row Draft when its saved draft has nonblank text, except on the current thread. Peer rows use the remote composer's peer-prefixed key so matching local and remote slugs keep separate drafts. The mark survives live updates and sends no draft text to the server. /threads and the rail draw the same conversation list (`OnticWeb.RailList.list/2`, ontic.web.shell.req.rail_days). The connected page reuses the shell thread list when it is already available and Home's row omits its waiting subtitle before the page connects. Ontic.Agents.Presence.threads/1 gives every chat agent's thread its last_active_at (its newest chat session's last turn, else that session's start, else the agent's, ontic.web.shell.req.unread_dot) and whether the agent leads a repo project (repo_project?) or a project pinned to the rail (rail_pinned?), read in one query on projects. Ontic.Agents.Presence.fold/2 keeps every row but the off project managers of unpinned repo projects with no pin of their own and no live helper beyond the 5 most recently active, and keeps the open thread's row. The rail and /threads hold those back behind Show more with the rest (ontic.web.shell.req.rail_days). Presence.fold/2 returns the folded rows newest first, by slug on a tie. Home's Your agents applies it too and, when it folds any, shows `#your-agents-all`, \"All agents\", linking to /agents."
- id: ontic.web.threads.req.row_dots
  priority: must
  statement: "On /threads a thread's row, one of another machine too, ends in three dots (#<row id>-menu, `Surfaces.row_menu_button/1`) that open the row's menu, the one the sidebar opens with a right click (`OnticWeb.RailMenu`), with the same acts and the same Undo. A linked row that offers nothing says why in it (ontic.web.shell.req.linked_rows). The menu has no Stop, which stands in the opened thread. A tap opens it. A long press does not (`data-tap-only`). A row that shows Dismiss, Retry, Bring back or Wake has no dots, since three finger targets leave its title no room. Select mode takes the dots away until it ends. The sidebar draws none."
- id: ontic.web.threads.req.phone_nav
  priority: must
  statement: "Inside a thread the page renders no tab bar. The header's back link, `#thread-back`, reads \"Threads\", links to /threads, carries the waiting count as an orange badge (`#thread-back-count`) and names it in its aria-label (\"Threads, 3 waiting on you\"), and it is the one way back there: the composer row carries no second Threads button and nothing stands beside the card, so the card keeps its width. On the phone no page has a history row (ontic.web.shell.req.navigation_history), and the header is one opaque 52 px row that keeps its height when the keyboard opens: `#thread-back` goes to /threads with no history stepping, the guard line (#thread-guard) and the autonomy pill (#thread-autonomy-pill) read in Inspector Context instead (#context-thread-status), and the header holds at most Activity, Ledger and More after the name, so Search (#thread-more-search) and the usage ring sit in More. Home's header ends with Search instead (ontic.web.shell.req.palette). The composer's dock is opaque canvas with a short fade above it, so nothing scrolls under it half hidden, and its ask pill stands in the dock's own flow above the card, so the pill never covers an entry. Outside threads, on Home too, the tab bar's `#tab-threads` renders, and /threads lights it. `Nav.active/3` maps `ThreadLive :home` to `:home`, `:show` to `{:thread, slug}`, which lights that rail row and not Home, and `ThreadsLive` to `:threads`."
- id: ontic.web.threads.req.sessions_list
  priority: must
  statement: "/sessions lists session records newest first by start time, as a table on a desktop-width page and as cards on a phone-width page. Each row is `#session-row-<id>`, links to /sessions/<id>, and has a \"Why it ended\" column naming the end reason, or that the session is still live. A row draws its agent's mark, and a worker session's row its worker's stored pick (ontic.web.shell.req.worker_pick) and its ticket's title with the ref muted after, truncating long worker refs cleanly inside the Agent column so they never overlap Runs on, so a worker wears one mark and one name on /sessions and in its thread; a worker session with no workers row reads its ref and draws the template tile. Filters for agent, harness, end reason and kind narrow the list and live in the URL. A helper session lists by default, named by its screened title or, when absent, its model and effort with \"Helper of <parent agent>\" under it and the parent agent's mark; the default Kind, Threads, lists chat, worker and helper sessions, and Helpers picks helpers alone. Extractor and eval sessions are hidden by default and show only when the kind filter selects them. When the default hides every session the other filters match, such as the Backfill extractor's, the empty state counts the hidden ones per kind (`OnticWeb.SessionsLive.hidden/1`) and links to the same filters with Kind on them. With no records the page reads \"No sessions yet.\" `OnticWeb.SessionsLive.records/1` reads the first 40 rows for the URL's filters. Show 40 more appends the next page when older matches exist, including records without a start time. Changing a filter starts again at the first page."
- id: ontic.web.threads.req.session_reader
  priority: must
  statement: "/sessions/<id> shows the session record (agent, harness, why it ended with the recovery line \"Handed off\" or \"Resumed\" where one applies, usage, the agent version with a link to it, model, effort (Default when the session named none), profile with its domain, started, ended and started by) and the conversation and tool calls from the harness's own storage, for Claude, Codex, Antigravity and Grok. The first page shows the newest 25 turns. Show earlier above the conversation adds the previous 25 turns in order and keeps the reader's place. Started by still identifies who sent the first prompt when it is outside the page. The reader fetches a context block over 2 KiB when the owner opens it. Opening a stored call reads its details without reloading the conversation and shows up to 64 KiB of raw output. Session details omit the storage pointer. Below the desk breakpoint turns use the full reader width without the turn-number gutter. It displays Ontic sender headers as names and marks above the prompt body and omits the repeated sender label on a helper answer. The reader of an ended chat session offers Resume when the harness module's `resumable?` is true and the agent has no live chat session, running or left idle in the record by Recovery: Resume calls `start_session/2` with the session row as `:resume`, which resumes that harness session by id in a new session row on the agent's current definition version whatever the end reason, and opens the agent's thread. A Resume tapped after the agent went live reads \"This agent has a live session now. Open its thread to go on.\", and one tapped after the harness lost the session reads \"<Harness> no longer has this session, so it can't resume. Message the agent in its thread to start a fresh one.\"; neither starts a session, and `OnticWeb.SessionLive.resume/1` answers `{:error, :live}` and `{:error, :gone}` for them, a session running in the Registry included. The record's status row reads Status while the session is live and Why it ended once it ends, and the page follows the session's status, so the status, the usage and the way on move as turns finish. An ended helper's page offers Resume too, which reopens the helper in its own row (ontic.helpers.first_class) and opens its thread. A helper's record names its parent agent under Started by; its first prompt, the brief, reads as a message from the parent agent with the parent's mark, in the body face, never as preformatted text; and its conversation ends with \"Helper of <parent agent>. Its answer goes to that thread.\" with Open thread to the parent's thread (`#helper-of`). The facts a run wrote show under it as chips that read \"{subject}: {value}\", as in the thread. Opening the page starts no session or harness process and writes nothing to the database; only Resume and a message sent from its composer do (ontic.web.threads.req.continue_session). The record's Agent row and each reply draw the agent's mark, a worker session its worker's stored pick, and the template tile for a worker with no pick, its agent gone or not. The page head, the record's Agent row and each reply name a worker session by its ticket's title, the head and the record with the ref muted after, as its thread does, and the record's Agent row links a worker session to its thread, not the Worker template's page. A peer turn shows the sender's name and mark, including a command whose sender was recorded in the inbox. It reads \"Unknown agent\" if the sender cannot be resolved. Ontic uses the same mark here and in the thread. Prompt prose uses the body face and commands use monospace."
- id: ontic.web.threads.req.continue_session
  priority: must
  statement: "/sessions/<id> ends with the thread's composer, docked at the bottom as on a thread and above the phone's tab bar with no strip between them where scrolled text shows, for every session the owner can continue, with no read-only note anywhere on the page. Its placeholder names the agent the message goes to (\"Ask Triage PM\", \"Ask the chief of staff\"), and its draft is the agent's thread's draft. On a live chat session a send goes through `start_session/2`, so it starts no new session. On an ended chat session that `OnticWeb.SessionLive.resume/1` can resume, a send resumes it by id in a new session row. Either way the page then opens the thread and hands it the draft (`composer:handoff`), and the thread's composer sends it once on load, within a minute, as its own send through `send_message/3`: the message becomes the session's next turn, the resumed session's first, and their bubble shows at the thread's end on the page they land on and on every other page open on the thread. A send that finds the agent live or the session gone starts nothing and the line below takes the composer's place. Every other session shows one line in the composer's place saying why, with the nearest way on: \"<Agent> has a live session now.\" with Open thread for an ended chat session whose agent has another live chat session; \"<Harness> can't resume this session.\" with New chat for one the harness can no longer resume; \"This worker takes messages in its thread.\" with Open thread for a worker session, live or ended, since its thread picks an ended one up again; and \"A backfill ran this session, so it takes no messages.\" or \"An eval ran this session, so it takes no messages.\" with New chat, or Open thread while the agent is live, for an extractor or eval session of a chat agent; and for a helper its harness can no longer resume, \"<Harness> can't resume this helper.\" with Open thread to the parent's thread. A helper's page has the composer too, its placeholder the helper's label (\"Ask Gemini 4 Neon xhigh\") and its draft the helper's own thread's: on a live helper a send goes through `start_session/2` with the row as `:resume`, which starts nothing for a running helper, and on an ended helper `OnticWeb.SessionLive.resume/1` can resume, a send reopens it in its own row (ontic.helpers.first_class); either way the page then opens the helper's thread at /chat/<id> and hands it the draft. Its page head offers Open thread to that thread, and Resume where a message resumes it. The page head offers the same way on: Resume where a message resumes the session, Open thread or New chat where the composer or the line leads to the thread."
- id: ontic.web.threads.req.turn_anchors
  priority: must
  statement: "Each turn in the reader carries the DOM id `t-<seq>`, where seq is the turn's number in the session, the number a `harness_turn` source's locator stores. Open on a `harness_turn` source links to /sessions/<id>#t-<seq>, and following that link scrolls the turn into view and highlights it on a direct load or in-app navigation. If the turn is outside the current window, the reader loads a page of 25 turns around it. Show earlier sits above the turns when there are older turns. Show more sits below the turns when there are newer turns to read after the jump. A session that resumed another by id numbers only its own turns: the turns its file holds from the sessions it resumed are left out, and the reader links to the session it resumed. A session that a later one resumed by id shows only its own turns, as many as its turn records count, and links to the session that went on. The notice Claude writes after an interrupt and a compaction summary are not turns."
- id: ontic.web.threads.req.gone_from_storage
  priority: must
  statement: "When `history/1` returns `{:error, :gone}`, the reader reads \"<Harness> no longer has this conversation.\", names the path the pointer named, and still shows the full record, and the `sessions` row is unchanged. Any other read error keeps the record on the page with one line saying the read failed."
- id: ontic.web.threads.req.pages_copy_nothing
  priority: must
  statement: "Rendering a thread, streaming a turn into it, reattaching to it or reading a session in the reader writes no conversation text to the database. Once a turn has ended, no table holds a value containing its prompt text, reply text, thinking, or a tool call's input or output, and the composer's draft is never stored there."
- id: ontic.web.threads.req.discoverable
  priority: must
  statement: "`OnticWeb.Nav` registers Threads as a phone tab at /threads, /chat/:slug under Home through `#thread-row-<slug>`, the Sessions place at /sessions (in the rail, and in More on the phone), and /sessions/:id under Sessions through `#session-row-<id>`. The nav test finds `#thread-row-triage-pm` on /, a `#session-row-` link on /sessions, `#composer-threads` inside a thread and `#tab-threads` outside one. The reader's crumb reads \"Sessions / The <harness> session started <time>\", its start through `Ontic.Stamp.stamp/2`: the clock alone today, \"Thu 06:41\" this week."
- id: ontic.web.threads.req.thread_cost
  priority: must
  statement: "`OnticWeb.Telemetry.thread_cost/0` names what a thread page costs, and LiveDashboard shows it in dev: LiveView's handle_params and render spans by view, so opening a thread reads apart from drawing it; the bytes and time of every `OnticWeb.Markdown.parts/2` call, from its span `[:ontic, :markdown, :parts]`, whose stop event measures `bytes`; and each entry the thread's stream inserts, counted by type on `[:ontic, :thread, :insert]`. The render budget test reads those metrics and holds a thread to ceilings in counts and bytes, never wall time: opening 20 stored turns and streaming a 30-delta reply each have a ceiling per entry type inserted, on markdown calls and bytes, and on renders, and an entry type with no ceiling may not be inserted. A change that makes a thread cheaper lowers the ceilings it cuts, and none rises."
- id: ontic.web.threads.req.paced_page
  priority: must
  statement: "An agent's text reaches the thread in the paced chunks the session stamps (ontic.runtime.session.req.paced_text). ThreadLive keeps the ids of the messages that got a live text delta while the page shows the thread, and `message_text` marks each of them `data-streaming` from its first live release through its end; a message the page read from storage or a reattach carries no mark until a live release reaches it. In a marked message each new top-level block and each new list item fades in once, opacity only, over the `dur-block-in` look token (600 ms), and only with reduced motion off; a block already shown keeps its node and never fades again, since the message's article and head line carry ids and each release patches them in place. When the session takes their message (`composer:sent`), the `.ThreadScroll` hook scrolls cleanly to the newest entry at the bottom of the viewport and stays in follow mode (`end`), keeping the preceding conversation visible above their bubble and keeping `#thread-end` at 0 px (never pinning their bubble under the header or inflating blank space below it). Once a scroll of their own has stopped following, `thread:follow` leaves them where they are, and following waits for their own scroll back to the end. Claude, Codex and ACP stamp no turn_started on a prompted turn, so a turn_done, a turn_failed, an idle session, the page's move into a running turn and leaving the session each re-arm the push as a turn_started does, and an event the page already showed never sends it. A message's fact refs are read from each new chunk alone, and its blank check stops once it shows text. A live chat, worker or helper, including a council member, shows one initially folded thought disclosure per turn with preview text. It replays from the running ring, renders as plain text and stays separate from reply and evidence."
- id: ontic.web.threads.req.reply_blocks
  priority: must
  statement: "A paced reply stays one stream item from its first release through message_done. A Markdown render cut is a blank line that closes every open block. A list item after a blank line can continue its list. Text with carriage returns, or a link definition or HTML block opener outside a fence, renders as one block. A definition inside a list item or quote can also change earlier links. Brackets in ordinary prose, inline code and code fences leave earlier blocks in place. The thread parses a finished block once and patches the tail without sending finished blocks again. Each render block has id <msg>-b<n>, with the tail using its eventual block id. The wrapper takes no space and its children fade on insertion. When text arrives before a tool or object, the text already has its place in the stream. Later text follows in arrival order and the finished turn's evidence row lands under the last message."
- id: ontic.web.threads.req.live_reply
  priority: must
  statement: "A piece of the reply an agent is writing changes that reply and nothing else of the page, here and in a linked thread. Its row comes with the first piece and is drawn again when the reply ends. Between them, a piece that changes no more than the text goes to the component in the row (`OnticWeb.LiveReply`), so the browser leaves the rest of the page alone. Each drawing carries a rising number, and the component keeps the newest, so a finished reply stands also when it overtakes its last pieces. When a row leaves the page, the next piece brings one. In no frame does the reply get shorter, does a block that stands fade, or does the row change its node, also as it ends and gets its Copy, and a long block of code that somebody opened stays open."
- id: ontic.web.threads.req.follow_on_intent
  priority: must
  statement: "The return button stands in the composer's row (`#dock-band`), so it covers no message and no waiting action. The thread's bottom padding is as high as the fade above the dock, so at its end the last line reads whole. The composer keeps the row for a waiting question (ontic.web.shell.req.question_line), so nothing they read moves as one comes or goes. With no new message its show and hide thresholds sit 24 px apart around one viewport (req.last_seen_spot has the count). As it comes and goes the rows they read stay where they are. The thread follows its newest entry until the owner takes the page themselves, and from then on nothing moves them. Only a move of their own stops following (the `.ThreadScroll` hook): a wheel turned up, vertical and without Shift; a single finger dragging down past 4 px, never a pinch; a mouse or pen press on the scrollbar strip (its width, 16 px at least, since an overlay scrollbar takes none and draws over the thread), whatever it lands on but a control or a field; PageUp, Home, ArrowUp or Shift+Space outside a field; a selection in the thread; a click that opens or closes a fold or a Show all; a chart's Chart and Table switch; a press on a card that waits for an answer, or a field of it that takes the focus; the window event `ontic:interaction` with `on: true`, which also keeps following off until its reason says `on: false`; or a reveal, from the shared Reveal hook or the ask pill, which also keeps following off for 1.5 s. After a press on a card the next one that waits for an answer stays where it is, however much lower the answered one gets, and with none in view the row under the header does. A card they fold holds itself. What comes in below shows the return button at once. A composer that grows or gets lower moves no text once they stopped following. Where the thread is too short to hold the place, blank space under its last row (`#thread-end`) or over its first one (`#thread-space`) makes up for it. New text uses it up, and the way to the end or opening the thread again takes it away. Text that wraps anew keeps the paragraph under the header in place. A scroll up of any size stops it, so a short reread never snaps back. While they scroll down, a dock that gets lower moves nothing. Following comes back only when they move down, by wheel, touch, key or the scrollbar, to within 8 px of the end. While they follow, one ResizeObserver on each block of `#thread-body` but `#thread-end`, on `#composer-dock` and on `#main` keeps the end in view before paint, and no observer watches every change inside the thread: a reply's growth glides to the end unless reduced motion is on, and a growing composer, the keyboard or a window change jumps there, so the dock never covers the newest entry. A tap on the ask pill hands the waiting object to the one Reveal hook (`#ask-reveal` in the composer, Surfaces.reveal/1), which sends `ontic:reveal` before it scrolls, brings the object into the band between the header and the dock (its top first when it is taller), focuses it, and flashes it once the scroll arrives; the pill scrolls and flashes nothing itself. A thread they come back to in the same tab opens at the row they were reading. One they were following opens at the first message they have not seen (req.last_seen_spot), or at its end when nothing is new, as one they open for the first time does. A move to another thread drops any hold a reveal left; a scroll put off to the next frame carries its thread and does nothing once the page has moved on. `composer:sent` scrolls to the end and resumes following whatever they did before (req.paced_page). The hook reports to the server from `#push-aside` (assets/js/push_aside.js) and never from `#thread-body`, since LiveView locks the element that pushes and the rows in it get lost or stand empty until the answer."
- id: ontic.web.threads.req.last_seen_spot
  priority: must
  statement: "A thread they come back to opens where they stopped, and says how much came since. The `.ThreadScroll` hook stores the newest row they have had in view and the four before it, in sessionStorage, and for a linked thread in localStorage, since the machine they read on keeps no visit to it. It writes a second after the last scroll, and at once when they leave or hide the page or leave the thread, each time only what differs from what is stored. While they follow the end it writes once, and the newest rows when they leave. A hidden tab writes nothing more, so the place of the tab they look at stays. The server's New since marker (`#entry-new`) and `data-last-visit`, the visit the page's history load already reads, know of their other devices. The later of the two places counts, but a place they had scrolled up to is this browser's own. When messages came after it and the end of the thread would hide the first of them, that row lands 30 percent down the page under New since, or under New messages where the server drew no marker. When every new message fits on the screen, or none is new, the thread opens at its end. A reconnect is no visit and keeps following. While they are above the end, `#return-live` counts the messages below the newest row they have had in view, their own, deliveries, replies and helper outcomes: \"1 new message\" or \"30 new messages\" beside the arrow. The count grows as messages arrive, falls as they scroll down and does not grow back when they scroll up. With none new it is the arrow alone. A tap goes to the end, follows again and clears the count, and so does scrolling down to the end. The divider goes once it is out of sight. When the row to come back to is older than the page, since a page opens with fewer turns once the visit is stamped and a linked one with its newest 50 rows, the hook loads up to five older pages for it, for at most 3 s. When it is further up still, every loaded message counts as new, the thread opens at the first of them, and what is stored of the place stays until they move, so opening it again clears nothing. While the page holds an older part of the thread (`data-has-newer`) nothing counts as new, and neither does what Show newer brings, but for what stands under the New since marker. The page runs no query for any of this."
- id: ontic.web.threads.req.last_sent_jump
  priority: must
  statement: "`#jump-last-sent`, Last turn with an up arrow, has its fixed place in the thread's header, right before Activity, on local and linked threads, with their messages in view or not. On the phone, and in a header narrower than 42rem, it is the arrow alone, still named Last turn. A narrow desk header stays one row high and keeps the title readable: the buttons lose their words first, then on a linked thread Session info leaves at 36rem, which More and the right edge keep and which then opens under More, then Diff at 24rem, and on a thread of this machine Open preview and Rename with it, which More keeps, then the tags of the second line go. Last turn always stays. A tap brings the message under the header through `#rail-reveal`, which flashes its bubble. For a message the page does not hold, the hook loads the older pages between, one at a time and at most 12 in 20 s, so it never lands on another message. A wheel, touch or key stops it. When there is none, when it is further up than that, or when the page shows an older part of the thread (`data-has-newer`, also after a newer page failed to load), a toast says so and nothing scrolls. A helper's brief is not theirs. Last turn in the palette and in `#turn-index` does the same. On the phone it is 44 px tall. The composer's row (`#dock-band`) holds another agent's question with its Answer and Later (ontic.web.shell.req.question_line), the ask pill, which takes a line of its own over a question, and `#return-live` at its end. In a row narrower than 42rem that button takes a line of its own beside a question, and the ask pill takes one too while the button shows, so neither the pill's words nor its 44 px target shrink. A thread with messages keeps the row free, so no line moves as they come and go."
- id: ontic.web.threads.req.typing_off_layout
  priority: must
  statement: "Typing in the composer reads no layout. The field grows with its text from a hidden twin: on each input the `.Composer` hook writes the text into `#composer-grow`'s `data-value`, and app.css's `.o-grow` draws it after the field in the same grid cell, so the row takes the text's height up to 60 spacing units and past that the field scrolls. The hook never reads a size, and no inline height is set. A paste that ends the text scrolls the field to its end, since Safari leaves the caret below the field's edge. The `.AskPill` hook returns before it measures anything while nothing waits on the owner."
- id: ontic.web.threads.req.helper_lines
  priority: must
  statement: "In a parent's thread a `helpers.ask` call, listed in its turn's evidence drawer once the turn ends (ontic.web.threads.req.evidence_fold), reads \"Asked <label> · <harness> · <model> · <effort>\" (\"Asked Gemini 4 Neon xhigh · Antigravity · gemini-4-neon · xhigh\") and opens the helper's own thread at /chat/<id> as a patch on the same socket, from the moment the call returns, after a reattach in the middle of the asking turn and after a reload; each call links the helper its own output or result names, never one matched by position, and a call that started none (denied, failed or stopped) still reads Asked with its own detail link; any other call keeps its own detail link, whatever link its output carries. While a helper the thread's session asked for owes its answer, the thread reads Working and its work row reads \"Waiting on <label>\" with the helper's running time, `#waiting-<id>`, opening the helper's thread, and it leaves when the helper answers or ends. When it does, the thread shows a line, ahead of the parent's reply to it, \"<label> answered.\" or \"<label> ended without an answer: <why>.\", with Open its thread; after a reload the message the parent took reads as that line, never as the owner's bubble. A live helper's holds show in the parent's thread, named \"<label> (helper of <parent agent>)\" through `Ontic.Attention`. Only a prompt delivered through helpers.answer can become an answer row. The waiting row and the helper's line each draw the helper's `<.harness_mark>`. A `helpers.council` call reads \"Asked a council on <topic> · <n> agents\"; while its members run, each waits in the work row as a lone helper does until the page draws the council's card (req.council_card), whose rows then carry them, and each seat that settles nudges the page (`{:council, id}` on the thread's topic) so its wait leaves and its card draws again. The council's one message reads as one line, \"Council on <topic>: <n> of <m> answered.\", never as a bubble; its answers stay in the message the parent took. A thread that has ended reads its helpers across its session chain (`OnticWeb.ThreadLive.Thread.helpers/2`) only when its window holds a helpers.ask or helpers.council call, so its asks keep their links and an ordinary thread spends no query on them. A peer's bubble opens a thread on the same socket only for a helper (patch to /chat/<id>); any other sender opens its session record."
- id: ontic.web.threads.req.swarm_card
  priority: must
  statement: "A finished `swarm.start` call stands its swarm's card in #entries right where the call ran, as one `:swarm` entry (`swarm-<swarm id>`), live and after a reload, in the thread that coordinates it. `OnticWeb.SwarmComponents.card/1` draws it in the council card's frame: \"Swarm on <goal>\" with the most urgent member's presence word, or Finished or Stopped once it ended, then the five most urgent members, each with its program's mark, its @handle, its ticket's title and its presence, opening its thread, then \"<n> more\", which lists the rest in place, and the newest post with its author. The Inspector's Activity has a Swarm section (#inspector-swarm) above the workers with the goal and how many members work, wait, are stuck, idle or off, also when the card is out of sight. Both read again after `{:swarm_changed, id}` and when a worker of the thread changes, and an unfolded card stays so. A member on a linked machine (ontic.swarms.linked) has that machine's tag, opens its thread there and shows the state from that machine's last list, off while it is out of reach and No state when that machine only connects to this one. The page reads it again after `:fleet_refreshed`, and nothing goes over the network. A thread without a swarm draws nothing. While a swarm's board or a council's room fills the page, Inspector is not drawn, and it is there again when that closes."
- id: ontic.web.threads.req.swarm_board
  priority: must
  statement: "The title of a swarm's card and Open board in Activity patch to ?swarm=<swarm id> on the page of the thread that coordinates it, which opens the board (#swarm-room, `OnticWeb.SwarmComponents.board/1`) in the Council Room's sheet. A swarm of another thread opens nothing. &part=members and &part=artifacts are its other two pages. Board lists the last 50 posts, the newest last and in view, with Earlier posts above: who wrote it, whom it names, its time and its text as Markdown. A diff fence with a file's header shows as that changed file with its lines. The pictures a post holds stand under its text and open large, and each changed file it holds is a row that opens on a click with the lines of the member's branch as it is now (`Ontic.Swarms.change_lines/3`), or with one sentence that says why they do not show. A line of Ontic, such as the round limit, reads as a system line. Members lists them by presence, each opening its thread, with Peek. Artifacts reads what the members' branches changed, whose files open the same way, the pictures their last 500 posts show, each once, and the pictures they made with `media.generate_image` once it opens (`Ontic.Swarms.changes/1`, `Ontic.Artifacts.list/1`). A member whose linked machine does not answer has one line there that names both, and then the page does not say that nobody changed a file. A member whose changes cannot be read, or take longer than 10 seconds, has a failure of its own with Retry and Ask Operator, and the others stay. While the swarm runs, the owner writes a post in the field below. `@` offers the members, and only a name picked there or typed out goes to `Ontic.Swarms.post/4` as a handle: the server never reads names from the text, and pasted text names nobody. A refusal or a note stands above the field, and after a refusal the text stays in it. A picture of a member on a linked machine opens through that machine, and Peek is only for members here. When the board is on another machine (`home`), the page says so, offers the coordinator's thread there when it has one, and lists the members, with no posts, field or other pages. Stop swarm stands at the foot of a running board on its own machine. It asks once in place, says how many members end work and what stays, then stops the swarm (`Ontic.Swarms.stop/2`). Once the swarm is finished or stopped, Delete board stands there instead. It asks once in place and names what goes and what stays, then deletes (`Ontic.Swarms.delete/2`) and closes the board. The card and the line in Activity go with it, also on another page that is open."
- id: ontic.web.threads.req.council_card
  priority: must
  statement: "A finished `helpers.council` call stands its council's card in #entries right where the call ran, as one `:council` entry (`council-<council id>`, `OnticWeb.ThreadLive.Entries`), live as soon as the call finishes (the council's id read from the call's output in the session's call cache) and after a reload (from the stored call's output), so it stays in view while the parent's turn runs and the work row's waits hide. `OnticWeb.ThreadComponents.council/1` draws it with `data-entry=\"council\"`: an object frame (layout-object wide, a line border, raised, an estimated intrinsic height for content visibility), its head \"Council on <topic>\" clamped to two lines with one text lamp after it that drops under it below 760 px, the most urgent running member's presence word while any runs (`Ontic.Agents.Presence.word/1`) and \"<n> of <m> answered\" once all have settled, then one row per member in seat order: its `<.harness_mark>`, its role in ink and its label muted after it (its label alone with no role), and how it stands, the live dot and the client clock's running time while it works (a live text lamp), the turn lamp with \"Waiting on you\" while one of its holds waits on the owner, a check once it answered, and for a seat that ended without an answer the reason in stuck-ink with Ask Operator under the row (`Controls.failure/1`), unless the owner ended it, which reads as a quiet line; the reason is one plain sentence (\"It crashed before it answered.\", \"You stopped it before it answered.\"). The row's own role and label rules never recolor a lamp in it, so a held seat's Waiting on you keeps turn-ink. Each row is a patch to ?council=<council id>&member=<member id>, ending in a chevron, 44 px tall on the phone, and the open member's row carries aria-current and the 2 px ink bar (`Controls.current_bar/1`). The card holds no prose and parses no Markdown, and while it shows, its members leave the work row's waits; while any of them runs the thread still reads Working, after the parent's turn ends too, and the nudge of the last seat to settle lets it go idle. A page that never shows a council carries no council assign."
- id: ontic.web.threads.req.council_reader
  priority: must
  statement: "The card title and grouped rail link open ?council=<council id> in the parent thread. The Council Room shows only that thread’s helper seats in their parent session’s domain, in seat order. Two or three desktop panes or one swipeable phone pane show the harness, model, effort, live calls, thinking or draft and each final answer or end reason independently. A member switch and desktop Focus and Compare keep each member’s place through streamed patches. Each pane shows the last ten live calls and counts earlier steps. It queues at most 256 events during replay and flags missing activity if replay fails or cannot cover dropped events. Project threads receive settlement on their own topic. Status updates refresh open seats. Settlement and closing release member subscriptions. ?council=<council id>&member=<member id> opens that member's answer in #council-drawer (`OnticWeb.ThreadComponents.council_drawer/1` on `<.sheet desk={:drawer}>`): over the page from the right on the desk and a sheet at the 64 percent detent on the phone, outside #thread-body, so no thread line moves. Its head reads \"Council on <topic>\" with Close, a `<.segmented>` switch over its 2 to 20 members by role or label, in a one-column head where the switch wraps and scrolls separately from the answer when its labels do not fit, so Close stays on the sheet at 320 px, and where the open member runs once, through `<.runs_on variant={:tags}>` with its effort when it has one. Its body reads only the open member's last assistant message with text from its harness's storage, outside the page process, and parses it once through `OnticWeb.Markdown.parts/2` when it comes; the page keeps each answer it read until it moves to another thread, so switching back parses nothing. A member still working says it is still working, one that ended without an answer says why, and a read that fails shows Retry and Ask Operator. Its foot offers Open thread (:secondary, a patch to /chat/<member id>) and Copy (:tertiary, the answer as written). There is no reply form in the drawer. Close, Escape, a drag down and a scrim tap patch the page back without ?council= or ?member=, and a call's link (?call=) drops them too, so a stale drawer never lingers. A tap on a council row lets go of the thread's follow (req.follow_on_intent)."
- id: ontic.web.threads.req.council_budget
  priority: must
  statement: "A council card reports its markup's bytes on [:ontic, :council, :render], as a chart part does on [:ontic, :part, :render] (req.part_budget), and `OnticWeb.Telemetry.thread_cost/0` carries the metric. The card shortens long topics and roles with an ellipsis, including when HTML escaping expands them. A settled council of four opened from storage inserts one :council entry, makes no Markdown.parts call and draws its card in 4 KB or less; opening one member in the drawer makes exactly one Markdown.parts call, another member one more, and going back to the first none."
- id: ontic.web.threads.req.stop_what_it_started
  priority: must
  statement: "Stop acts at once and ends the thread's own turn alone. When agents it started still run (`Ontic.Family.below/2`), a line above the message box says how many, names the first three and offers \"Stop them too\" and \"Keep running\". It asks for nothing: sending a message or Keep running takes it away, and it follows the thread's helpers as they end. Stop on a running helper or worker offers the same for what that one started. The inspector's Activity lists the running helpers with \"Stop all\" when there are two or more, which stops them and what they started, also while the thread itself sleeps. A thread on a linked machine has Stop without the offer."
- id: ontic.web.threads.req.helper_thread
  priority: must
  statement: "A helper's thread is /chat/<session id> in `ThreadLive`, keyed `{:session, id}` (`OnticWeb.ThreadLive.Thread.load/1` after agents and workers). While the helper runs it attaches as any thread does: its stream, work row, evidence and holds, live and after a reattach. Its header wears the parent agent's mark and reads the helper's title with the model and effort below, or the model and effort alone when untitled. On a desktop-width page \"Helper of <parent agent>\" (`#thread-parent`) follows the presence word, a patch to the parent's thread, and on the phone the back link names the parent agent and patches there in place of Threads; its header carries its own Run free switch, on the phone in Session info, which moves the helper alone (ontic.helpers.first_class). The helper's first prompt, the brief, reads as a bubble from the parent agent (\"From <parent agent>\" beside its time), never as the owner's; their own messages read as theirs. It ends with the composer, \"Ask <label>\": their message reaches the helper as their own turn, waiting for the turn's end while one runs. With no live session a send reopens the helper in its own row while its harness can resume it, and otherwise the composer reads \"<Harness> can't resume this helper. Ask <parent agent> instead.\" and starts nothing. A helper with no live session reads its conversation in pages from the harness's storage in the same thread, with peer prompts included in turn numbering, and keeps its record on the page, so its calls open from storage and Session info links its reader with no End session; one that ends while the page is open keeps its record the same way, and its end line says \"Your next message resumes it.\", or \"Ask <parent agent> for anything more.\" when its harness can't. The page title is the helper's label."
- id: ontic.web.threads.req.shown_files
  priority: must
  statement: "The files a `thread.show_file` call showed (ontic.tools.show_file) stand in the thread's reply flow right where the call ran, as one `:files` entry (`OnticWeb.ThreadLive.Entries`), as soon as the call finishes, with no pacing, live and after a reload, never only in the evidence drawer, whose run still counts the call. The session reader draws the same files in the call's turn where it ran (`OnticWeb.ThreadComponents.shown_files/1`), so the files a helper showed, which have no thread, read at /sessions/<id>. The entry draws the call's caption, then one block per file in `OnticWeb.ThreadComponents`: a fenced code block whose bar names the file as it reads to the owner, its range (\"lines 1-100 of 340\", or \"42 lines\" for a whole file), its language from the extension (elixir for .ex) and Copy, over its lines, which fold to 20 with \"Show all n lines\" past 30, as a fence in prose does. In a thread the bar also has Open in panel, which opens the file whole in the workbench (ontic.web.threads.req.workbench). A shared file's bar name starts with shared/ and a quiet line below shows the recorded writer with the agent, worker or helper mark and a local time that names the day outside today when the current SHA matches, or reads \"Changed since it was shared.\" otherwise. All shown paths and shared writer lines wrap on the phone, and Copy has a full touch target inside every file and fence bar. A turn that opens with the call takes the agent's head line on that entry. ThreadLive reads the lines and checks the shared file SHA-256 asynchronously when history loads or a live call completes. The session reader reads the lines when it opens. Ontic stores no excerpt text (ontic.decision.pointers_not_copies); a file it cannot read then, or one the call could not show, reads as a quiet line, \"Could not show lib/short.ex: no such file.\" The same browser highlighting colors supported shown files."
- id: ontic.web.threads.req.async_history
  priority: must
  statement: "Opening or reconnecting paints the header, composer and rail before loading history. A single task reads the session snapshot and history for that visit. The page holds the since card until the task finds no messages. Events received during the read apply after history, once by sequence. An ended session keeps its stored messages. A result from a previous visit changes nothing. If the read stops, the thread offers Retry and Ask Operator. Retry rebuilds the entries in order even when a reply arrived after the failed read."
- id: ontic.web.threads.req.window_history
  priority: must
  statement: "Open or reconnect shows the latest ten complete prompts and their turns, from live or ended history. Extend back to the prompt that reaches the New since mark, up to 40 prompts. Claude, Codex and Grok read backwards in 64 KiB chunks and skip unrelated lines before decoding. Claude stops at a complete turn once it reaches the 16 MiB read limit, even when the first turn alone exceeds it. Antigravity selects a bounded set of prompt steps and their turns with one SQLite invocation. Runs, run_of and seen index only the entries the page has drawn."
- id: ontic.web.threads.req.earlier_history
  priority: must
  statement: "Show earlier loads one previous page from the boundary of the current page and prepends complete turns in order. Day dividers on each added page have distinct ids. If the pages meet on the same local date, the date appears only at the start of that day's entries. If the pages meet across local dates, a divider labels the first entry of the newer date. A page starts where the first entry on the page stands, also when a busy thread has let go of its first entries, so no turn is skipped or drawn twice, and the entries at the end stay. A page with no message, as of a session that died before it answered, brings its lines and the page before it comes too, up to 20 of them in one click. An entry the page let go comes back only this way: a changed fact, ticket or council redraws an entry on the page and adds none. The first visible entry stays under the reader at the same position, also when the keyboard reached the control or two pages are on the way, and when a widget or a picture above it gets another height. A picture has its size before it loads, and a widget opens at the height it last had at that width in this browser. The control reports itself busy during the read, keeps its words and width, and shows a spinner beside them only once the read takes longer than a moment. If the read stops, the thread keeps the current page and offers Retry and Ask Operator. Going up by wheel, touch, scroll bar or key reads the page before once the control is within 4,200 px, the way of one fast flick, one at a time and only while they go up, also where the page is too short to scroll. So going up by wheel in steady steps never brings the control into view or holds the text still. While the page scrolls, the column's margin takes up what a page or a row above adds, and the scroll position takes it over once the page has stood for 400 ms with no finger that drags, at its top, at a jump, or two frames after a touch, a click or a key that finds it still. A position set in the middle would end a wheel scroll in Safari. A page that only opened reads none by itself. Words they selected stay selected while pages come in, also when `#thread-start` comes with the last one. At the beginning the control gives way to `#thread-start`, \"Start of thread\" (`OnticWeb.ThreadComponents.thread_start/1`). It shows only once a read found no older page and no session the thread took over from. On a linked thread the other machine says so with `earlier_turns` 0 beside no cursor. An older one says nothing there, and then neither does the page. Home has no such line."
- id: ontic.web.threads.req.prompt_preview
  priority: must
  statement: "A long prompt sends about 4 KiB of text initially. Show all reveals the original text, without changing the stored prompt or the Operator's brief."
- id: ontic.web.threads.req.stored_call_lookup
  priority: must
  statement: "A Claude, Codex or Grok call outside the live cache loads by matching its id in the JSONL before decoding. Antigravity matches the id as bytes in the stored tool steps and verifies the decoded id. Each reader keeps the call and its result as stored."
- id: ontic.web.threads.req.bounded_conversation_output
  priority: must
  statement: "conversations.read reads Claude and Codex backwards, keeps at most its output budget and clips an oversized newest message without splitting UTF-8. Files up to 4 MiB report the exact count of omitted messages in earlier_left_out. For larger files, the read can stop when it fills the budget and report truncated: true and omitted_bytes instead."
- id: ontic.web.threads.req.shown_charts
  priority: must
  statement: "A successful thread.show_part call inserts one part at the call's place in the reply. Live, the thread reads the call's cached input. Reopened or opened in the session reader, it reads the harness's stored input. The tool reports when the 12-bar or 20-row table cap leaves out data. ThreadLive reads a file-backed chart asynchronously when history loads or a live call completes. A Chart or Table tap revalidates a file-backed chart asynchronously. The session reader validates when it opens. It sends only the selected view and loads extra bars or rows on demand. Both label a reread file whose SHA-256 changed. Bars draw HTML rows. Lines draw SVG with at most 200 points per series. With a color encoding each series has an end label and a distinct dash or shape. Without a color encoding the plot uses the space that would hold the end labels. The bar unit aligns with the values column. Line axis ticks and labels align with the plotted extremes. Four chart colors keep 3:1 against canvas and keep the color gap from kind and signal tokens. Charts start with 12 bars and Table loads 20 rows on tap. Show all expands the current view in place and Show less restores its preview. A chart stays in the thread, and nothing in it opens beside it. A chart whose call carries its rows is checked before its first draw, so it has its full height at once and never moves the text after it. A chart in a file holds a place of a chart's height until it is read."
- id: ontic.web.threads.req.shown_widgets
  priority: must
  statement: "A thread.show_part call of kind html stands at the call's place in the thread as a card, 60 px high, with its title and Open in panel, which reads Show in panel while it is open. It never runs in the thread. The button opens it in the workbench (ontic.web.threads.req.workbench_frames), where one control bar serves the open widget: Light and Dark and Desktop and Phone (`<.segmented lit_by={:aria}>`, Phone at layout-phone and hidden under the desk breakpoint), Comment and Snap and draw. One on a linked machine has its card at once and is read when it is opened, with Retry when that fails. In the session reader it runs at its place, and Expand fills the screen with the same live frame, without reloading. The widget runs in one `<iframe>` with sandbox allow-scripts alone, a lazy URL under /files/widgets bound to the rendering browser session and the item’s domain, no referrer, no permissions and lazy loading, which the controls lint's iframe and same_origin_frame rules keep the only kind; the Artifacts pane draws a whole page in the same frame (ontic.artifacts.page_frame). assets/js/widget_frame.js hands the frame a private MessageChannel port in one hello with a fresh nonce, drops any message without that nonce, sets the theme and the Look it inherits (again on ontic:look when the look changes). At its place in the reader the frame's height follows the bridge's reports between 96 and 1600 px. In the workbench it fills the place. After a profile switch, both the initial transcript and Show earlier keep each standalone widget in its originating session’s domain. Each GET checks current focus against the registered domain. A direct link still opens its thread, but a hidden widget returns 404. Switching back or widening to All restores the same URL. Projectless Chief of Staff and Operator widgets stay visible. Resetting thread entries or the session reader drops that view’s corresponding registrations. The parent page enforces `frame-src 'self'` before a frame can follow an external link, meta refresh or script redirect. The server rejects explicit top-level document requests and sends sandbox allow-scripts and the widget CSP on frame responses. The hook says hello on every load. If the bridge stays silent for two seconds, the hook closes the frame and draws `<.failure>` without assuming why. Ontic.app allows only about and same-origin widget subframes. A refused widget draws `<.failure>` with Ask Operator, and a reread file whose SHA-256 changed shows a quiet lamp."
- id: ontic.web.threads.req.side_panel
  priority: must
  statement: "On the desk a pick in the Artifacts tab of a thread opens in a panel on the right of the chat (`OnticWeb.Components.Surfaces.side_panel/1`), and the list waits under it until it closes. A widget that stands in the thread on this page opens in the workbench instead (ontic.web.threads.req.workbench), and the two never stand side by side. The panel takes half of the room until they drag its left edge or use the arrow keys on it, at least 360 px, and the browser keeps that width. A double click or Enter resets it. The chat keeps at least 400 px. With less room for both, or in a window lower than 480 px, as on a phone upright or on its side, the tab shows the pick in the list's place. Expand fills the screen, and Esc leaves that first, then closes the panel, but never from a field such as the composer. The right side holds one thing: the Inspector's button or another drawer on that side closes it. A link in a message to an artifact by its part reference, or to a picture, leaves the page alone when that artifact stands in the thread on this page: a widget opens in the workbench, a chart comes into view and a picture opens in its viewer."
  stability: evolving
- id: ontic.web.threads.req.widget_comments
  priority: must
  statement: "Comment on a widget turns on the picker inside its frame (priv/parts/picker.js): a hint beside the toolbar takes the title's place, never over the frame and moving nothing, and says to tap a part; hovering outlines an element in a `--o-safe-ink` ring between `--o-safe-canvas` halos, the seed tokens every widget document carries, with its name on a safe-ink tag, so the ring reads on any widget's colors in either theme; a tap pins it and Escape stops. The pick opens a panel popover under Comment for their comment, and Add to message sends `chip-add` of kind element. `Ontic.Composer.Chip.new/2` rebuilds it on the server, the trust boundary: a p- part reference, a selector cut to 300 characters, text to 280 and markup to 600, integer boxes, light or dark and desktop or phone, else nothing is added. The chip wears the cursor rays with the widget's title and the element, a message holds several, they come back after a reload, and on send `Ontic.Composer.prefix/1` writes each as the selector, the widget, its part reference, width, theme and box, the element's text, their comment as a blockquote and its markup in an html fence."
- id: ontic.web.threads.req.widget_annotator
  priority: must
  statement: "Snap and draw on a widget opens the annotator every page has (ontic.web.shell.req.page_annotator), which sends ThreadLive `part_snap` with the width and theme its frame shows. ThreadLive captures the document it validated itself, never one the browser sends, at device scale 2 through `Ontic.Parts.Snap` and pushes `part:snapped` with the PNG or `part:snap_failed`. The annotator draws Pen, Circle, Box and Arrow strokes in image pixels with a contrasting halo. The shared tools select, recolor, move, resize, delete and undo edits as on a page. Attach leaves out selection handles. It goes where a page's drawing can go, with the same chip. A PNG over 7 MB or 8000 px on an edge is drawn smaller first."
- id: ontic.web.threads.req.part_budget
  priority: must
  statement: "One chart adds one part insert and no Markdown.parts call. Later text releases insert no part. The component reports its markup bytes on [:ontic, :part, :render]. In both the thread and session reader, initial bar chart markup fits in 8 KB and initial line chart markup fits in 16 KB. Three stored charts add three inserts and no Markdown.parts calls."
- id: ontic.web.threads.req.ticket_chips
  priority: must
  statement: "`OnticWeb.Markdown` finds bw ticket ids after sanitizing, bare in prose or alone in inline code, outside fences and links: a prefix, a dash and a short id with a digit in it or in a child number (app-q02.1639, abc-y6v), so birch-api and cedar-eks stay words. Each becomes a `{:ticket_ref, id, code?, i}` part. For a labeled https://github.com/owner/repo/blob/branch/issues/id.json link (case-insensitive host, optional query and fragment), the key pairs the lowercase GitHub owner/repository with the id and the third field holds the label and sanitized link. Only a visible board matching both repository and id resolves the link, even when another repository holds the same id. Unknown repositories keep the external link. A visible board's chip keeps the label and names the id in its accessible name. Unknown tickets and tickets hidden by domain focus keep their external link without local details. For bare ids the first visible board wins. An id-only link names the ticket title and id for screen readers. A missing checkout has no chips even while registered. The drawer refuses hidden or missing boards and cancels its read and closes when its checkout disappears or becomes hidden. Changes to board visibility or focus update chips in the thread, drawer, session reader and Tickets. Threads reuse the parsed reply and the reader keeps its place. Bare URLs stay links. In each case the scan reads no board, `Markdown.copy_text/1` keeps the ids, and agent text cannot forge a part. A thread page looks up each id its messages name in `Ontic.Bw.Store` once and listens on bw:tickets. An id a board holds reads as a chip: the ticket glyph and the id as written, in the line's own height. On the phone a chip inside a sentence takes taps only in its own line, so a link right over it keeps its tap, and one alone in its paragraph, list item or cell takes 44 px. An id no board holds reads as written, text or code, and turns into a chip when a board gains it; a ticket that leaves its board turns back. A notice that changes none of the page's ids inserts nothing, and a change redraws only the messages naming a changed id, without parsing a finished message again. In the thread a chip opens #ticket-drawer (`OnticWeb.TicketComponents.ticket_drawer/1` on `<.sheet desk={:drawer}>`), over the page from the right on the desk and a sheet on the phone, so no thread line moves. The desk drawer opens at dialog width (560 px by default) and remembers the width the owner sets with its left edge across tickets. The phone keeps the medium and large detents. It shows the name the page has at once, then reads the ticket outside the page process: its board, status, priority and description, whose ticket ids open the drawer again, and Open ticket to /tickets/:board/:id. Open ticket stays in a safe-area footer at both detents and on the desk. Following another ticket pushes the current one onto a stack. Back or Escape skips deleted tickets and restores the nearest surviving ticket within 2 px of its scroll position. The drawer closes if none remain. Escape at the root or Close at any depth closes the drawer. In the session reader and in a ticket's description and comments on Tickets, a chip links to /tickets/:board/:id. A linked machine sends each message with the tickets it names, their board, id and title, only from boards of a domain the link serves, so in its thread they are chips too and the drawer reads the ticket from that machine. An id it leaves out stays a word, as does every id from an older release."
- id: ontic.web.threads.req.slash_menu
  priority: must
  statement: "A thread's composer carries the slash menu, #slash-menu, a Surfaces.combobox/1 above #composer-input with prefix /, so typing / at the start of the field opens it and on the phone #composer-slash, a 44 px icon button, opens it too and lights ink (aria-expanded) while it is open. ThreadLive pushes slash:catalog with a hash and the options only when the hash changes, never on a token delta: the live session's catalog from Gate.Rows.commands/1, else the last catalog any session of the agent reported (Gate.Rows.last_commands/1) while the thread is idle, then Ontic's own commands, read from ETS with no call into the session. The agent's pinned skills come first under Pinned and the rest under Commands, each with its label /name, its hint and its description, and Ontic's own commands with the tag Ontic; a live report replaces an idle catalog. Ontic blocks no command: /clear and any other leading command go to the harness as typed. A turn Ontic started with a leading command reads Ran /name, from the session's own command report, never guessed from the text: on its evidence row before the counts, or as a line of its own when the turn holds no evidence."
- id: ontic.web.threads.req.session_mcp
  priority: must
  statement: "Session info and /sessions/:id show a live session's MCP servers from the report its harness last gave, read on mount from Gate.Rows.mcp_status/1 with no call into the session and updated over session:<id>. Each server reads its name and a text lamp: Connected in live with its tool count, Needs sign-in in turn, Failed in stuck with its error and Ask Operator, and quiet for Configured, Starting, Turned off and a server the agent does not mount (Off for this agent, with no tool count). With no report yet it says the harness has not reported its servers, a report's error or a refresh that got no answer says the list shows the last report, and an ended session shows no servers. Opening Session info and Refresh servers ask the session for a fresh report (Ontic.Runtime.Session.refresh_mcp/1) at most once in 10 seconds from the page, and Refresh servers reads Refreshing, disabled, until the report comes or 3 seconds pass."
- id: ontic.web.threads.req.session_skills
  priority: must
  statement: "Session info and /sessions/:id show the skills a session offers: All skills on this machine when its agent pins none, else the pinned names, first in the slash menu, and a quiet line for each pin the live harness did not load (the catalog's missing_pinned_skills)."
- id: ontic.web.threads.req.composer_switch
  priority: must
  statement: "A chat thread's composer carries its quick switches in #composer-switch on the #composer card's bottom edge, under the field, which then takes the card's first row whole, with Attach and Send beside them; on the phone Send or Stop rides beside the field instead, so the card reads as two rows, the field and Send, then #composer-tools, one row that never wraps: the switches, the quota gauge, the context cue, the commands and Attach, with the model's short name giving way first. On the desk Attach, Send and its arrow stay together at the right end of one row at every width of the card, also beside the Inspector, a panel or a wide sidebar: the words of the switches shorten first, below 36rem the project and the effort show their icons alone, and below 28rem the model shows its harness's mark alone. Nothing stands beside the card on the phone. A thread with no picker (a worker, a helper) shows none, and on the phone its commands and Attach stand at the right of the tools row, under Send. On the desk, `#composer-model-picker` is a Surfaces.menu/1 opening upward whose trigger shows the harness's mark and the model (`Ontic.Harness.Models.label/1`), and whose list holds the models of the thread's harness, the current one checked, then one row for each other harness this host runs (`Ontic.Instances.enabled_harnesses/0`) that has a signed-in profile, with its mark, name and the model a move there takes, under a hairline and the muted heading \"Other harnesses\". `#composer-effort-picker` beside it shows the effort level (Default, Low, Medium, High, Extra high, Max, Ultra or Persistent) behind a barbell (`Controls.effort_glyph/1`, one to five plates a side from Low through Max, then wider plates for Ultra and solid stacks for Persistent) and lists Default and the levels the model takes, each behind its barbell, with the note \"Default runs at the model's own level.\" Default names the level it resolves to, \"Default (High)\" (`Models.default_effort/3`, `Models.effort_label/2`), and its barbell draws that level; it reads plain \"Default\" only when Ontic cannot tell, and on the phone the trigger reads plain Default while its menu names the level. On the desk both menus open above the card, clear of the sticky header and #composer-field. Each keeps its trigger's left edge, clears inset-inline, holds a 60-step minimum width and grows to its longest item. An upward menu anywhere stops below the sticky header and scrolls there. At 760 px and below the two triggers open separate full-width bottom sheets through Surfaces.sheet/1, capped strictly below the header. Each choice is at least 44 px tall. The model sheet has tabs for the host's enabled and domain-allowed harnesses, then a Profile group of domain-tinted tags with quiet headroom beside them, roomiest first and the selected one checked. The group is absent for Antigravity or one profile. A tab or a profile row on another harness changes the models in place, without ending a live session. A profile row on the active harness picks at once. The effort sheet shows the full label, including the default level when known, and its barbell. Where the phone's tools row is narrower than 19rem, or narrower than 23rem beside Fast, the effort trigger draws its barbell alone, so nothing on the row overlaps; its aria-label and sheet still name the level. Under 19rem beside Fast the model trigger also drops its short name and Fast draws tighter, so every trigger keeps its chevron inside it. Fast stays a separate composer control. Each compact trigger draws a down chevron. An open trigger takes the ink fill, its mark, icon and chevron canvas. The trigger shows the model's label from the profile's catalog (\"Opus 5.5\", `Models.label/3`) and the profile's tag, which reads its account's organization, or its email without one (`Accounts.short/1`), is never wider than 12rem and says the whole name in its title and in the trigger's aria-label, while the open menu shows whole names that wrap, in the Profile group and beside other harnesses; on the phone the short name and the domain's mark alone with the whole sentence in its aria-label. The model picker keeps the selected model among the current choices. The live and fallback Codex lists fold versioned models older than the default generation (or the first versioned model when no default was named). Unversioned and newer models stay current. Older versions shows its count in a quiet badge and expands through the shared disclosure inside the phone sheet, including for profiles named with punctuation, or opens its own page with Back in the desktop menu. On the desk this is followed by a Profile group of every profile of the harness the thread may run on, each as its tag, when there are two or more (never for Antigravity), whose pick keeps the model where that profile's catalog has it, else takes its default. The note names the profiles that are signed out and what to do, and adds \"Switching ends this session after its turn.\" while a session runs. The effort switch lists the levels the picked model takes (`Models.efforts/3`) and is absent for a model that takes none. A pick of what already runs does nothing. With no turn running a pick saves at once, a project thread's picks through `Ontic.Threads.update/2` and a chat agent's as a new version through `Agents.update/5`, ends any live session as harness_switched and draws the switch divider (req.switch_dividers). A move to another harness keeps the model the harness offers, else takes its first, and keeps the effort when the harness takes it, else Default. While a turn runs a pick saves and waits for the turn (req.harness_select), and its divider is drawn when the session ends. Each trigger is 44 px tall on the phone, and at 390 px the composer scrolls nothing sideways. A plain thread's composer placeholder names the harness its next message goes to, read from the saved pick (`ThreadComponents.current_runs/2`), so after a switch it reads Message Codex before any session runs there. A successful pick the composer already shows produces no switch toast. Picking or dismissing Model or Effort on a phone or desktop restores the selection and scroll position during the tap if the field had focus. Opening either while reading leaves the keyboard closed."
- id: ontic.web.threads.req.mobile_composer_dock
  priority: must
  statement: "At 760 px and below on local threads, scrolling down past 48 px by wheel, touch, keyboard or scrollbar collapses the composer to the 44 px Message button in the bottom dock. Focus, draft text, attachments, open composer controls and visible refusals, errors or confirms keep the card expanded. The dock ignores history jumps, auto-follow and scroll past the ends. A closed quota sheet lets it fold. It holds its state for 250 ms after a change so reacting to its own size never toggles it. Tapping Message restores the card and focuses #composer-input in the click handler. Quoting a selection or quoting from a message menu restores the card before focusing the input in the same tap. Returning to the top of a top-anchored view restores the card. Desktop docking stays as it was. The phone check at 390 px measures the model and effort sheets below the header in the viewport, tests the first model's tap target and scrolls to the collapsed dock, then taps Message and checks focus."
- id: ontic.web.threads.req.switch_dividers
  priority: must
  statement: "Where a thread moved to another harness, profile, model, effort or service tier, #entries shows a divider (`data-entry=\"switch-divider\"`, `data-harness` the harness's key, `data-label` its words): hairlines in the new harness's color, softened toward the line color by a mix-* token (`.o-switch-line`), fade in toward its mark, the model and, when it names them, the effort and the tier (\"Claude Opus · High\", \"GPT-6.2-Sol · Medium · Fast\") and the profile's tag, in ink-2 with no box, border or shadow, so it reads as history and never as a control, then the time it took over as a short stamp after a dot (\"· 00:26\", `Ontic.Stamp.stamp/2`); it reads as a separator named \"Switched to <harness>, <words>, <time>\". One for a pick that waits for the next message has no time and brings no day line, since it has not happened yet, and gets its time once it does. From storage, `Ontic.Threads.switches/3` compares each session of the thread's resume chain with the one before it, and on the page that reaches the thread's start also the session a chat or worker thread ran just before the chain, so a fresh session on another harness opens under its divider (a helper, extractor or eval session has no thread before it and reads none); `OnticWeb.ThreadLive.Entries.place_switches/3` sets each before the first entry after its start, on the first load and on Show earlier, and a session that runs as the one before it adds none. A page places only the switches of the conversation it reads and the one that began it, so each stands where it happened. A pick with no turn running draws the divider at once, after the ended session's line, when a session ended or the thread already holds a message, and a page opened before the next message draws it too; switching on an empty thread before its first message keeps the empty thread state visible with its updated model line and draws no orphan divider. Switching models, efforts or harnesses back and forth before sending a message replaces the single pending divider in place, and returning to the starting pick removes it, so unsent toggles never pile up dividers in history. A linked machine's thread shows the same dividers (ontic.web.threads.req.remote_thread). Its stream sends one only for a session it has not shown that had no turn before the stream opened, so a session that wakes after a restart sends none, and the page leaves out one older than the agent's newest message, which an older Ontic may still send. A session that wakes on another pick keeps the line the page drew for it. /sessions/:id opens with the divider when its session took over from the thread's previous one on another harness, model or effort. A turn's gap sits above a divider and a block's gap under it."
- id: ontic.web.threads.req.project_thread_page
  priority: must
  statement: "A project thread (Ontic.Threads) opens at /chat/<thread id> on ThreadLive's one socket, with no route of its own: OnticWeb.ThreadLive.Thread.load/1 tries a chat agent, a worker's ticket and a helper's session first, so opening a helper reads no thread, then the thread. The page keys it {:thread, id}, follows its topic thread:project:<id>, runs it on the thread's own harness, profile, model and permission over its PM's definition, and passes its id to every start, Retry, visit, since card, last-session read and helper link, so its sessions, images (Ontic.Attachments.scope/1, {domain, thread id} before its first turn too) and watches stay its own. The header reads the thread's title (the PM's name while it has none) and a Rename button, and the title line carries no harness mark, since the composer's switch wears it; Rename opens #thread-rename-sheet over the page, a popover under it on the desk and a bottom sheet on the phone, so the header never moves, with the full-width title field, a Description field (ontic.house.req.descriptions_shown), Suggest a name (ontic.house.req.suggest_name), Save and Cancel (Enter saves; Cancel, Escape or a tap outside closes it; a blank title goes back to the PM's name), and the project as a muted link after the presence word; Edit agent, an icon button beside the PM's name under the title (ontic.web.threads.req.edit_agent_inline), opens the PM's /agents/<slug>. The harness picker, the composer's switches and Run free change the thread through Ontic.Threads.update/2 and never write the PM's definition. Session info offers Archive thread, which ends its live session (Ontic.Threads.archive/1) and shows 'Archived this thread.' with Undo, which brings it back; an archived thread reads Archived in its header and, above the composer, 'This thread is archived. Your next message brings it back.' with Bring back thread (#thread-archived-line), offers Bring back thread in Session info too, starts no session on focus, and a message sent to it brings it back first. A project thread with no session shows the empty thread (req.empty_thread). /sessions/:id keeps a thread session's draft under the thread's id and sends its Open thread, Resume and live send to /chat/<thread id>, checks Ontic.Runtime.live?({:thread, id}), starts the thread's session and announces it on the thread's topic."
- id: ontic.web.threads.req.new_thread
  priority: must
  statement: "With eligible online peers, New thread first offers Machine in #shell-new-thread-sheet, separate from the project picker. Long lists scroll below the machine name on phones. The domain focus narrows the projects listed there, never the chat with no project, whose domain is the login that machine starts it on. The local choice and New thread without eligible peers start a standalone thread (ontic.runtime.session.req.standalone_threads) in one tap with nothing to pick: #rail-new-thread under the instance menu in the rail, #threads-new-thread beside the title on /threads (the phone's list) and New thread in Cmd K's Actions all send one event, which the Shell hook handles on any page. It opens a thread on the host's general chat agent with its picks (`Ontic.Threads.create_standalone/2`), broadcasts {:thread_changed, {:thread, id}}, and lands on /chat/<id>, a patch inside ThreadLive and a navigation from any other page; a refusal shows as a flash. The thread reads New thread in its header and the document title, and has no row yet (ontic.web.threads.req.blank_thread), until the owner's first message, which names it after that message's first line cut at a word to 60 characters (`Ontic.Threads.name_from_message/2`, screened for secrets like an agent's title) and starts its session. While it is untitled the page focuses #composer-input as it lands (#thread-focus-<id>, a phx-mounted focus outside #composer), so they type at once. Text they typed in a new thread they left without sending, within the last five minutes comes along into the empty field of the thread New opens next, here or on a linked machine, and leaves the field it was typed in (.Composer's bring). A visit to Home in between ends that. Attachments stay where they are, and a thread that is not new takes nothing. Its row stands on its own in the rail and on /threads."
- id: ontic.web.threads.req.new_where
  priority: must
  statement: "Until its first message, a new thread says over its message field where it runs (#new-where, OnticWeb.NewThread.where/1): its project with the Work or Personal mark, its login and its machine, in words. On the desk the model switch in the field names the login. Each is a tap from another. A project opens a new thread with that project's lead on its default login, and the text comes along (ontic.web.threads.req.new_thread). The login opens the model picker. A linked machine opens the New thread sheet at that machine's projects. The projects listed follow the domain focus. When the login carries the other mark than the project, a line says so (\"Payments API is Work, but this login is Personal.\") and Send still works, since a mark refuses nothing (ontic.decision.owner_picks_any_login). A login with no mark, and a chat with no project, always fit. A linked machine's new thread shows the same line from what that machine sends."
- id: ontic.web.threads.req.place_button
  priority: must
  statement: "Once a thread started, #composer-place-button stands after the model, effort and speed switches in their look and says where it runs: '<project> on <machine>' or 'No project on <machine>' (`OnticWeb.PlaceMenu`). On the phone it takes the room the other switches leave, its words cut first and its icon last. It takes over from #new-where, and an agent's own chat has none. It opens #place-sheet at itself, a sheet on the phone: the projects, the thread's own checked, and its folder. A project with a repo then offers New worktree and each checkout with its branch, and every thread its own folder or a typed path. Before the move the sheet says what of the conversation comes along and that a running turn ends first. When files stay behind, their number stands over Move thread and Stay here, with at most one line of caution: that a lead moves, or that the project's mark is not the login's. Before a move to another machine a line also says how many commits of the thread's branch are on no branch of origin (`Ontic.Threads.Place.unpushed/1`), since that machine cannot get them. A move that leaves nothing behind asks nothing. A refusal stands in the sheet. While a move waits, #composer-place-line says for what, with Stop now during a turn. In the thread a line names the project and folder it went on in and says whether the whole conversation, a summary or nothing came along (`Ontic.Threads.moves/1`). The page of a linked machine's thread has the same button with that machine's name, and the same menu at the button. That machine answers what the menu shows and moves the thread (`OnticWeb.ThreadLive.PlaceAct`), with only the projects of the domains the asking machine may see. The button is absent while that machine is out of reach and where its Ontic cannot move a thread yet. With a linked machine the menu lists the machines too, the thread's own checked, and one out of reach says so. A machine offers the projects a new thread can start in there, and the sheet names the files and watches that stay (ontic.runtime.session.req.thread_away). #composer-place-line then says what the move waits for, with Stay here, that it failed and why, or where the thread went on, with a link."
- id: ontic.web.threads.req.blank_thread
  priority: must
  statement: "A thread with no message yet gets no row in the rail or on /threads, so a tap on New thread never leaves a row behind. `Ontic.Agents.Presence.threads/1` marks it `blank?`: no title, no session, no pin, no worktree and nothing waiting; `OnticWeb.Live.Shell.threads/0` leaves it out and keeps its slug under \"blank\". While it is the open thread the rail's New thread button is the current entry (aria-current='page' and the ink bar), so exactly one entry still is. The owner's first message names the thread and its row appears with that name."
- id: ontic.web.threads.req.project_picker
  priority: must
  statement: "Session info carries a thread's project as #session-info-project, a `<.menu>` read as Session info opens, on every project and standalone thread: No project, then each project with its glyph and domain tag, the thread's own checked. A pick files the thread under that project or takes it out of any (`Ontic.Threads.attach_project/3`), keeps its picks, conversation and worktree, broadcasts so every rail moves its row, and redraws the header with the project's muted link; a refused pick says why in a flash and changes nothing. An agent's own chat, Home, a worker and a helper show no Project picker."
- id: ontic.web.threads.req.edit_agent_inline
  priority: must
  statement: "Edit agent (#thread-definition) is an `<.icon_button>` labeled Edit agent beside the agent's name it edits: a pencil right after #thread-title inside #thread-title-line on an agent's own chat, where nothing else edits, and the adjustments icon right after #thread-agent, the agent's name in the line under the title, on a project or standalone thread, whose title names the thread instead. Where that name would repeat the title, on the thread that leads its project or one with no title yet, #thread-agent is not drawn and the icon alone reads Open <agent>'s settings, on a linked machine's thread too. Below 761 px, More carries Edit agent and Rename where available. At half a screen (780 px) with a wide sidebar the title of a linked thread keeps 90 px also while something waits: the pencil after it goes, which More then has, and the count of what waits stands on the corner of its glyph. The header stays as high as it was. Search, the optional usage ring, Inspector and More follow the title in that order. Tickets on this screen in More opens the quick drawer with the visible references. Rename (#thread-rename) on a project or standalone thread is a pencil right after #thread-title, so the header never draws the same icon for two actions, and no static harness mark sits among those actions. No link or button in #thread-header reads Edit as text, so an edit control never sits across the header from what it edits (docs/design/STYLE.md, Lessons, 2026-12-09)."
- id: ontic.web.threads.req.turn_marks
  priority: must
  statement: "The history strip can ask for the owner's turns that the page lacks (`OnticWeb.ThreadLive.Marks`), 30 at a time: each turn's number, its time, its first 80 characters without Ontic's own words, the artifacts made and whether an agent asked something before the owner wrote again, what answered it (req.turn_provenance), and the harness and model of a switch before it. Each page also names every switch of the thread with its turn. The read opens only the prompts it names, so its cost does not grow with the thread. In a conversation with no turns on record each stored prompt counts. A place counts among the prompts of one store, that of a session and the ones it resumed by id, so a thread that took over from another session counts each turn once. A session that names none before it, as after one that ended before it stored a turn, goes on from the one its thread ran before it, in the count, the strip and Show earlier. It stops at another agent, at another domain, and at a session the owner ended or that finished, after which the next starts anew. After a broken line the strip asks again for what got no answer. A pick of a turn the page lacks loads the page around it in one read and lands on it, also in a conversation from before a switch (req.older_part). On a linked thread that machine reads the page (req.linked_part). A linked machine answers with the same page (`/marks`), without the artifacts its link may not see, with the turns its pages reach (req.linked_history)."
- id: ontic.web.threads.req.older_part
  priority: must
  statement: "A page can show an older part of a thread (`data-has-newer`): the turns around one that they picked, in the conversation it belongs to. Show earlier goes on above it. Show newer goes on below it, at the end of a conversation into the start of the next that stored something, with the lines that stand between the two, down to the thread's end. The messages they read stay where they are both ways. What happens at the thread's end meanwhile, such as a running turn, a new message or a session that begins, adds no row in the older part. It comes once Show newer has reached the end, by one more read that adds only what is missing. What waits for the owner still shows, last on the page. A message they send from an older part takes the page to the thread's end. A reload opens the end too. Find searches the newest conversation from there as well, and goes to it."
- id: ontic.web.threads.req.linked_part
  priority: must
  statement: "A pick of a turn that the page of a linked thread lacks reads the page around it from that machine in one read, and the page then behaves as req.older_part says: Show earlier, Show newer, a message they send, Find and a reload. `GET /peer/v1/operator/threads/:slug?turn=<n>` takes the turn's number in `/marks` and answers the page around it with `turn`, the entry that opens it, and `newer`, an opaque cursor that `?after=` takes, or null at the end of what is stored. That machine alone says what may cross: the number counts among the turns this link reaches, and a page and a cursor open only the conversations that req.linked_history lets it read, both ways. One that it may not read, an opened thread and an older Ontic get the newest page with no `turn`, and the strip then reads back page by page. While the page shows an older part, what that machine streams changes the rows that are here and adds none, and a stream that comes back leaves it where it is. At the end the page starts its stream again, whose first page adds what is missing."
- id: ontic.web.threads.req.linked_history
  priority: must
  statement: "Show earlier and the strip of a linked thread go back to the thread's first turn, over each switch, handoff and session that stored nothing, as on the machine that runs it. That machine alone knows where a page leads: the cursor it gives with the first page of a conversation opens the end of the one before, so an older Ontic that asks reads as far. One that stored nothing takes no page. The count of earlier turns, the marks, the activity of a turn, the helpers a session asked and what a call answered or showed reach as far as the pages. For a link that serves one domain they end before the first conversation with a session of the other one: a session is of its project, also when the thread moved to another since, and of its login. In a thread the owner opened to that link they end before the first that ran outside the opened project. There the page does not say that the thread starts, and a cursor made up over there opens nothing."
- id: ontic.web.threads.req.turn_provenance
  priority: must
  statement: "A thread says which model answered each turn (`Ontic.Threads.Provenance`). A turn's model is the one its usage names, else the last that answered in its session, else the one the session asked for, and its harness, profile, effort and tier are those of its own session. Another model than the turn before it had, inside one session, is a switch: `#entries` shows the switch divider above the message that began the turn, ending in \"(rerouted)\", and the strip marks it. Names of one model (a date, a context size, a short name such as opus) are no switch, nor is a subagent's model beside the one that answered before. The agent's head line wears the harness mark of its own turn where the agent has no mark of its own, and names the harness and model after the time, in graphite, only while the thread runs on another one now. A plain thread, which speaks as its harness, is signed there by the one that answered the turn, with the model alone after the time. What comes live wears the mark of the session that runs. The strip's roll names what answered on each turn's quiet line. `#scrollback-provenance`, a raised pill under the header, says the harness, the model and the turn in view, and earlier model where the thread runs on another one now. It shows only while they read back: it is gone within 120 px of the thread's end, unless later turns are still to load, and it steps aside where the open roll would meet it. On the desk a press goes to the switch that brought that model, or to the first turn, and on the phone it opens Jump to a turn. A model the program did not name itself reads \"Requested: <harness and model>\" under its turn in Jump to a turn, in a thread with a switch. A linked machine sends the same facts, and one with an older Ontic none, and then nothing is said."
- id: ontic.web.threads.req.turn_spine
  priority: must
  statement: "A thread with an agent draws the turn spine, `#thread-rail` (`OnticWeb.ThreadComponents.thread_rail/1`, the `.ThreadRail` hook, `phx-update=\"ignore\"`), a sticky strip on layer-sticky in the margin left of the thread's lane, centered between the header and the dock. Its marks and its roll are aria-hidden. A mark stands for a landmark in `#entries`, in thread order: a prompt the owner wrote (`[data-entry=you]`, none with `[data-from]`, which an agent sent in their place), a switch divider (`[data-entry=switch-divider]`) and a pending ask or hold (`section[data-pill][data-status=pending]`). What agents, workers, watches and helpers send has none. A turn of the owner that the page does not hold has its mark too, by the count in `data-earlier-turns`, so the strip shows the whole thread at once, also when the newest page holds one prompt or none, and a mark stays when its turn comes. A click on it loads the page around that turn (req.turn_marks). In a conversation with no turns on record, and on a linked thread whose machine cannot read around a turn, it presses `#show-earlier` until that turn is here, at most 12 pages or 20 seconds, then goes there. When that is not enough its card says \"Read back to turn 121 so far. Click again to go on.\" A wheel over the thread, a touch or another mark stops that, and a page that fails shows its own Retry. A prompt gets a short `icon` line, a switch a longer one in its harness's color, and a pending ask or hold an outlined turn-ink diamond. The strip is a drum 196 px high: up to 19 marks stand at even angles around its middle, the far ones closer together and fainter, and at rest its middle is the turn in view. A turn that made an artifact has an outlined square. One after which an agent asked the owner something has an outlined diamond, also once they answered. A switch in the part the page lacks gives the first turn after it the color of its harness. A pending ask or hold always has its diamond, at the strip's end when it is far, and no line runs through it. The mark of the turn in view, the last landmark whose top sits above a line a quarter down the band under the header, or the last one on screen at the thread's end, is the longest one in ink, and a diamond fills with turn-ink. The roll opens once a pointer has rested on the strip for 120 ms, or at the first notch of the wheel on it, so one that crosses the strip opens nothing. While it is open, the wheel and the trackpad turn the drum alone, not the thread: one landmark a notch, and ever more for notches in quick order. The roll (`[data-roll]`, raised, a line border, layer-menu, 24rem) shows the landmark in the middle and two on each side, each with its first words, how long ago and when it was, the model it switched to where the page lacks that switch, Asked you, and the names of its artifacts, or the switch's harness mark with its model and effort, or the turn diamond, Waiting on you and the object's action. The middle one is what a click on the strip opens, and a click on another card opens that one. 260 ms after the pointer leaves, the roll closes and the drum turns back to the turn in view, so it never stays over the text. Under reduced motion it turns at once. A click hands the landmark to the one Reveal hook, `#rail-reveal` on `rail:reveal`, after `ontic:reveal`, so `.ThreadScroll` lets go. The landmark stands under the header, so what followed it shows, and one farther than two screens away stands there at once: nothing glides past in between, also when they click several marks in a row. Above the marks a button (`[data-earlier-turns]`), hidden at the first turn, says how many of the owner's turns come before the one in view, as \"499 earlier turns\", named \"Show 499 earlier turns\", when not each of them has a mark of its own. While a mark's turn loads it reads Loading. A tap goes to the first turn on the page and reads the ones before it, which leaves that turn where it stands. `data-earlier-turns` on `#thread-body` says how many the page does not hold, from one count when a page of history is read (`OnticWeb.ThreadLive.Thread.earlier_turns/3`), on a linked thread by the machine that runs it. When that machine says nothing, as an older Ontic, the number counts the page's turns and ends in a plus. When the first rows leave a long page, their turns count among those it does not hold, and the turns that stay keep their numbers. The strip shows only while the lane's text edge leaves the 24 px hanging mark 32 px clear of `#main`'s left edge, `#main` scrolls (`scrollHeight - clientHeight > 2`) and at least two landmarks exist, or one and a machine that does not say how many come before it, so it is gone on the phone and on narrow desks. While a thread's first messages are on their way, five quiet marks (`[data-rail-wait]`) hold its place where there is room for it. The hook builds its marks from the DOM the server sent, places them with a transform and an opacity, and never touches the message list. While the page shows an older part, the turns after it have marks too. It reads layout only on a scroll frame of `#main` (one passive listener, one requestAnimationFrame, the turn in view found from the last one's neighbors or by binary search), and when `#main`, the lane or the header changes size. It watches `#entries` and `#thread-body` for children only, never a subtree, plus `data-earlier-turns`, `data-loading` and `data-status` on each pending object, and rebuilds one frame after a change, so a streamed delta or a keystroke reads no layout (req.typing_off_layout) and Show earlier keeps the reader's place first."
- id: ontic.web.threads.req.turn_jump
  priority: must
  statement: "More carries Jump to a turn, `#turn-index-toggle`, with the queue-list icon and aria-expanded, on the desk and on the phone. It opens `#turn-index` (`OnticWeb.ThreadComponents.turn_index/1`), a `<.sheet>` the browser holds: a popover under the button on the desk and a bottom sheet at the 64 percent detent on the phone, whose rows are 44 px tall. Last turn leads the rows while the page holds a message of theirs. It is the row of their newest prompt, with its first words and time, so that prompt has no second row, told by its entry and never by its time. It stays in view while the rest scrolls, and does what `#jump-last-sent` does (req.last_sent_jump). Its rows are not in the page the server sends: each time it opens the `.ThreadRail` hook fills `#turn-index-rows` from the `#turn-index-proto` template with one `<.button>` per landmark the spine reads (req.turn_spine), none left out, each led by one mark column so every row's words start on one edge: their prompt's first words with the column empty, the harness mark and \"Switched to <words>\", or the outlined turn diamond and the object's action, each with its stamped time. A pending object's action wraps to two lines with Waiting on you in turn-ink under it, never cut beside it. Once the thread has a switch, `#turn-index-filter` over the rows offers All turns and Switches with their number. Switches lists every one of the thread, also those the page does not hold, and marks the one that brought the model in view. The title \"Jump to a turn\" sits on an opaque raised fill over a hairline, so no scrolled row shows behind it, and the rows end with room past the phone's safe area, so the last never sits cut at the sheet's edge. While `#show-earlier` shows, the first row reads Earlier messages and taps it. The row of the turn in view carries aria-current and the 2 px ink bar (`Controls.current_bar/1`) and takes focus, the list opens at it, and an empty thread reads \"No turns yet. Your first message starts one.\" A pick reveals its entry as a tick does, on the phone above the sheet, and the sheet stays open for the next pick, also after Last turn and Earlier messages. From 1280 px the thread makes room for the open sheet at the right (`html[data-turn-index]`), so it covers no message, and the room goes once a press that closed it is over. The focus and the current marker stay on the picked row until they scroll the page or close the sheet, and the list stays where it stood while rows come or go. Escape or a tap outside closes it through `.Overlay` and focus goes back to the button that opened it, and another page closes it too."
- id: ontic.web.threads.req.edge_commands
  priority: must
  statement: "On the desk a thread's commands also stand at the right edge, `#thread-commands` (`OnticWeb.ThreadComponents.thread_commands/1`), in a strip of icons with a dark tip to the left of each: Jump to a turn, Find in this thread, Artifacts, Watch PR, Copy link, Annotate page, Settle thread and Session info. Each presses its row in More, which keeps every command, and a command More does not have here is not drawn. A small grip at the edge shows where the strip is. The strip comes out when the pointer rests within 28 px of the edge for 160 ms, never for one that passes, drags the scroll bar or stands on the header or the composer, and goes 350 ms after the pointer leaves. Focus on the grip or a click on it opens it too, Tab walks the commands, and Escape closes it with focus back on the grip. It stays while a reader who came by Tab has focus in it. After a click on the grip it goes with the pointer, also when another key was pressed since, such as Shift alone. It stands clear of the scroll bar. From 1280 px it stays out while the Inspector, Session info in it, a panel (req.side_panel) or Jump to a turn is open: that one stands to its left (`--o-side-end`), the thread makes room for both, and the command of what shows is lit and closes it. One of them shows at a time. The Inspector waits under the list and under a panel, its command unlit, and that command shows it again. In a narrower window what opens has the side alone, and strip and grip hide until it closes, as they do while the Inspector is open on the workbench's track (req.workbench_place). The phone has More alone. A linked thread draws the same strip."
  stability: evolving
- id: ontic.web.threads.req.copy_reply
  priority: must
  statement: "The last agent message of each finished turn puts a quiet Copy reply icon and More actions in its header beside its name and time. Copy asks the thread for the saved reply and writes it to the clipboard. More opens that reply's message menu. The latest controls stay visible, also with a tool's row below the reply: the .ThreadScroll hook marks the row (data-newest-copy), and without the mark every Copy reply shows. A patch keeps the mark (onBeforeElUpdated in assets/js/app.js), so no older one shows for a moment, and a new reply takes it in the same frame. On a desk that hovers, older controls appear on hover or focus, and touch keeps them available. The reply keeps its article and prose on a live update. No actions sit below the evidence row."
- id: ontic.web.threads.req.header_presence
  priority: must
  statement: "The thread header's presence word (#thread-state) and its mark's ring read one value. Home has no thread, so its header shows neither. A project or standalone thread with no session yet leaves the word and its dot out, so the line under its title starts with the agent's name; once a session has run, the word comes back."
- id: ontic.web.threads.req.thread_place
  priority: must
  statement: "Every thread names the machine and the folder it works in. From the panel breakpoint (1248 px) the line under its title shows this machine's rack glyph and monospace name through <.instance_tag> (#thread-machine, `Ontic.Instances.name/0`) after the presence word, agent and project, then the folder (#thread-cwd) as `Ontic.Paths.condense/2` shortens it: its home reads ~, whoever's home it is, and past 36 characters the middle goes and the last two segments stay ('~/…/worktrees/my-branch'), a UUID in them cut to its first and last four and a name still past 24 characters cut in its middle to 24. On a tight line the folder gives way before the agent, project, machine and tags beside it lose a letter, its parents before its own name, so the name's ending stays in view. The folder is a button whose title and `data-copy` hold the whole path, so a hover reads it and a click copies it and shows Copied as a tip under the path, which stays in view with nothing beside it moving; the click leaves no focus ring. A narrower page's header, the phone's included, leaves this machine's name and the folder out, so the line never wraps or cuts the folder to nothing. Session info shows both at every width: Machine (#session-info-machine) and Folder (#session-info-folder), the whole path wrapped after its slashes, with Copy (#session-info-folder-copy). The folder is `OnticWeb.ThreadLive.Thread.cwd/2`: a bound thread's worktree, even when its sessions ran elsewhere before it was bound, and no folder while that worktree is being made or its setup failed; any other thread's is where the live or newest session runs, else where the first session will. A thread on another machine shows that machine's <.instance_tag> and the folder its page sends, and the machine alone when its page sends none. Over a link that serves one domain the page sends the folder's name in place of its path, which shows with no Copy."
- id: ontic.web.threads.req.empty_thread
  priority: must
  statement: "A thread with nothing since the last visit and no earlier session shows `#thread-empty`, a calm, unbordered state centered over the composer: the agent's 56 px mark, its name, where it runs as a `<.runs_on>` line with the model and effort as the composer's switches name them (\"Claude, Opus, High\", through `Ontic.Harness.Models.label/1` and `effort_label/1`, never a raw slug) and one line, `#since-first`. A chat agent's own thread reads \"No sessions with <agent> yet. Your first message starts one.\", an untitled standalone thread \"Start a conversation. Your first message names this thread.\" and any other project or standalone thread \"Start a conversation with <the agent>.\""
- id: ontic.web.threads.req.thread_groups
  priority: must
  statement: "/threads draws thread groups as the rail does (ontic.web.shell.req.thread_groups), with `OnticWeb.RailRows.group_tree/1` and `OnticWeb.RailList.grouped/3` over its own rows after the domain focus and the Quiet fold: the top rows of each group in its most urgent row's section with its fold control, name, count and menu, and its fold, Rename and Ungroup work here as in the rail. The page reads the groups when it connects, and the Shell hook reads them again with each new set of rows it puts on the page (`OnticWeb.Live.Shell.put_threads/2`); the rail on this page holds no rows, so it reads no groups."
- id: ontic.web.threads.req.thread_find
  priority: must
  statement: "Find in this thread searches only the open thread's current resume chain. `Ontic.Harness.History.Search.run/3` walks the pages the thread's own reader draws (`OnticWeb.ThreadLive.Thread.window/3`), newest first, and copies nothing into the database. It matches what a person or an agent wrote (ontic.house.req.only_typed_words), prompts without their header, `<ontic-context>` spans or folded screenshot details, and replies. It checks inbox images for annotation prefixes and keeps pasted text searchable. Find reads deliveries at most once per search and reuses them across pages and for entry ids. Transcript search reads deliveries once per session with annotation candidates and skips the lookup otherwise. It skips thinking and tool input and output. Each message counts once regardless of case, and what they type is looked for as typed, also inside a word; opened from a search hit it goes by the search's rule instead (ontic.ontology.req.search_whole_words); a path in a snippet that `Ontic.Tools.Thread.secret?/1` flags reads \"[hidden]\". It stops at 200 matches or after 1.5 seconds and then counts with a plus (\"1 of 200+\"). Each match carries its session id, the cursor of the reader page that holds it, its turn counted back from the newest prompt, the id of the stream entry the thread draws it in (a prompt's from its inbox delivery, as `Entries.prompt_entry_id/1` names it) and a one-line snippet. #thread-find-toggle in More (\"Find in this thread\", the document magnifier, so it never reads as the app's Search, lit while open) opens #thread-find. On the phone Session info also carries #thread-find-phone (\"Find in this thread\") which closes Session info and opens #thread-find. Cmd+F and Ctrl+F open it too in the thread (the `.FindKeys` hook on #thread-find-keys); pressed again while it is open, the browser's own find takes the keys. #thread-find is an opaque canvas bar that hangs under #thread-header inside #thread-top, over the prose, so opening, typing and closing move no line of the thread, at 1440 and 390 px. It holds #thread-find-input (\"Find in this thread\", focused on open), the count in #thread-find-count (\"2 of 14\", \"No matches\", \"Searching\" while the search runs), #thread-find-older (Enter) and #thread-find-newer (Shift+Enter), which wrap, and #thread-find-close; Escape in the field closes it. A query under two characters searches nothing. A search lands on its newest match. Landing on a match whose page the thread has loaded pushes `thread-find:reveal` with its entry id at once; one outside the loaded window, or one the page has dropped to keep its row limit, first loads a window around it in one load that resets the stream (`OnticWeb.ThreadLive.Thread.window_around/3`, req.message_reference), never by repeated Show earlier, and pushes it after. The shared Reveal hook (#thread-find-reveal) brings the entry under the bar, which carries `data-band=\"top\"`, and flashes it only where the browser cannot mark words, and the bar's `.ThreadFind` hook marks the words that matched in that entry as the `thread-find` CSS highlight, canvas on ink, and highlights matches in other loaded messages with turn-flash, including expanded peer and system deliveries. The desktop input spans at most 320 px. Find keeps focus in the field. Find frames the matching message content clear of the avatar column."
- id: ontic.web.threads.req.group_picker
  priority: must
  statement: "Session info carries the thread's group as #session-info-group, a `<.menu>` with no heading of its own, read as Session info opens: each group as a radio item, the thread's own checked, New group, which makes a group named after the thread with the thread inside, its title cut to the 80 characters a group name keeps (a worker's ticket title can run longer), and Remove from group while it sits in one. When the group cannot be made, a flash says so. Picking a group moves the thread there. A chat agent's canonical chat, a project thread, a standalone thread and a worker's thread show the picker; a helper's thread shows none. Each pick broadcasts, so the rail moves the row with no reload."
- id: ontic.web.threads.req.composer_chips
  priority: must
  statement: "A thread's composer holds chips above its field, drawn by the shared `OnticWeb.Components.Controls.composer_chips/1` (#composer-chips) from `Ontic.Composer.Chip` structs (id, kind, label, body, meta) of kind :quote, :file, :diff_line, :element or :page (ontic.web.shell.req.page_snap_handoff), whose meta holds path, from, to, side and sha so a diff view can add one with no change to the component. ThreadLive keeps the chips in its assigns per thread, adds one on `chip-add` and drops one on `chip-remove` by id; each chip shows its label and a one-line detail (a quote's excerpt in quotation marks, a file's size, a diff's first line); a quote wears its author's mark, the agent's `agent_mark/1` or the owner's initials through `who/1`, in place of a kind icon (a quote carried from another thread keeps that agent's mark, and a plain thread's harness, in its meta, never the composer's agent's) and a Remove button that a click, Enter, Space or Backspace works. A draft keeps every distinct chip across reloads. Each quote keeps its first 8 KB, cut at a character. On send, `Ontic.Composer.prefix/1` puts each quote before the text as a Markdown blockquote, under a Markdown link from its label to its reference when it carries one (req.message_diagnose), and each diff line chip as its place and a diff fence, a blank line apart, a file chip goes as an attachment, and the chips the session took leave the composer while one added meanwhile stays. The server pushes each change as `composer:chips`, and the browser's copy comes back through `chip-restore` after a reload or a reconnect, to a thread holding none: a quote or diff line rebuilt through `Chip.new/2`, a file only from the thread's own attachments. Photos, files and quotes share one horizontally scrolling row. Each slot keeps its size through preparation, upload, errors and completion. Progress and Remove stay inside the slot. Live and replayed owner entries with an image fold complete leading page and element annotations behind Show annotation details before clipping visible prose. Text-only pastes stay visible. Escape closes the details before Stop. The disclosure shows the exact sent blocks. The bubble keeps comments and typed prose, and the agent receives the full prompt."
- id: ontic.web.threads.req.composer_quota
  priority: must
  statement: "The desktop header leaves usage to the toolbar. Picking a toolbar ring opens Inspector Usage with that profile marked by an ink bar and scrolled into view, widening the Inspector pin within shell focus if necessary. All visible profiles show their limits immediately. Local and peer threads update countdowns once a minute only while Usage is open, without a shell read. Below 761 px the header has no room for it, so thread More, or a peer thread's Session info, shows one ring (#usage-rings, a full-width Usage row) for the running harness and profile among visible profiles, falling back to the profile closest to a default limit by Pace. A dot and accessible label flag another visible profile near or at its limit. A tap opens Usage with all visible profiles. Peer threads label the focused readings as Usage on this machine. A pending local read populates the peer thread after navigation. Opening peer Usage refreshes expired readings or readings at least a minute old. On desktop the open peer Inspector reserves space beside the thread and composer. A thread's composer carries one quota gauge (#composer-quota, data-level, aria-haspopup dialog) (#composer-quota-slot) right after #composer-switch, or in the card's row where a thread has no switches, for the running profile in the selected usage domain or a warning profile of its harness there, when one of that profile's default windows is near its limit or used up, or its 7d window is ahead of pace (Ontic.Usage.Pace.warns?/1); a 5h window ahead of pace never shows it. ThreadLive reads it with start_async after the picker loads (Ontic.Usage.windows/1 shared with header rings and Inspector Usage; an open thread refreshes at the earliest future reset and re-reads when opening Usage on stale data. When the read after a reset fails, it reads once more, 65 seconds later, and then not again before the next reset. For resets more than 24 hours away, the thread checks again every 24 hours until it can schedule the reset. Follow thread takes the project domain then the running domain. When the project and running profile differ in domain, the gauge follows a warning on the same harness in the project domain. Otherwise a missing reading never substitutes another profile in Follow thread. Personal, Work or All pins the view across thread patches until Follow thread. The ring keeps the outer window label and near-limit teeth inside it. A ring opens that profile with used and elapsed shares, delta, reset and a link to /usage), so no mount waits on agent-usage; a move to another harness or profile drops the old gauge and its headroom before the new read lands, and a read that fails shows none. The gauge is `Controls.quota_meter/1` for the window closest to its limit, a mini bar with the share and the window ('81% 7d'), in ink near a limit or ahead of pace and stuck-ink once used up ('100% 5h'), never orange, never a sentence and never a toast, with its words at every width, save that on a phone tools row under 26rem it reads its share alone, so the model's name stays whole beside it, its aria-label and sheet still naming the window. It takes no height of its own: on the desk it sits on the switches' row, and on the phone it shares the one tools row under the field with them, where it shows the share and the window without the bar, which waits in its sheet, and gives way before the model's short name; under 21rem the effort beside it draws its barbell alone too. It has no dismiss: no line sits above the field and nothing hides it. A tap opens #composer-quota-sheet, a browser-held `<.sheet width={:panel}>` that on the desk follows #composer-quota-anchor, a mark at the card's top edge under the gauge's left edge, so it opens a gap above the whole card as the model and effort menus do, never over the field: the profile's <.profile_tag>, a `quota_meter/1` per default window (a w-16 bar with its pace tick at the share of the window gone, also once used up, the share, the window and 'Resets ' with an Ontic.Stamp.stamp/2 time), then, when another profile of the thread's harness that is signed in (the model switch's pairs) has more headroom, one row per such profile, roomiest first (`Quota.roomier/4`), with its tag and what it has left ('88% left'), whose tap sends pick_model as the model switch's Profile group does and closes the sheet, and Open Usage, a link to /usage. The model switch's Profile group still lists the harness's profiles with the most headroom first, each with what it has left. The quota_acks table stays, and the composer no longer reads or writes it. Shell focus limits which profiles can contribute warnings and headroom."
- id: ontic.web.threads.req.session_info_usage
  priority: must
  statement: "Session info carries a Usage row (#session-info-usage) for the thread's session: '412k in, 38k out, $1.24' (#session-info-usage-line, SessionComponents.usage/1 and cost/1 over the session in assigns, so the mount adds no query; opening Session info, and the session going idle while it is open, read the session row again, so the line holds every finished turn), a tap disclosure Show breakdown (#session-info-usage-toggle, Controls.disclosure_button/1 with aria-expanded and aria-controls) that shows uncached input, cache read, cache write and output (#session-info-usage-breakdown), never a hover title, and, on a session that continued another, a tertiary Whole thread (#session-info-whole) whose tap reads OnticWeb.ThreadLive.Thread.whole_usage/1 once, a recursive statement over the session and every session it continued through handoffs and resumes, and reads 'Whole thread, 2 sessions: 422k in, 40k out, $1.74' (#session-info-whole-line). The usage stays out of the thread header."
- id: ontic.web.threads.req.selection_quote
  priority: must
  statement: "Text the owner selects inside one message of the thread, an agent's reply or their own bubble, shows Quote in the bar beside the selection (#selection-bar, ontic.web.shell.req.selection_comment), beside Comment. A tap sends `ontic:quote`, and the `.SelectionQuote` hook on #dock-band adds a :quote chip labeled with the agent's name, or You for their own words, holding the selected text and who wrote it (`by`, agent or owner), clears the selection and focuses #composer-input. No key quotes, and a selection that spans two messages or leaves the thread, or a page whose composer takes no chips, shows no Quote. A quote attributed to owner belongs to the signed-in user. History also counts turns an older release stored under the owner's old tag (ontic.access.req.owner_spellings) when locating the selection."
- id: ontic.web.threads.req.file_attachments
  priority: must
  statement: "Beside images, the composer takes a file of any type and any size from the picker (Attach images or files), a drop and the clipboard, through a second upload, `:files`, with no limit per file or per message on upload, draft restore or send; images keep their own upload and `Ontic.Attachments.put/4`. `OnticWeb.UploadWriter` writes the upload to a temp file in 1 MB chunks and hashes each as it arrives, ends the upload in words when the disk is full, and never holds the file in memory. An empty file reads Empty file in its slot and attaches nothing. A file for a thread that sleeps is kept for the session its first message starts, so an agent with no project on a work login takes it too. Files cross their own socket at /live/uploads, which negotiates no compression, so a repetitive file never trips the guard against a frame that inflates more than 25 times, which /live keeps. `Ontic.Attachments.put_file/4` moves that file under its SHA-256 and its own extension in the thread and domain's folder, with the `{domain}-{thread}-` id prefix, keeping the name it was attached with. The store follows no symlink, to a file or to the thread's or domain's folder. Its bytes decide what it is, never its name: a PDF by `%PDF-`, text when it is valid UTF-8 with no NUL byte, source code and HTML included, and otherwise the type its extension names, which is never an image type. Text of up to 2 MB goes through `Ontic.Secrets` first: a finding is replaced before the file is stored and its chip reads Secrets removed, and a scan that fails attaches nothing. The chip of a PDF, of longer text and of any other file reads its size and Not scanned, titled Not checked for secrets, and while a PDF is attached and the thread runs on a harness other than Claude a line under the chips reads \"Only Claude reads PDFs. Switch to Claude, or attach the text instead.\" `Ontic.Harness.Command.images/1` hands only PNG, JPEG, GIF and WebP to a harness as image input, and `Command.text/1` adds an \"Attached file (<name>): <path>\" line for every other attachment on all four harnesses, with control characters in the name read as spaces. The inbox keeps pictures under images and other files under files, so a release from before files ignores what it cannot draw. Their bubble shows each file as its name that downloads it. /files/a/<id> sends the file from disk, text as text/plain and any other as application/octet-stream, a picture attached as a file included, each with Content-Disposition attachment under its name, nosniff and the sandbox CSP."
- id: ontic.web.threads.req.mid_sentence_skills
  priority: must
  statement: "The slash menu also opens mid-sentence (Surfaces.combobox/1 with `anywhere` and `sigils`: / and $ on a Codex thread, / on the others) on the word that ends at the caret when it starts with a sigil after a space or a line break and a letter follows: \"please run /boa\" lists the harness's own skills and commands that match, never a built-in or Ontic's own, which act only at the start. Mid-sentence it opens only once something matches, so /tmp, /Users/example or $100 never flash an empty list, and it stays shut inside inline code, an open fence or an IME composition. A pick replaces only that word with the sigil they typed, the name and a space, keeping the text before and after it. At the start of the field the menu works as before, opening on the bare sigil."
- id: ontic.web.threads.req.paste_fold
  priority: must
  statement: "Pasting 32,768 bytes of text or more into #composer-input puts nothing in the field: the `.Composer` hook uploads it as pasted.txt through the `:files` upload, and it shows as a file chip with its size and Remove. A shorter paste lands in the field as typed text."
- id: ontic.web.threads.req.side_chat
  priority: must
  statement: "`/btw <question>` in a canonical chat's composer (the chief of staff's, a PM's), or a project or standalone thread's, opens the side chat drawer (#side-chat, `OnticWeb.Components.SideChatComponents`) and asks it there (ontic.runtime.session.req.side_chat); bare `/btw` opens the drawer empty. ThreadLive's send handler takes `/btw` first, before the launch queue, so it never becomes a bubble, a turn or a launch, and the composer clears. The slash menu lists `/btw` among Ontic's commands. On the desk the drawer slides over the page from the right; on the phone it is a sheet over the thread at the 64 percent detent. It lists each question with its answer as it streams, takes follow-up questions in its own field (#side-chat-form), which empties once the side chat takes each one (`side:asked`), and closes with #side-chat-close, which ends the side chat. One question runs at a time: a `/btw` while the side chat still answers keeps the composer's text and reads \"The side chat is still answering. Ask again once it is done.\" Reopening the thread while its side chat runs, after a reload or a phone lock, opens the drawer again. The page holds the drawer's view in an assign that exists only once a side chat shows, so a page that never opens one, Home included, carries no assign for it, and opening a side chat on a canonical chat changes no agent row. In a worker's or a helper's thread `/btw` reads \"Side chats do not open on worker or helper threads. Remove /btw to send here, or ask in an agent chat or project thread.\" A side chat whose start failed shows the failure through `<.failure>` with Ask Operator; a start a rule refused reads as `<.refusal>` naming the rule. Follow-ups use the shared compact composer with its own field and send event. When the side chat can take another question, Enter submits on desktop and iPad above 760 px. Return adds a line where html carries data-phone-keys, the main composer's test. Shift+Enter adds a line. Cmd+Enter and Ctrl+Enter submit everywhere. Alt+Enter never submits. The field ignores shortcuts during composition (isComposing or keyCode 229) and clears when the side chat accepts the question."
- id: ontic.web.threads.req.settle_snooze
  priority: must
  statement: "A project or standalone thread and an agent's own chat (Ontic.Agents.tuckable?/1) carry Settle and Snooze in More and in the page's right-click menu (req.thread_section), and as one menu, #thread-snooze-phone, a labeled button in Session info on the phone. It holds Settle thread or Bring thread back, Wake thread now while it is snoozed, and under Snooze until: In 1 hour, Tomorrow at 9 AM, Next Monday at 9 AM (this machine's zone) and Pick a time, which opens a sheet with a date and time field. Workers, helpers, archived threads and Plain show none. The line under the title carries a text `<.lamp>`, #thread-tucked: done's check and Settled, or quiet's ring and \"Snoozed until <stamp>\", which on the phone wraps to its own line rather than squeezing the agent's name. The phone's trigger swaps its icon to a check while settled and a clock while snoozed, with a label that names the state, and reads Settled or \"Snoozed until <stamp>\". Settling ends a snooze and snoozing ends a settle. A settled thread, or one snoozed until a time still ahead, leaves the rail's groups, /threads and Home's agents (`Ontic.Agents.Presence.threads/1`) while its presence is neither waiting nor stuck, a read-time rule on the threads read that adds no query; a hold always shows it, a stuck end shows it unless the owner settled the thread after that end (a merged PR's settle or an agent's never counts as theirs), and a snooze that runs out shows it on the next read. The rail and /threads keep them behind two folded lines after their sections, Snoozed (#rail-snoozed) and Older & settled (#rail-older), ontic.web.shell.req.put_away: folded they read only counts, and opened (#rail-snoozed-toggle, #rail-older-toggle) each lists its threads, a chat agent's canonical chat included (ontic.runtime.session.req.chat_settle_snooze), as thread rows (`Ontic.Agents.Presence.tucked/1`). A folded line draws no row, not even the open thread's; opened, it lists a settled or snoozed thread that is open, project or standalone, lit as the one current entry, and never under its PM's row. A settle, snooze or wake from anywhere (a PR merge, the snooze's wake, another tab) reaches the open thread page on `Ontic.Threads.topic/1`, which reads the thread again."
- id: ontic.web.threads.req.thread_section
  priority: must
  statement: "The open thread is put away from inside, with the words, the order and the cases of its row's menu on the left rail (ThreadComponents.tuck_items/3): Pin to top or Unpin, which leaves the thread open, Settle thread or Bring thread back, Wake thread now while it is snoozed, Snooze until with In 1 hour, Tomorrow, Next Monday and Pick a time, and Archive thread for a thread with a record. A right click in the thread's window, anywhere but on a message, a text field, selected text or the left rail, opens #page-ctx-menu with them above the hairline before Annotate page. A message keeps its own menu. More on the desk and the phone holds the same in #thread-section, right above Annotate page, with the snooze times behind Snooze until (#thread-snooze), and sends a pick once it has closed. An agent's own chat, a lead's included, has them without Archive (Ontic.Agents.tuckable?/1); a worker, a helper, an archived thread and Plain have none. An agent's chat that changes anywhere shows it on its open page. On a linked machine's thread they are the acts of req.thread_acts, and for an agent's chat chat_settle, chat_unsettle, chat_snooze and chat_wake, which answer the chat's times, and its pin goes the way of its row's (ontic.web.shell.req.linked_rows); a machine that does not know them runs an older Ontic, and the page says so. The page and the stream carry them as chat."
- id: ontic.web.threads.req.settle_inbox_zero
  priority: must
  statement: "Settling or snoozing the thread that is open, from its header's menu or the rail's menu on its row, takes the owner to Home in the same socket (a patch to /, so the toast survives) with an Undo toast that names the thread they left, \"Settled “<title>”.\" or \"Snoozed “<title>” until <stamp>.\", whose Undo carries the thread's path (`OnticWeb.Live.Shell.undo_flash/4`): the Shell hook's shell_unsettle or shell_wake restores the thread and goes back to /chat/<slug>. A snooze from the header moves only once its time is picked, and a time already past keeps them on the thread with the refusal. A settle or snooze of another thread from the rail keeps them on their page with Undo alone, and another tab open on the settled thread reads the change on its topic and stays where it is."
- id: ontic.web.threads.req.entity_links
  priority: must
  statement: "Sessions and helpers use the project domain and space first, then the stored session domain when no project supplies one. Evidence omits hidden sources including descriptions, copy values and accessible labels. Unknown references remain copyable. `OnticWeb.Markdown.parts/2` with `entities: %{slug => :project | :agent}` turns Ontic's own things in an agent's prose into `{:entity, kind, key, label, i}` parts, outside fences, links and headings. A link whose destination is exactly `/projects/<slug>`, `/agents/<slug>`, `/chat/<slug or thread id>` or `/sessions/<session id>` (a slug of a-z, 0-9 and dashes, at most 63 characters; no query, fragment, dot, percent, backslash, uppercase letter, second slash or trailing slash) becomes one and never an `<a>`, so agent text never writes an href. `OnticWeb.PageLinks` adds, as `{:page, href}`, the main pages (/artifacts, /prs, /tickets and /workers with the filters their address holds, and /schedules, /threads, /projects, /agents, /sessions, /usage, /memory and /evals), a shown image at /files/a/<id> and a linked machine's /instances/<name>/chat, /projects and /sessions pages, each address built again from its checked parts. A path that reads as a page of Ontic and is none, or names a thing the page does not know, shows its words with the path beside them in brackets, and a file's path on disk its words alone. In a linked thread and a linked session every link means that machine: its project, thread and session open under /instances/<name>, its artifact as `item=<name>--<key>`, its lists narrowed to it where they can be, and a page of it that this machine cannot show is no link. No bare slug links there. A slug the vocabulary holds becomes one at its first mention in the reply, across every block of a streaming reply: bare in the text only when it has a dash or a digit (northwind-cedar, triage-pm), and any slug, one-word ones such as forge or triage included, when it is the whole of a bold run or of inline code; later mentions read as written. A UUID becomes `{:uuid_ref, id, html, i}`, `html` the shortened copy reference it reads as for an id the page does not know. The scan is pure, uses a bounded word pattern and a map lookup, and a forged slot in agent text stays escaped text. `OnticWeb.Entities` filters cached links by domain and space focus whenever focus changes, in prose and Sources. Helper session IDs open /chat/<id> with their title or model label. It builds the vocabulary for the owner across both domains: every project and every chat agent but the plain one, a project winning a shared slug, read in one query once per ThreadLive socket and session reader page, and looks up each thread and session a reply links or names by id a table at a time. `ThreadComponents.entity_ref/1` draws them in the thread, the session reader and council answers: a project as the words written after its glyph and an agent after its 14 px mark, each as its name when the words are its bare slug (triage reads as Support triage), in semibold ink over a hairline that turns ink on hover or focus, with no fill; a thread or session as a chip with its agent's mark and presence ring, its title, a text lamp while it waits on the owner or is stuck, and \"ended\" with the time through `Ontic.Stamp.at/2` for a session that ended. Every one is a `<.link navigate>` (data-phx-link redirect), never a new tab, with the same tap field on the phone as a ticket chip (ontic.web.threads.req.ticket_chips), and a slug the page does not know reads as its words alone. A right click on one puts Open <name> first in #msg-ctx-menu. The copy group follows the message actions and begins with Copy link (the page's whole address, as the owner's browser reaches it) and, for a thread or session, Copy id. The browser names the link by its href and the menu offers those items only for a link the page drew. While the turn runs, the menu shows the link's items above Annotate page."
- id: ontic.web.threads.req.remember
  priority: must
  statement: "`/remember` and one sentence in a thread's composer keeps it as the person's own (ontic.ontology.req.remember) for the thread's project, or for all projects in a chat without one. A leading `decision:`, `rule:` or `trap:` names its kind, and without one it is a rule. #memory-receipt shows the kind and the sentence with Undo, which takes back that one change, and no Undo when the sentence was known already. It never reaches the session. Without a sentence, with attachments or with a secret, nothing is kept and the composer says why. Only the composer runs `/remember` and `/decide`: in a message from an agent or any other sender they are text, and the message arrives whole with its sender. The slash menu lists `/remember` with the tag Ontic. A harness command or skill named like one of Ontic's own keeps its row, which says that it runs from inside a sentence."
- id: ontic.web.threads.req.message_menu
  priority: must
  statement: "In a project thread the owner can use Make decision or /decide. Make decision cites the selected message’s session and turn. Without a thread the prompt menu omits that action. Capture ignores surrounding whitespace. A direct choice such as “We’re going with Postgres” records the owner message as evidence on successful send. A single collapsed receipt offers See effects and Undo. Speculation opens no prompt. A right click on the owner's prompt or a finished reply in #entries opens #msg-ctx-menu at the pointer through one listener on the page; text selected in the message, or Shift, keeps the browser's menu, and a turn still running has none. A finished reply's copy row carries a More actions icon button that opens the same menu under it, for touch and the keyboard, lights ink while the menu is open (aria-expanded) and sits 44 px from Copy on the phone, so their tap rings never overlap. ThreadLive holds `msg_ctx` and `forward_msg`, nil until they open them. Copy and Quote use the original prompt from `long_prompts` for clipped or folded messages, including captionless screenshots. Quote keeps its usual 8 KB limit. The menu offers Quote in reply, a quote chip with focus in #composer-input; Copy message, the whole prompt or the reply's copy text, with a Copied toast; Copy reference once the message has a turn (req.message_reference); Send to another agent; Ask in side chat on a chat thread, which puts `/btw Regarding \"<first 120 characters>\": ` ahead of their draft; and, on a message whose session is known, Ask Operator about this, which hands the message to the Operator's composer (req.message_diagnose). Send to another agent opens #forward-message-sheet: the quote, a field that filters, a listbox of the chief of staff and each chat agent and open project or standalone thread the rail lists with its mark and domain tag (a work-only host lists no personal one), and from the linked machines' snapshots each lead and each open thread but no worker, in a domain the link allows or of a project shared with this machine (ontic.access.req.shared_project), whose lead is listed also while it is settled, with its machine's name; leads come first, the filter finds a thread by its name or its machine, and a machine out of reach, or on an Ontic too old to show a quote on its composer, is one row that is off and says why, also found by its threads' names; the picked one lit by `current_bar/1`'s ink bar (aria-selected), never an ink fill, a turn text lamp reading Crosses from Personal to Work when the pick does, and a note. Open sends nothing: it adds the quote chip to the target's composer, puts the note in its field and opens the target, where they send it themselves. The More actions button adds about 600 bytes and two nodes to each finished reply, 6,032 bytes and 20 main nodes on the stored-thread budget fixture, and lighting it from aria-expanded with the phone gap about 200 bytes more, 1,840 on the subagent page."
- id: ontic.web.threads.req.message_reference
  priority: must
  statement: "Each prompt and reply keeps the session it arrived under on the page (`msg_refs` for prompts, `:session` on a run), the live session's, else the history window's, so after a harness switch on an open page an older message still names the session that ran it. Opening #msg-ctx-menu on one resolves its turn through `OnticWeb.ThreadLive.Thread.turn_ref/3`: among that session and the sessions it resumed by id, a reply belongs to the newest turn started by its turn's end, a stored prompt to the newest turn the owner or a sender started by the millisecond the harness stamped it, and a prompt sent on the page to the turn its inbox row went out in (none while it waits), with no time window, which names the session that actually ran it and the turn's seq there, the number the session reader shows (`#t-<seq>`); with no session kept the menu falls back to the live session, else the thread's newest. Copy reference (#msg-ctx-reference), right after Copy message, copies `/chat/<thread>?turn=<seq>&session=<id>` behind the address the owner's browser is on, so it opens in another tab, app or device that reaches it, with a \"Copied reference\" toast; Copy link in the thread's More (#thread-copy-link) copies the thread's own address the same way; a prompt whose turn has not started has none. ThreadLive reads ?turn= (and the optional &session=, else the window's session) on mount and on a patch: a turn in the window's session or a session it resumed lands on the prompt that opened it (stored prompts carry their place among the prompts, as runs do), or its run when it has none, through the one Reveal hook (#thread-turn-reveal, `thread-turn:reveal`), which scrolls it under the header, so its answer shows, measures again on arrival, because rows get their real height only as they come near, and focuses and flashes the ring of their prompt's bubble, never the full-width row; while such a window is open the thread keeps the place it had before, so it opens there again without the link; an earlier page loaded with Show earlier keeps the session of the window it came from, so after a harness switch its messages still name the old session; a turn outside the loaded window, or one the page has dropped to keep its row limit, loads a window around it once (`OnticWeb.ThreadLive.Thread.window_around/3`: ten turns on each side, or as many fewer as it takes to stay under the limit, and one long turn stays whole) and then lands; a turn of a session the thread no longer reads opens the session reader at `/sessions/<id>#t-<seq>`; an unknown turn says \"That turn is not in this thread's history.\""
- id: ontic.web.threads.req.message_diagnose
  priority: must
  statement: "Ask Operator about this on a message sends nothing and quotes no ledger: it adds the message as a quote chip to the Operator's composer, wearing its author's mark (the agent's, a plain thread's harness, or the owner's initials), labelled with the author, the time through `Ontic.Stamp.at/2` and the thread, time first so a cut label keeps it (\"Claude at 02:42 in Release prep\"), and carrying its reference (req.message_reference), or `/sessions/<id>` when it has no turn, leaves the field empty and opens /chat/operator, where the owner adds their question and sends it themselves, and the session that send starts runs free (ontic.web.shell.req.diagnose_run_free). A failure's Ask Operator keeps sending its brief (ontic.web.shell.req.diagnose_thread)."
- id: ontic.web.threads.req.wake_quiet
  priority: must
  statement: "A turn that background work woke opens with the agent's head line and no bubble, live and after a reload: a stored wake (`%{wake: summary}`) starts its turn in `Entries.stored/2` without a `:you` entry, so stored prompts line up with the session's turn numbers, and no page shows `<task-notification>` XML."
- id: ontic.web.threads.req.notices_together
  priority: must
  statement: "Notices that ran as one turn (ontic.runtime.session.req.notices_together) draw as a quiet line, \"3 notices in one turn\", and below it one sent message for each notice with its own sender, live and after a reload under the same ids. Find lands on the notice that holds the words."
- id: ontic.web.threads.req.subagent_model
  priority: must
  statement: "A subagent's model and effort read as the harness's picker words them (`Marks.model_words/3`: \"Haiku 5.5\", \"GPT-6.2 Sol, High\"; `Models.label/1` reads a full Claude id such as claude-haiku-5-5 as \"Claude Haiku 5.5\"): after its type in the live strip and in its Evidence row, on the desk only, and second in its drawer's facts on every width. The transcript drawer uses the parent's mark and puts the model and effort in a quiet badge."
- id: ontic.web.threads.req.compact_divider
  priority: must
  statement: "Where the harness compacted the context the thread draws a divider in the switch divider's shape with graphite hairlines: the arrows-in icon, \"Context compacted\", the tokens before and after (\"182k → 24k\", or before alone) and the time. With a Claude summary its words are a tertiary button with a chevron that patches ?compact=<uuid>, which opens the summary in a drawer (`ThreadComponents.compact_drawer/1`, desk :drawer, the 92 percent detent on the phone) titled \"Context compacted\" with what caused it (an automatic one names Claude with `<.harness_name>`), when, and the tokens before and after, then the summary as the thread's prose, read on open from the session's storage only; with none, as on Codex, the divider is a separator that opens nothing."
- id: ontic.web.threads.req.question_card
  priority: must
  statement: "An agent's question (Claude's AskUserQuestion, Codex's requestUserInput) waits as a `:question` hold, a kind of its own so no path that allows a call answers it, and shows as one card in the ask's family (`ObjectComponents.question_object/1`): the tray \"Answer a question\" or \"Answer N questions\" with the Your call lamp while it waits, and once settled the tray names what was asked (the one question's header, \"Question\", or \"N questions\"), who asked and when, then each question as a fieldset with its header, its words, \"Pick any\" for a pick-any one, its options joined in one `Controls.choice_list/1` box whose last row on a card with several questions, Something else, is a field for their own words when the agent takes them, and a password field for a secret answer with \"Goes to the agent only. Ontic does not keep it.\". Under them stands the field for their own words (ontic.attention.own_words), which on a card with one question takes the place of Something else. Dismiss and Submit answers close it; Submit stays off with \"Answer each question to send.\", or \"Pick an answer or write one.\" for one question, until every question has an answer, and reads Send as my answer while there are words and no pick. Their answers reach the harness first and the hold keeps those that are not secret; settled, the card reads its answers as rows (a secret one \"Hidden\") and when, or that they dismissed it, or that the turn ended first. Home's Waiting on you reads the first question, with \"(and N more)\" when more follow, beside an Answer link to its thread with the question pinned. Its card there, open in the row's place, takes the answer as in the thread and has Open thread too, for a question of this machine and of a linked one. An answer given in one place closes the card in every other. The dialog behind a thread row's orange count draws the same card and takes the answers (ontic.web.shell.req.quick_act)."
- id: ontic.web.threads.req.delegated_holds_queue
  priority: must
  statement: "On a PM thread, `#delegations-bar` renders delegated workers' pending holds inline in `#delegations-queue` directly above the composer (collapsible through `toggle_delegations_queue`) with worker attribution linking to `/chat/<ticket_ref>`, hold refs, bounded command previews with a `Full command` disclosure when truncated, and one-click Deny, Allow for session when offered, Approve or Allow once, and decision option buttons following STYLE.md button intents. `ThreadLive` handles `approve_hold`, `allow_session_hold`, `deny_hold`, and `answer_decision_ask` and refreshes both the trust state and worker start cards on actions and ledger updates. `ThreadTrustComponents.worker_entry_card/1` never emits a competing scroll-up pending pill (`data-pill` or `data-status=\"pending\"`). Inspector Work constrains its drawer grids with `grid-cols-1 min-w-0`, compact five-column tracks, truncated worker refs, and inline hold strips; Inspector Ledger attributes delegated holds to their owning worker (including holds opened on an earlier session of the worker), condenses cwd paths, avoids `line-clamp-* block` CSS collisions, and keeps `Deny` and turn-irreversible `Approve` controls visible."
- id: ontic.web.threads.req.inspector_context_and_continuity
  priority: must
  statement: "Clicking the `Context` tab in `#thread-inspector` renders `OnticWeb.Components.ThreadContextComponents.inspector_context/1` inside the 360px Inspector drawer (`grid-cols-1 min-w-0`) rather than closing the Inspector to open Session info. The Context tab reads live state from `Ontic.Context.Snapshot.build/2` and `Ontic.Autonomy.effective/2`: a prominent `Fresh session (keep memory)` button dispatching `rotate_session`, an effective Autonomy strip showing direct grants versus Ask first with a link to project or agent settings, and grouped `Carries across sessions` sections for the latest session checkpoint (summary, open loops, watch findings), standing facts with inline Confirm and Retract actions, open commitments with 24-hour `Ontic.Stamp` due timestamps, active watched PRs, standing watches and routines, live or blocked workers, and MCP health. `ThreadLive`'s `rotate_session` handler, the stale-version banner (`#thread-version-restart`), `context_headroom/1` (`#headroom-rotate-session`, anchored to `#context-headroom-anchor` above `#composer-card` with its own phone row), `session_info/1` (`#session-rotate` alongside `#session-info-back` returning to Context and separated from destructive `#end-session` labelled `End and stop watches`, with aligned `Whole thread` action and no duplicate Restart button), and Rail Handoff all call `Ontic.Runtime.rotate_session/2` so active watches, PR watches, and inbox state are preserved across session rotation. Handed-off sessions (`handoff_from_id`) render a calm `<.continuity_divider>` inside `#entries` placed at the handoff seam by `OnticWeb.ThreadLive.Entries.place_continuity/3` summarizing carried counts with a `View memory` button opening Inspector Context. `OnticWeb.Live.Shell` forwards matching local `{:thread_changed, key}` presence announcements to `ThreadLive`, and `ThreadLive` auto-attaches any open local thread (including one viewing a `:handed_off` session) whenever a new live session starts for that thread key (watch wake, PR watch wake, routine/schedule wake, flow wake, peer message, or another tab), immediately clearing stale next-message handoff notices, updating header presence, subscribing to the new session stream, placing `<.continuity_divider>` at the handoff seam, buffering in-flight sends until history loads to preserve chronological order, and refreshing the open Inspector `Context` snapshot live on session, watch, PR watch, schedule, commitment, worker, and ledger updates. `#thread-col` inside `#thread-cols` never carries `min-h-full`, `thread_header/1` hides the guard middot on phone, Inspector Ledger keeps `Watch PR` visible even when non-empty with zero PR watches and launches `WatchPrSheet` with `desk={:dialog}` alongside Project Work, `OnticWeb.Inspector.usage/1` deduplicates identical limit/window labels, and Rail and Thread tuck menus format preset clock times in 24-hour `Ontic.Stamp` notation."
- id: ontic.web.threads.req.cockpit_flows_and_peek
  priority: must
  statement: "`ThreadLive` eagerly computes effective autonomy via `Ontic.Autonomy.effective/2` on `open/2` without extra database queries and renders `#thread-autonomy-pill` in `ThreadComponents.thread_header/1` (`ThreadGuard.autonomy_pill/2`) opening Inspector directly to `tab=\"context\"`. `ThreadLive` subscribes to `Ontic.Flows.topic/0` and upgrades `#delegations-bar` above `#composer-card` to an opaque `bg-raised` Execution Strip (hidden when zero active items) displaying active `Ontic.Flows` runs (with `FlowComponents.flow_mini_svg/1`, stage progress, elapsed clock, `Inspect`, and one-click `Cancel`), delegated workers (stage label, `<.instance_tag>`, elapsed clock, and one-click `Peek`), helpers, and inline blocked hold unblock controls. Inspector `Work` renders active and recent thread flows in `#inspector-flows` via `FlowComponents.flow_stage_pipeline/1` (pure `var(--o-*)` SVG fan-out/fan-in rails, `<.harness_mark>`, attempt count, elapsed clock, `<.lamp variant={:text}>`, the lines of ontic.workers.req.flow_lines, click-to-expand secret-screened output, `<.failure>` with Ask Operator on error, helper thread link, and one-click `Cancel flow`). Clicking `Peek` from the Execution Strip, `worker_entry_card/1`, or Inspector `Work` opens `WorkerPeekDrawer.drawer/1` (`#worker-peek-drawer`, 360px `<.sheet desk={:drawer}>` with `grid-cols-1 min-w-0` and zero layout shift on `#thread-col`), reading `Ontic.Runtime.info/1` and subscribing to `Ontic.Runtime.Session.topic(session_id)` while open to stream latest tool calls, live prose tail, compact 5-stop track, inline pending holds, `Open full thread`, and `Stop`. On the phone Inspector is a bottom sheet with detents [:medium, :large] whose head is its tabs (Activity, Ledger, Context, Usage), its title row kept for screen readers (docs/design/STYLE.md, Phone sheets). `#inspector-toggle` and `#ledger-attention` name `#thread-inspector-opening`, a stand-in that reads no assigns (`OnticWeb.Inspector.opening/1`), as JS.push's loading target, so it shows on the tap and `#thread-inspector` takes its place when the server renders it. A worker opened from Activity pushes inside the sheet with a Back row (`#inspector-back-row`, data-sheet-step, around `#inspector-back`, Activity) in the tabs' place, which owns its own history entry, and Peek opened over the open Inspector pushes inside it with Back (`#worker-peek-back`) and a Close that closes both (`#worker-peek-close-all`), drawing no second scrim."
- id: ontic.web.threads.req.activity_own_workers
  priority: must
  statement: "The Workers list of Activity, the number beside it and the workers in the bar above the message box hold the workers that this conversation started, by the sidebar's rule: the thread of the session that started the worker, else the agent's own chat, and for a helper's worker the conversation that asked the helper. A thread shows no worker of another thread of the same agent, and an agent's own chat shows those it started itself. The Ledger still asks about every worker of the agent and the project."
- id: ontic.web.threads.req.activity_linked_workers
  priority: must
  statement: "Activity lists every worker that the thread started on a linked machine and that is not over (`OnticWeb.ThreadLive.LinkedWorkers.of_thread/1`), under the same start as the sidebar (`Ontic.Fleet.Starters.of/1`) and from the lists those machines sent last, so it asks no machine. Each row (`#insp-worker-<machine>--<ref>`) has the machine's tag, the state and the harness, and opens the worker's thread there. It has no Peek. A queued, starting, running or waiting one stands with the active workers and the number beside Activity counts it. An idle one stands under Idle and does not count. When its machine is out of reach it stands under Offline (`#inspector-offline-workers`) with when it was last heard, and does not count. Number and list come from one read and change together when a machine's list arrives."
- id: ontic.web.threads.req.activity_runs_on
  priority: must
  statement: "On a PM thread each worker row in Inspector Work (`#insp-worker-<ref>`) says where the worker runs: its harness's mark in the row's harness column (`<.harness_slot>`, before Peek and Go, so the marks line up down the right edge), and under its title a quiet line with its state and its model's one word (`Marks.model_word/2`: \"Working · Opus\", \"Queued · Astra\", and \"Grok 4.7\" where the word would only repeat the harness), at every width. Screen readers hear \"Working, Opus, Claude\". The worker card the row opens (`worker_entry_card/1`, `#insp-worker-card-<ref>-runs`) and Peek (`#worker-peek-runs-<ref>`) read the whole `<.runs_on>` line: harness, model and effort, and profile with its domain. Every worker view `ThreadGuard` builds carries `runs_on` (`ThreadGuard.attach_worker_runs/1`), read from its session when the worker's row names that session or says it started (`WorkerComponents.session_runs?/1`), and otherwise from the worker's own pick filled in from the Worker template. Retry clears the row's session, so a worker queued, starting or failing to launch after Retry on another harness or profile reads its new pick on the next refresh, and Ledger hold rows read the same harness. A chat thread follows `Ontic.Workers.Server.topic/0` while open and redraws its Activity when one of its own workers' activity arrives, so a retried worker's row moves from Starting to Working without a Ledger write. Activity counts only active workers: queued, starting, running or waiting on the owner (`ThreadGuard.active_worker?/1`). An idle worker, whose turn ended, stays listed after the active rows under an Idle heading (#inspector-idle-workers) and reads PR open while it has a PR, Merged once its PR merged, else Idle (`WorkerComponents.idle_word/1`); the thread header's Activity count and its PM's rail row (`delegated_count`, \"N workers\") leave it out, and it no longer keeps its PM Working. Home's guard line counts the same active workers (`ThreadGuard.home_guard_summary/1`): an idle session counts only while it holds a pending ask or tool hold. A PM whose own workers are all idle shows its project's active workers on its rail row. Each row ends in fixed columns: the harness slot, Peek (an eye icon button, #insp-worker-<ref>-peek, opening the Peek drawer) and Go (an arrow icon button, #insp-worker-<ref>-go, linking to /chat/<ref>), each with an aria-label and a tooltip, so the rows line up. Peek names no machine for a chat's own workers, which run on this one."
```

```spec-scenarios
- id: ontic.web.threads.scenario.phone_return_and_composition
  covers:
    - ontic.web.threads.req.composer_keys_and_draft
  given:
    - "a phone with a draft and a desk keyboard composing text"
  when:
    - "the phone presses Return then taps Send, and the desk emits keydown with keyCode 229"
  then:
    - "the phone adds a line before the tap and sends once on the tap, and the desk sends nothing during composition"
- id: ontic.web.threads.scenario.send_during_turn_on_phone
  covers:
    - ontic.web.threads.req.stop_redirects
  given:
    - "a running turn with an empty composer"
  when:
    - "the owner types the next question and taps Send"
  then:
    - "Stop gives way to Send while the draft has text, the message queues, and the empty composer shows Stop again"
- id: ontic.web.threads.scenario.resend_unanswered
  covers:
    - ontic.web.threads.req.message_once
  given:
    - "a socket drops before the server acknowledges a send that still occupies the field"
  when:
    - "the socket reconnects to the same thread"
  then:
    - "the composer retries that id and text once, the harness receives one prompt, and one bubble shows after reload"
    - "if the owner edited the draft after sending, or the composer received a refusal, the composer keeps the text and sends nothing on reconnect"
- id: ontic.web.threads.scenario.resume_stale_socket
  covers:
    - ontic.web.threads.req.honest_connection
  given:
    - "the phone was locked for at least five seconds and its old socket still appears open"
  when:
    - "the owner unlocks it and the socket fails to answer the ping within two seconds"
  then:
    - "the page retries the connection, and the banner follows its normal grace"
- id: ontic.web.threads.scenario.hidden_output_stays_unseen
  covers:
    - ontic.web.threads.req.seen_while_visible
  given:
    - "a visible thread that has shown some output"
  when:
    - "the owner locks the phone, the thread receives more output, and the page leaves while hidden"
  then:
    - "the visit stays at the last visible stamp and the hidden output stays after the New since marker on the next visit"
- id: ontic.web.threads.scenario.home_all_clear
  covers:
    - ontic.web.threads.req.home_placeholder
  given:
    - "no pending items, holds or quota-ended turns, and no live session for chief-of-staff"
  when:
    - "the owner opens /"
  then:
    - "the page shows the lamp \"All clear\" and \"Nothing waits on you.\""
- id: ontic.web.threads.scenario.patch_between_threads
  covers:
    - ontic.web.threads.req.one_socket
  given:
    - "the owner on /chat/chief-of-staff with the chief's live session s-chief-0730 and the Triage PM's live session s-pm-2105"
  when:
    - "they follow `#thread-row-triage-pm`, then the fake harness emits the text delta \"Morning\" on s-chief-0730"
  then:
    - "the LiveView pid is the same before and after the move, the page shows the Triage PM's entries, and no entry containing \"Morning\" appears"
- id: ontic.web.threads.scenario.streamed_answer_with_chips
  covers:
    - ontic.web.threads.req.entries_and_chips
  given:
    - "the Triage PM's live session on the fake harness, with fact f-7k2q9mx confirmed and fact f-3b8n1rd unreviewed in project triage"
  when:
    - "the fake harness emits the delta \"The poller runs every 60 seconds [[f-3b8n1rd]]\", then the delta \" and Zuri owns it [[f-7k2q9mx]]\", then turn_done"
  then:
    - "\"The poller runs every 60 seconds\" shows before turn_done arrives; the finished message has a dashed chip linking to /projects/triage?fact=f-3b8n1rd and a solid chip linking to /projects/triage?fact=f-7k2q9mx; the text \"[[f-\" appears nowhere on the page"
- id: ontic.web.threads.scenario.quiet_tool_rows
  covers:
    - ontic.web.threads.req.one_line_tool_rows
    - ontic.web.threads.req.activity_copy
  given:
    - "the ux-quiet repro's first Triage PM turn: 14 tool calls across four messages, among them MCP calls with JSON results, a failed kubectl and a WebFetch, in storage and as the live stream emits them"
  when:
    - "the thread renders the turn after a reload and as it streams, and the fake stream denies a Bash call"
  then:
    - "the turn's 14 calls fold into one run, one evidence row reading 14 commands under its last message, and its drawer reads them as \"Ran 4 commands, checked Jira, Datadog and Slack, and 6 more steps\" with \"1 failed\" and 58s; each call line holds words and a hint and no \"{\" and no mcp__ name; the kubectl line reads Failed with \"You must be logged in to the server.\"; the live fold gives the same run as storage; the denied call reads Denied with no error line"
- id: ontic.web.threads.scenario.reattach_while_agy_writes
  covers:
    - ontic.web.threads.req.reattach_once
  given:
    - "an Antigravity session that answered one prompt and is writing the answer to a second, with both already in agy's store under its own step ids"
  when:
    - "the thread is opened again on this machine and on a linked one"
  then:
    - "each prompt and each answer shows once, in order"
- id: ontic.web.threads.scenario.one_run_per_turn
  covers:
    - ontic.web.threads.req.one_line_tool_rows
    - ontic.web.threads.req.evidence_fold
    - ontic.web.threads.req.reattach_once
  given:
    - "a Diagnose turn that says it is looking, runs bw list, says what it found, reads sources.ex, then replies with a trailing Evidence section of two items; the same turn in storage"
  when:
    - "the live stream folds it, and a page reattaches to storage"
  then:
    - "until turn_done no run comes out and the work row shows the running action, Writing or the last action with a step count, falling back to Thinking before work starts; then one run comes out after the reply holding both calls, its row reads \"Evidence · 2 refs · 2 commands\" and the reply's prose shows no Evidence section; storage gives the same rows and the same reply head actions; a turn that only talks has one Copy reply in its final message's head and no Evidence row"
- id: ontic.web.threads.scenario.evidence_drawer
  covers:
    - ontic.web.threads.req.evidence_fold
    - ontic.web.threads.req.call_detail
  given:
    - "the Triage PM's live session after the uxq turn ran on the fake harness"
  when:
    - "the owner taps the turn's evidence row, then the line \"Read Jira REM-4127\" in the drawer, then Back, then Close"
  then:
    - "the drawer opens over the page from the right (92 percent on the phone) and the row reads aria-expanded with the ink bar; the call's detail opens in the same drawer with Back to the list, and Escape then goes back to the list, not out; Back shows the list again, and Close removes the drawer and the row's mark"
- id: ontic.web.threads.scenario.reply_renders_as_html
  covers:
    - ontic.web.threads.req.rendered_markdown
    - ontic.web.threads.req.entries_and_chips
  given:
    - "the turn's reply with a heading, bold, a list, links, inline code, a json fence, a table and a blockquote, fact markers in a bold phrase, a list item and a table cell, and one in inline code; and a message holding <script>alert(1)</script> and [x](javascript:alert(1))"
  when:
    - "the thread renders them"
  then:
    - "the reply holds h2, strong, ul, a with target _blank and rel noopener noreferrer, code, pre, a table inside .md-table and blockquote; the three markers are chips and the one in code reads literally; the script shows as text, and no element is a script or a javascript: link"
- id: ontic.web.threads.scenario.diagnose_dense
  covers:
    - ontic.web.threads.req.prose_references
    - ontic.web.threads.req.ticket_chips
    - ontic.web.threads.req.evidence_fold
    - ontic.web.threads.req.thread_lane
  given:
    - "test/fixtures/threads/diagnose_dense.json: the Diagnose reply of 2026-12-07 06:25 that quoted file paths, UUIDs, shas and log lines inline, and the same reply written to the house rule with a trailing Evidence section of nine items"
  when:
    - "the thread renders each"
  then:
    - "the dense reply shows no path or id as code: sources.ex:66-78, run_live/entries.ex:88 and thread_live/entries.ex:214 read as references, the run and commit ids as 01a2…3a76, 96df…c52a and 7c19…1b94, no reference is over 26 characters, one heading of each level shows and nothing folds; the ruled reply shows no reference in its prose and folds \"Evidence · 9\""
- id: ontic.web.threads.scenario.streaming_reply_never_flips
  covers:
    - ontic.web.threads.req.rendered_markdown
  given:
    - "the same reply"
  when:
    - "every character prefix of it renders as an open message"
  then:
    - "each prefix is well-formed HTML whose prose shows no \"[[f-\", no backticks and no \"**\", and the whole reply rendered open equals it rendered finished"
- id: ontic.web.threads.scenario.open_fence_never_shrinks
  covers:
    - ontic.web.threads.req.rendered_markdown
  given:
    - "a reply whose prefix ends inside a 40-line fence, one ending in a 25-line fence, one with a closed 40-line fence before an open one, and the closed and finished forms of the 40-line fence"
  when:
    - "each renders as an open message, and the finished one as a finished message"
  then:
    - "the open fence is marked data-open with all its lines and no line hidden, past 30 lines with \"Show all 40 lines so far\" and at 25 with no Show all; the closed fence before it folds to 20; the closed and finished forms fold to 20 with \"Show all 40 lines\""
- id: ontic.web.threads.scenario.call_detail_drawer
  covers:
    - ontic.web.threads.req.call_detail
  given:
    - "the Triage PM's live session after the uxq turn ran on the fake harness"
  when:
    - "the owner taps the line \"Read Jira REM-4127\", then Close, then opens ?call= for the failed kubectl and for an id no call has"
  then:
    - "the drawer shows \"Read Jira REM-4127\", mcp__mcpd__jira_get_issue behind Show raw, issue_key REM-4127 under what it asked and the issue under what came back, with Show raw JSON; the line carries aria-current and the ink bar; Close removes the detail and the mark; the kubectl detail shows its command and the full error; the unknown id reads \"This call is no longer in the session's records.\""
- id: ontic.web.threads.scenario.ask_under_owner_line
  covers:
    - ontic.web.threads.req.approval_object
    - ontic.web.threads.req.one_line_tool_rows
  given:
    - "the Triage PM's running turn calls Bash \"git push origin poller-backoff\" described \"Push the backoff branch\", and the gate opens an ask for it"
  when:
    - "the thread renders the run"
  then:
    - "the call's own line reads \"Push the backoff branch\" and \"Waiting on you\" inside its run, the ask object sits right under it and never on its own, its tray reads \"Allow git push\", its title \"Triage PM wants to push the backoff branch\" and its Command well the exact command"
- id: ontic.web.threads.scenario.reader_rows_without_json
  covers:
    - ontic.web.threads.req.one_line_tool_rows
    - ontic.web.threads.req.rendered_markdown
    - ontic.web.threads.req.call_detail
  given:
    - "a Claude session whose turn calls mcp__ontic__ontology.search with only a map and a number as input and gets JSON back, then replies with a heading, a list and a table"
  when:
    - "the owner opens its reader, then the call's ?call= link"
  then:
    - "the call line reads \"Searched the graph\" and \"1 hit\" with no \"{\" and no mcp__ name; the detail names mcp__ontic__ontology.search behind Show raw and its raw JSON reads pretty-printed; the reply renders a heading, a list and a table"
- id: ontic.web.threads.scenario.phone_check_every_route
  covers:
    - ontic.web.threads.req.phone_width
  given:
    - "a dev server on its own database with the ux-quiet turns, including a call to mcp__plugin_playwright_playwright__browser_take_screenshot, and an ask hold waiting on the thread"
  when:
    - "scripts/phone_check.sh runs at 390 x 844 in a light and a night session"
  then:
    - "every route reads PASS: the document and #main are 390 px wide, nothing reaches past the edge, no control reads under 16 px, each object fits its frame, each finished turn shows at most one evidence row, and a tapped row opens its turn's drawer as a sheet at 92 percent, whose first call opens its detail with Back"
- id: ontic.web.threads.scenario.enter_and_shift_enter
  covers:
    - ontic.web.threads.req.composer_keys_and_draft
  given:
    - "a playwright-cli session `-s=ontic-c4a` on /chat/triage-pm with an idle live session on the fake harness"
  when:
    - "they type \"What did Zuri want\", presses Shift+Enter, types \"from the last meeting?\" and presses Enter, then presses Enter on the empty composer"
  then:
    - "one bubble shows the two lines with a line break between them, the fake harness got exactly one prompt, and the second Enter sent nothing"
- id: ontic.web.threads.scenario.draft_survives_reconnect
  covers:
    - ontic.web.threads.req.composer_keys_and_draft
    - ontic.web.threads.req.pages_copy_nothing
  given:
    - "the same playwright-cli session with \"Where does the Salesforce poller stand?\" typed and not sent"
  when:
    - "the test drops the LiveView socket for 6 seconds and lets it reconnect"
  then:
    - "while the socket was down the composer read \"No connection. What you send goes out when it is back.\"; after the reconnect the composer holds \"Where does the Salesforce poller stand?\", no bubble was added, and no database row holds that text"
- id: ontic.web.threads.scenario.double_submit_once
  covers:
    - ontic.web.threads.req.message_once
  given:
    - "the Triage PM's idle live session and two pages open on /chat/triage-pm"
  when:
    - "the phone page submits \"Status of ATL-412?\" with message id m-01, reconnects, and submits it again with m-01"
  then:
    - "each page shows exactly one bubble reading \"Status of ATL-412?\", and the fake harness received exactly one prompt carrying m-01"
- id: ontic.web.threads.scenario.since_card_without_session
  covers:
    - ontic.web.threads.req.since_card_before_session
  given:
    - "the Triage PM with no live session; its last session s-pm-1731 ended idle yesterday at 18:01; since then 3 decision facts were added, 1 conflict opened and worker bw-7q2 finished"
  when:
    - "the owner opens /chat/triage-pm"
  then:
    - "the since card lists the 3 decisions, the conflict and bw-7q2 finished, the same items `Ontic.Context`'s since list returns for that moment; the thread links to /sessions/s-pm-1731; `start_session/2` was not called, and `sessions`, `mcp_tokens` and the fake harness's start log are unchanged"
- id: ontic.web.threads.scenario.no_earlier_session
  covers:
    - ontic.web.threads.req.since_card_before_session
  given:
    - "Env PM, a chat agent on the project Agent environment, with no sessions"
  when:
    - "the owner opens /chat/env-pm at 390 x 844 and at 1440 x 900"
  then:
    - "the thread reads \"No sessions with Env PM yet. Your first message starts one.\", no session starts, and at 390 px any since card shows as one line that opens to the full list"
- id: ontic.web.threads.scenario.composer_typing_starts_nothing
  covers:
    - ontic.web.threads.req.since_card_before_session
  given:
    - "the Triage PM on Claude work with no live session, and the fake harness configured"
  when:
    - "the owner opens /chat/triage-pm, types a draft and sends it"
  then:
    - "opening and typing called no `start_session/2` and wrote no `sessions` row; the send called it once for the Triage PM's chat, and the fake harness's start log has one start"
- id: ontic.web.threads.scenario.chief_waits_for_intent
  covers:
    - ontic.web.threads.req.since_card_before_session
  given:
    - "the chief of staff on Claude personal with no live session"
  when:
    - "the owner opens /, goes on to /chat/chief-of-staff and sends a message"
  then:
    - "neither page called `start_session/2`; the first send called it once for the chief's chat"
- id: ontic.web.threads.scenario.first_message_starts_session
  covers:
    - ontic.web.threads.req.first_message_starts_session
  given:
    - "the Triage PM on Claude work with no live session, and the fake harness configured"
  when:
    - "the owner sends \"What did Zuri want from the last meeting?\", then on Env PM's thread sends \"Plan the week\""
  then:
    - "`start_session/2` was called once for the Triage PM's chat; the thread showed \"Starting a session on Claude\" until turn 1 started; turn 1 carries their message; `sessions` has one new row for the Triage PM; Env PM's message started Env PM's session with one `start_session/2` call and became its turn 1"
- id: ontic.web.threads.scenario.refusal_keeps_text
  covers:
    - ontic.web.threads.req.first_message_starts_session
  given:
    - "Env PM on Claude k3, which the owner turned off, with no live session"
  when:
    - "the owner sends \"Plan the next step\""
  then:
    - "the thread shows \"Claude k3 is disabled.\" and where to enable it, the composer still holds \"Plan the next step\", no turn started, and `sessions` and the fake harness's start log are unchanged"
- id: ontic.web.threads.scenario.phone_and_desk_share_session
  covers:
    - ontic.web.threads.req.one_session_every_device
  given:
    - "the Triage PM's live session s-pm-2105 and two connected pages on /chat/triage-pm, one for the phone and one for the desk"
  when:
    - "the desk sends \"Summarize ATL-412\", the fake harness streams an answer, then the phone sends \"And ATL-415?\""
  then:
    - "both pages show the same bubbles and answers in the same order; both prompts reached s-pm-2105; `sessions` has no new row"
- id: ontic.web.threads.scenario.message_mid_turn_queues
  covers:
    - ontic.web.threads.req.queued_mid_turn
  given:
    - "the Triage PM's turn 3 running on a fake harness that takes no message during a turn, directed to emit events for 10 seconds, and two pages open on the thread"
  when:
    - "the owner sends \"Also check Jira\" and then \"And the bw board\" during turn 3"
  then:
    - "both bubbles read \"Read after this turn\" on both pages at once; the fake harness received no prompt before turn 3's turn_done; turn 4 then started with \"Also check Jira\" and turn 5 with \"And the bw board\", and each bubble lost that mark when its turn started"
- id: ontic.web.threads.scenario.message_read_mid_turn
  covers:
    - ontic.web.threads.req.queued_mid_turn
  given:
    - "the Triage PM's turn 1 running on a fake harness that takes messages during a turn, and two pages open on the thread"
  when:
    - "the owner sends \"Also check Jira\", and the harness reports it read"
  then:
    - "both pages show Read and the time under the bubble, turn 1 still runs, and the fake harness received no second prompt"
- id: ontic.web.threads.scenario.send_now_steers
  covers:
    - ontic.web.threads.req.queued_mid_turn
  given:
    - "the Triage PM's turn 3 running on the fake harness, with \"Also check Jira\" and then \"Skip Jira, look at bw\" queued"
  when:
    - "the owner taps Stop and send on \"Skip Jira, look at bw\""
  then:
    - "the fake harness received a cancel; turn 3 ended with stop reason cancelled; turn 4 started with \"Skip Jira, look at bw\", and \"Also check Jira\" stayed queued until turn 4 ended"
- id: ontic.web.threads.scenario.stop_then_redirect
  covers:
    - ontic.web.threads.req.stop_redirects
  given:
    - "the Triage PM's session s-pm-2105 running turn 2, which started at 09:14"
  when:
    - "the owner taps Stop at 09:14, then sends \"Look at Slack instead\""
  then:
    - "the composer showed Stop during turn 2 and Send after it ended; the fake harness got one cancel; turn 2 ended with stop reason cancelled; the thread reads \"You stopped the turn at 09:14. Send a message to redirect it.\"; turn 3 started in s-pm-2105 with \"Look at Slack instead\", and `sessions` has no new row"
- id: ontic.web.threads.scenario.end_session_from_page
  covers:
    - ontic.web.threads.req.end_session
  given:
    - "the chief's idle live session s-chief-0730"
  when:
    - "at 09:20 the owner taps End session in Session info, then sends \"What waits on me?\""
  then:
    - "s-chief-0730 has end reason ended_by_owner; the thread reads \"You ended this session at 09:20. Your next message starts a new one with a handoff from this one.\"; no toast repeats it; the message started a new session through `start_session/2`"
- id: ontic.web.threads.scenario.closed_page_keeps_turn
  covers:
    - ontic.web.threads.req.never_interrupts
  given:
    - "the Triage PM's turn 4 running on the fake harness with 20 events still to emit, and one page open on the thread"
  when:
    - "the page's LiveView process exits after the 5th event"
  then:
    - "the fake harness got no cancel, the session stayed running until turn_done, turn 4 ended with stop reason end_turn, and the session is live and idle"
- id: ontic.web.threads.scenario.lock_phone_on_claude
  covers:
    - ontic.web.threads.req.never_interrupts
    - ontic.web.threads.req.reattach_once
  given:
    - "the release deployed on homebox, the Triage PM on Claude work with a cheap model, and a playwright-cli session `-s=ontic-lock` at 390 x 844 on /chat/triage-pm"
  when:
    - "they ask a question that takes several tool calls, the test drops the page's connection mid-turn for 60 seconds, then reopens /chat/triage-pm"
  then:
    - "the turn ended with stop reason end_turn and no cancel among the session's events, and each message and tool row of the turn shows exactly once"
- id: ontic.web.threads.scenario.lock_phone_on_each_harness
  covers:
    - ontic.web.threads.req.never_interrupts
    - ontic.web.threads.req.reattach_once
  given:
    - "the deployed release, the Triage PM on Codex work for G1, and Env PM on Antigravity for G2 (in `make e2e-agy`) and on Grok personal for H"
  when:
    - "each gate runs the same check: a multi-tool question, the connection dropped mid-turn for 60 seconds, then a reopen"
  then:
    - "on each harness the turn ran to end_turn with no cancel, each event shows exactly once, and no second harness process loaded the live session"
- id: ontic.web.threads.scenario.reattach_dedupes_by_message_id
  covers:
    - ontic.web.threads.req.reattach_once
  given:
    - "the Triage PM's turn 2 running on the fake harness; storage holds msg_01 from turn 1 and msg_02 from turn 2; the ring holds turn 2's events, including msg_02 and an unfinished msg_03"
  when:
    - "a second page mounts /chat/triage-pm, then the fake harness emits one more delta for msg_03"
  then:
    - "msg_01, msg_02 and msg_03 each render once, in that order, and the new delta extends the one msg_03 entry"
- id: ontic.web.threads.scenario.reattach_by_turn_boundary
  covers:
    - ontic.web.threads.req.reattach_once
  given:
    - "a session on the fake harness in ACP mode, whose events carry no message id; storage holds turns 1 through 12, and turn 12 is running with no message ids in the ring"
  when:
    - "a page reconnects to the thread"
  then:
    - "the window shows the latest ten prompts. Finished turns in the window and turn 12's prompt come from storage. The rest of turn 12 appears once from the ring. If storage has yet to write turn 12, turn 11 still appears whole"
- id: ontic.web.threads.scenario.late_start_sends_to_its_thread
  covers:
    - ontic.web.threads.req.per_thread_state
  given:
    - "/chat/triage-pm open with no live session, and the Triage PM's start held so it answers late"
  when:
    - "the owner types, sends \"Where does the poller stand?\" into the start, moves to /chat/env-pm, sends \"Plan the week\" there, and then the Triage PM's start answers"
  then:
    - "Env PM started exactly one session, which took \"Plan the week\"; the Triage PM's session took \"Where does the poller stand?\"; the page pushed `draft:sent` for triage-pm; Env PM's page still reads Env PM's thread"
- id: ontic.web.threads.scenario.stale_topic_message_dropped
  covers:
    - ontic.web.threads.req.per_thread_state
  given:
    - "/chat/triage-pm open, then moved to /chat/env-pm with no live session"
  when:
    - "a `{:session, id}` message from the Triage PM's topic reaches the page"
  then:
    - "the page stays off every session, and Env PM's thread shows no Triage PM entry"
- id: ontic.web.threads.scenario.killed_session_leaves_page
  covers:
    - ontic.web.threads.req.per_thread_state
  given:
    - "/chat/triage-pm open on a live session with a turn running a tool call whose detail is open"
  when:
    - "the session's process is killed"
  then:
    - "no run reads live, the open call detail reads Stopped, the turn's evidence row names the stopped call, the work row and Working leave the page, and a failure reads \"The session stopped at <time>. Your next message starts a new one.\" with Ask Operator, whose brief carries those words and not the exit reason, which goes to the log"
- id: ontic.web.threads.scenario.fact_review_turns_chip_solid
  covers:
    - ontic.web.threads.req.chips_follow_facts
  given:
    - "/chat/triage-pm showing an agent message whose chip cites an unreviewed fact of the triage project"
  when:
    - "an attention ack commits, and then the fact is confirmed in a ledger change"
  then:
    - "the ack inserts no entry. The review redraws the message and its receipt once each. The chip turns solid and the changed count updates without a reload."
- id: ontic.web.threads.scenario.long_text_scans_linear
  covers:
    - ontic.web.threads.req.linear_scanners
  given:
    - "an open message ending in a run of 10,000 and of 100,000 asterisks, the same with backticks, a table whose delimiter line is that many spaces before a pipe, an error line of that many spaces before \"(x)y\", and a finished reply of that many backticks or tildes"
  when:
    - "each is rendered or read"
  then:
    - "each 100,000-character case takes under 20 times the reductions of its 10,000-character case, and a Task call with a 100,000-character prompt reads \"Delegated: \" and at most 120 characters"
- id: ontic.web.threads.scenario.ten_threads_start_nothing
  covers:
    - ontic.web.threads.req.since_card_before_session
  given:
    - "no live session for the chief of staff, the Triage PM or Env PM"
  when:
    - "the owner opens /, then moves between /, /chat/triage-pm and /chat/env-pm ten times without typing"
  then:
    - "no `start_session/2` call was made and the fake harness's start log is empty"
- id: ontic.web.threads.scenario.websocket_only
  covers:
    - ontic.web.threads.req.honest_connection
  given:
    - "the endpoint's /live socket"
  when:
    - "its transports and app.js are read"
  then:
    - "the WebSocket transport compresses, and app.js sets no long-poll fallback"
- id: ontic.web.threads.scenario.one_tick_after_round_trips
  covers:
    - ontic.web.threads.req.one_home_tick
  given:
    - "the owner on /"
  when:
    - "they move to /chat/triage-pm and back three times, and a tick from each earlier visit arrives"
  then:
    - "every earlier visit's timer is cancelled, the current visit's runs, and each stale tick reloads nothing and schedules nothing"
- id: ontic.web.threads.scenario.events_while_away
  covers:
    - ontic.web.threads.req.reattach_once
  given:
    - "the only page on /chat/triage-pm disconnected after event 3 of turn 5"
  when:
    - "the fake harness emits events 4 to 12 and turn_done, then the page reconnects"
  then:
    - "events 1 to 12 of turn 5 each show once, read from storage since the ring is empty after turn_done"
- id: ontic.web.threads.scenario.allow_once_on_phone
  covers:
    - ontic.web.threads.req.approval_object
  given:
    - "the Triage PM in ask mode, phone and desk pages open on its thread, and the fake harness raises approval_requested for Bash `gh pr view 2141 --comments`, which `Gate.classify/2` allows and which opens ask hold h-40"
  when:
    - "the owner taps Allow once on the phone"
  then:
    - "the object showed \"Allow Bash\", the lamp \"Your call\" and exactly three buttons, Deny, Allow once and Allow for this session, inside an element on the `--o-safe-*` scope; h-40 resolved as allow by the owner; the fake harness got one allow for that request; both pages show the receipt with no decision button; the toast has no Undo"
- id: ontic.web.threads.scenario.allow_for_session
  covers:
    - ontic.web.threads.req.approval_object
  given:
    - "the Triage PM in ask mode, and the fake harness raising approval_requested for Bash `mix test`, which `Gate.classify/2` allows, and later for Bash `rm -rf /Users/example/Documents/old-exports`, which it holds"
  when:
    - "the owner taps Allow for this session on the `mix test` object, the fake raises `mix test` again, then raises the rm"
  then:
    - "the second `mix test` is answered allow with no new object; the rm's object shows exactly Deny and Allow once"
- id: ontic.web.threads.scenario.deny_then_stale_allow
  covers:
    - ontic.web.threads.req.approval_object
  given:
    - "ask hold h-41 for Bash `rm -rf build` open in the Triage PM's thread on two pages"
  when:
    - "the owner taps Deny on the desk, then the phone page, rendered before the update, sends Allow once for h-41"
  then:
    - "h-41 resolved as deny by the owner, the fake harness got one deny and no allow, and the late Allow once changed nothing"
- id: ontic.web.threads.scenario.ask_settled_by_session_end
  covers:
    - ontic.web.threads.req.approval_object
    - ontic.web.threads.req.deep_links
  given:
    - "ask hold h-42 still open when the Triage PM's session ended as ended_by_owner"
  when:
    - "the owner opens /chat/triage-pm?item=h-42"
  then:
    - "the object, at its place in the thread, reads \"The session ended before you answered; nothing ran.\" and has no Allow once or Deny"
- id: ontic.web.threads.scenario.crash_resumable
  covers:
    - ontic.web.threads.req.turn_end_lines
  given:
    - "the chief's session on Claude personal running turn 6, on a fake harness whose `resumable?` is true"
  when:
    - "the fake harness exits with status 137 at 09:11, then the owner sends \"Go on\""
  then:
    - "the thread shows \"Turn ended\", the lamp Crashed, \"Claude exited mid-turn at 09:11\" and \"Your next message resumes it on Claude, personal.\"; \"Go on\" goes to a session launched through `start_session/2` that resumes the old harness session id"
- id: ontic.web.threads.scenario.hang_not_resumable
  covers:
    - ontic.web.threads.req.turn_end_lines
  given:
    - "the Triage PM's session on a fake harness whose `resumable?` is false and that ignores cancel, running turn 3"
  when:
    - "the session ends as hung at 10:40, then the owner sends \"Try again\""
  then:
    - "the thread names hung and 10:40 and reads \"Your next message starts a new session and passes it what the turn was doing.\"; \"Try again\" starts a fresh session whose context block carries the handoff of turn 3"
- id: ontic.web.threads.scenario.hang_stopped_turn_line
  covers:
    - ontic.web.threads.req.turn_end_lines
  given:
    - "the Triage PM's turn 4 on a fake harness that honors cancel, with no event since 10:20"
  when:
    - "the hang timer cancels the turn at 10:40, then the owner sends \"Go on\""
  then:
    - "the thread reads \"<Harness> showed no activity for 20 minutes, so Ontic stopped the turn at 10:40. Send a message to continue.\"; \"Go on\" starts turn 5 in the same session"
- id: ontic.web.threads.scenario.restart_resumed_by_id
  covers:
    - ontic.web.threads.req.turn_end_lines
  given:
    - "the Triage PM's turn 7 running when the app restarted, and Recovery resumed the session by id"
  when:
    - "the owner opens /chat/triage-pm"
  then:
    - "the thread shows a quiet line reading \"Ontic restarted at <HH:MM> and resumed this session.\", and no \"Your next message\" sentence"
- id: ontic.web.threads.scenario.quota_retry_list
  covers:
    - ontic.web.threads.req.turn_end_lines
    - ontic.web.threads.req.retry_allowed_profiles
  given:
    - "the Triage PM on Claude work for the work project triage; turn 2 ends with `turn_failed` reason quota and reset_at 14:00; the usage fake reports headroom personal 90, k3 80, team 70, codex-work 55 and codex-personal 20"
  when:
    - "the thread renders the quota object"
  then:
    - "the object names the quota and 14:00 and carries the next-message sentence; \"Run it again on\" lists Claude personal, Claude k3, Codex team and last Claude work, in that order"
- id: ontic.web.threads.scenario.swap_with_no_turn
  covers:
    - ontic.web.threads.req.harness_select
  given:
    - "the Triage PM at v5 on Claude work with an idle live session s-pm-2105"
  when:
    - "the owner picks Codex work in Session info's harness picker, then sends \"Same question\""
  then:
    - "no confirm showed; v6 has harness Codex and profile work; s-pm-2105 ended as harness_switched; the toast reads \"Switched to Codex. The next session starts there.\" with no Undo; \"Same question\" started a session on Codex"
- id: ontic.web.threads.scenario.quick_switch_effort_then_harness
  covers:
    - ontic.web.threads.req.composer_switch
    - ontic.web.threads.req.switch_dividers
  given:
    - "Env PM on Claude Opus at Default with an idle live session"
  when:
    - "the owner picks High in the composer's effort switch, then Codex in its model switch, then Max, then Grok"
  then:
    - "High saved a version and ended the session as harness_switched with no confirm and no toast, and the thread shows a Claude divider \"Claude Opus · High\"; Codex saved GPT-6.2 Sol at High, updated the model trigger, and drew a Codex divider with no toast; Grok dropped Max to Default, and the effort switch then offers Default, Low, Medium and High"
- id: ontic.web.threads.scenario.divider_from_storage
  covers:
    - ontic.web.threads.req.switch_dividers
  given:
    - "Env PM's Claude session from 17:00 resumed at 17:30 at High effort in the same conversation"
  when:
    - "the owner opens /chat/env-pm, then the 17:30 session's page and the 17:00 one's"
  then:
    - "one \"Claude Opus · High\" divider sits after the first answer and right before \"Second question\"; the 17:30 session's page opens with the divider and the 17:00 one's has none"
- id: ontic.web.threads.scenario.swap_mid_turn_waits
  covers:
    - ontic.web.threads.req.harness_select
  given:
    - "the Triage PM at v5 on Claude work with turn 4 running"
  when:
    - "the owner picks Codex work, picks Claude work again, picks Codex work once more, sends a message and taps Stop now"
  then:
    - "the first pick wrote v6 and turn 4 kept running; picking Claude again took the switch back; Stop now ended turn 4 and the session as harness_switched, and the message started a session on Codex"
- id: ontic.web.threads.scenario.select_offers_allowed_pairs
  covers:
    - ontic.web.threads.req.harness_select
  given:
    - "Env PM on the personal project Agent environment"
  when:
    - "the owner opens its thread and Session info"
  then:
    - "the header shows Env PM's icon and name and an Edit agent link to /agents/env-pm, the composer's model switch shows Claude's mark; the picker offers every Claude, Codex, Antigravity and Grok profile, the work ones included"
- id: ontic.web.threads.scenario.picker_marks_each_pair
  covers:
    - ontic.web.threads.req.harness_marks
  given:
    - "Env PM on the personal project Agent environment, on Claude personal"
  when:
    - "the owner opens its thread on the desk and opens the harness picker"
  then:
    - "the header's harness pill and the picker's button show Claude's asterisk and \"Claude\" in Claude's color; the menu lists Claude personal (checked), Codex team, Codex personal, Antigravity and Grok personal, each with its own mark and color and its profile with the domain's mark and tint where the pair has a profile label"
- id: ontic.web.threads.scenario.session_info_at_the_bottom
  covers:
    - ontic.web.threads.req.session_info_in_view
  given:
    - "the Triage PM's thread with a live session, scrolled to its newest entry"
  when:
    - "the owner opens the Inspector, taps Context, then closes the Inspector"
  then:
    - "Session info opens in view with Runs on, the session state and End session. Closing the Inspector leaves the newest entry in view at the same scroll position."
- id: ontic.web.threads.scenario.settled_item_link
  covers:
    - ontic.web.threads.req.deep_links
  given:
    - "hold h-28 approved at 07:36 and spent, on worker bw-3m8, whose thread has more entries than the page loads, with h-28 outside them"
  when:
    - "the owner opens /chat/bw-3m8?item=h-28"
  then:
    - "the page loads the turns around h-28's call and lands on its receipt there, with no Approve or Deny; when no message holds its call the receipt stands after the newest message"
- id: ontic.web.threads.scenario.unknown_item_link
  covers:
    - ontic.web.threads.req.deep_links
  given:
    - "no item has id h-999"
  when:
    - "the owner opens /?item=h-999"
  then:
    - "the page reads \"No item matches this link.\", the Waiting on you index renders below it, the URL is unchanged and no error is raised"
- id: ontic.web.threads.scenario.lists_hide_templates_and_system
  covers:
    - ontic.web.threads.req.thread_lists
  given:
    - "agents chief-of-staff and triage-pm of kind chat, worker of kind worker_template and backfill-extractor of kind system; a live worker bw-9k1; two live extractor sessions and one eval session"
  when:
    - "the owner opens / and /threads"
  then:
    - "the rail and /threads show `#thread-row-triage-pm`. The fleet shows `#thread-row-bw-9k1` on the desk and after expanding Workers on the phone. Neither shows a row for worker, backfill-extractor, the extractor sessions or the eval session"
- id: ontic.web.threads.scenario.threads_empty_and_desktop
  covers:
    - ontic.web.threads.req.thread_lists
  given:
    - "no agent of kind chat"
  when:
    - "the owner opens /threads at 390 x 844, then at 1440 x 900"
  then:
    - "at 390 px it reads \"No threads yet.\"; at 1440 px the URL becomes / on the same socket"
- id: ontic.web.threads.scenario.phone_nav_in_thread
  covers:
    - ontic.web.threads.req.phone_nav
  given:
    - "3 items waiting on the owner"
  when:
    - "they open /chat/triage-pm, then /projects/triage, then /threads"
  then:
    - "in the thread no tab bar renders, `#composer-threads` links to /threads with an aria-label naming 3 waiting, the back link reads \"Threads\" and `#thread-row-triage-pm` has aria-current=\"page\" while Home does not; on /projects/triage `#tab-threads` renders; on /threads `#tab-threads` is lit"
- id: ontic.web.threads.scenario.sessions_kind_filter
  covers:
    - ontic.web.threads.req.sessions_list
  given:
    - "records s-pm-1731 (chat, idle), s-9k1-0744 (worker, crashed), s-7q2-0900 (worker, live), two extractor sessions and one eval session"
  when:
    - "the owner opens /sessions, then picks kind extractor, then sets harness codex and end reason crashed"
  then:
    - "the first view shows s-7q2-0900, s-9k1-0744 and s-pm-1731 newest first, with \"Why it ended\" reading live, crashed and idle, and no extractor or eval row; kind extractor shows only the two extractor rows and puts kind=extractor in the URL; the last filters show only Codex sessions that crashed"
- id: ontic.web.threads.scenario.sessions_empty
  covers:
    - ontic.web.threads.req.sessions_list
  given:
    - "no session records"
  when:
    - "the owner opens /sessions"
  then:
    - "the page reads \"No sessions yet.\""
- id: ontic.web.threads.scenario.reader_unredacted
  covers:
    - ontic.web.threads.req.session_reader
    - ontic.web.threads.req.pages_copy_nothing
  given:
    - "session s-pm-1731 on Claude work at Extra high effort whose pointer names a fixture JSONL under a tmp CLAUDE_CONFIG_DIR; turn 2's tool output holds the fake key line \"key=FAKE-ONTIC-TEST-0001\" that the secret-scan fixtures flag"
  when:
    - "the owner opens /sessions/s-pm-1731"
  then:
    - "the record shows agent Triage PM, harness Claude, why it ended Idle, usage, the definition version link, model, effort Extra high, profile work with domain work, started, ended, started by and the pointer; turn 2 shows \"key=FAKE-ONTIC-TEST-0001\" byte for byte; the composer reads \"Ask Triage PM\" and no read-only note renders; every table is unchanged and the fake harness's start log is empty"
- id: ontic.web.threads.scenario.reader_on_each_harness
  covers:
    - ontic.web.threads.req.session_reader
  given:
    - "pointers to a Codex thread under a tmp CODEX_HOME, an Antigravity session in a tmp agy store and a Grok session under a tmp GROK_HOME/sessions, from fixtures, and a live worker session s-9k1-0820"
  when:
    - "the owner opens each reader"
  then:
    - "the Codex, Antigravity and Grok readers show their turns and tool calls in order and start no harness process; s-9k1-0820 renders no composer and reads \"This worker takes messages in its thread.\" with Open thread linking to /chat/bw-9k1"
- id: ontic.web.threads.scenario.reader_resume
  covers:
    - ontic.web.threads.req.session_reader
  given:
    - "the Triage PM's session s-pm-1731 ended idle on a fake harness whose `resumable?` is true, with no live PM session, and the Env PM's ended session s-env-9 whose agent has a live session"
  when:
    - "the owner opens /sessions/s-pm-1731 and taps Resume, then opens /sessions/s-env-9"
  then:
    - "Resume called `start_session/2` once with s-pm-1731's harness session id and opened /chat/triage-pm; s-env-9's reader shows no Resume"
- id: ontic.web.threads.scenario.continue_live_session
  covers:
    - ontic.web.threads.req.continue_session
  given:
    - "the Triage PM's live session s-pm-0900 on the fake harness, and /chat/triage-pm open on another page"
  when:
    - "the owner opens /sessions/s-pm-0900 and sends \"Plan the week\" from its composer"
  then:
    - "the composer read \"Ask Triage PM\" with Open thread in the head and no read-only note; the page opened /chat/triage-pm and handed it the draft; that thread sent it, s-pm-0900 got \"Plan the week\", no session row was added, and their bubble shows on the thread they landed on and on the other page"
- id: ontic.web.threads.scenario.continue_ended_session
  covers:
    - ontic.web.threads.req.continue_session
  given:
    - "the Triage PM's session s-pm-1731 ended idle on a fake harness whose `resumable?` is true, no live PM session, and /chat/triage-pm open on another page"
  when:
    - "the owner opens /sessions/s-pm-1731 and sends \"Pick up the write switch\" from its composer"
  then:
    - "the head offered Resume; `start_session/2` resumed h-pm-1731 once in a new row whose parent is s-pm-1731, the page opened /chat/triage-pm and handed it the draft, that session's first prompt is \"Pick up the write switch\", and their bubble shows on the thread they landed on and on the other page"
- id: ontic.web.threads.scenario.continue_elsewhere
  covers:
    - ontic.web.threads.req.continue_session
  given:
    - "the Env PM's ended session s-env-9, open with its composer when the Env PM goes live; a Triage PM session whose JSONL Claude no longer holds; an eval session of the Triage PM; a live worker session for bw-9k1 and an ended one for bw-9k2"
  when:
    - "the owner sends from s-env-9's composer, then opens each page"
  then:
    - "the send started nothing and s-env-9 reads \"Env PM has a live session now.\" with Open thread to /chat/env-pm; the gone session reads \"Claude can't resume this session.\" and the eval session \"An eval ran this session, so it takes no messages.\", each with New chat to /chat/triage-pm; bw-9k1 and bw-9k2 both read \"This worker takes messages in its thread.\", each with Open thread to its thread; none renders a composer"
- id: ontic.web.threads.scenario.source_open_lands_on_turn
  covers:
    - ontic.web.threads.req.turn_anchors
  given:
    - "fact f-7k2q9mx cites a harness_turn source for session s-pm-1731 turn 4"
  when:
    - "the owner taps Open on that source in the fact panel, in LiveView and in the playwright-cli session"
  then:
    - "they land on /sessions/s-pm-1731#t-4, the element #t-4 exists, and in the browser it is in the viewport and carries the highlight"
- id: ontic.web.threads.scenario.gone_from_storage
  covers:
    - ontic.web.threads.req.gone_from_storage
  given:
    - "session s-pm-codex-1202 whose pointer names a rollout file under a tmp CODEX_HOME that has been deleted"
  when:
    - "the owner opens /sessions/s-pm-codex-1202"
  then:
    - "the page reads \"Codex no longer has this conversation.\" with that file's path, the full record shows, and the `sessions` row is identical before and after"
- id: ontic.web.threads.scenario.read_error_keeps_record
  covers:
    - ontic.web.threads.req.gone_from_storage
  given:
    - "a Claude session whose fixture file cannot be read, so `history/1` returns `{:error, :eacces}`"
  when:
    - "the owner opens its reader"
  then:
    - "the record shows, one line says the read failed, and the page does not crash"
- id: ontic.web.threads.scenario.turn_text_not_stored
  covers:
    - ontic.web.threads.req.pages_copy_nothing
  given:
    - "the Triage PM's idle live session on the fake harness and two pages on its thread"
  when:
    - "the owner sends \"Canary prompt CANARY-THREAD-01\", the fake harness streams 30 deltas ending in \"CANARY-REPLY-01\" with one tool call whose output is \"CANARY-TOOL-01\", the second page reconnects, and the owner opens the session's reader"
  then:
    - "after turn_done no column of any table holds CANARY-THREAD-01, CANARY-REPLY-01 or CANARY-TOOL-01"
- id: ontic.web.threads.scenario.nav_finds_threads_and_sessions
  covers:
    - ontic.web.threads.req.discoverable
  given:
    - "seeded agents, a live Triage PM session and session s-3m8-0641 on Claude that started at 06:41"
  when:
    - "the nav test mounts /, /sessions, /chat/triage-pm and /projects/triage, and opens /sessions/s-3m8-0641"
  then:
    - "/ has `#thread-row-triage-pm`; /sessions has a `#session-row-` link; the thread has `#composer-threads`; /projects/triage has `#tab-threads`; every route of this subject has a place or a parent with its via link; the reader's crumb reads \"Sessions / The Claude session started 06:41\""
- id: ontic.web.threads.scenario.visit_loads_history
  covers:
    - ontic.web.threads.req.async_history
  given:
    - "a thread whose session snapshot has not answered yet"
  when:
    - "the composer renders and a broadcast arrives, the session ends, or the owner switches threads"
  then:
    - "the since card waits, a broadcast already in the snapshot draws once, and a new broadcast follows history"
    - "an end preserves the stored turns, and a switch ignores the previous visit's result"
- id: ontic.web.threads.scenario.read_earlier_turns
  covers:
    - ontic.web.threads.req.window_history
    - ontic.web.threads.req.earlier_history
    - ontic.web.threads.req.prompt_preview
  given:
    - "an ended Claude conversation with more than 40 turns, including a long prompt"
  when:
    - "the owner opens it, reveals a long prompt and taps Show earlier while rereading"
  then:
    - "the tail loads ten turns or extends to New since within 40, and adding 10 MB of older history raises bytes read by at most 10 percent"
    - "Show all reveals the full prompt, Show earlier prepends earlier turns with one divider where the pages share a date and a divider at the boundary where the date changes, and the reader's visible row stays put"
- id: ontic.web.threads.scenario.read_stored_call
  covers:
    - ontic.web.threads.req.stored_call_lookup
  given:
    - "a call that has left the live cache"
  when:
    - "the owner opens its detail"
  then:
    - "the stored input and result appear"
- id: ontic.web.threads.scenario.read_conversation_tail
  covers:
    - ontic.web.threads.req.bounded_conversation_output
  given:
    - "a Claude conversation with an oversized newest message"
  when:
    - "an agent calls conversations.read"
  then:
    - "the newest message is clipped to fit and the earlier message count is accurate"
- id: ontic.web.threads.scenario.render_budget
  covers:
    - ontic.web.threads.req.thread_cost
  given:
    - "the Triage PM's live session on the fake harness, its storage holding 20 turns of the ux-quiet repro's first turn on Dec 1, 2026"
  when:
    - "the owner opens /chat/triage-pm, then the fake harness streams the repro's reply in 30 text deltas and ends the turn"
  then:
    - "the initial connected render inserts no history; the history patch inserts ten prompts and their stored replies and parses each visible reply once, with one handle_params and up to two renders under OnticWeb.ThreadLive; the open and the reply each stay within their ceilings for entries inserted by type, markdown calls and bytes, and renders"
- id: ontic.web.threads.scenario.unchanged_notice_budget
  covers:
    - ontic.web.threads.req.chips_follow_facts
    - ontic.web.threads.req.thread_cost
  given:
    - "the Triage PM's open thread shows a fact chip and a pending hold"
  when:
    - "the page receives separate notices for an attention ack, facts that reload unchanged and holds that reload unchanged"
  then:
    - "each notice inserts zero entries"
- id: ontic.web.threads.scenario.paced_reply_budget
  covers:
    - ontic.web.threads.req.paced_page
  given:
    - "the Triage PM's live session on the fake harness with the pace on, and /chat/triage-pm open with no earlier turns"
  when:
    - "the harness streams the 10.7 KB bench reply in 24-byte deltas and ends the turn"
  then:
    - "the joined releases equal the reply; the page inserts at most one agent entry per release, plus one for the message's end, then refreshes the final message's head with Copy reply and adds one run for the turn, with no bubble or day entry; the message carries `data-streaming`"
- id: ontic.web.threads.scenario.reply_blocks
  covers:
    - ontic.web.threads.req.reply_blocks
    - ontic.web.threads.req.prose_references
    - ontic.web.threads.req.evidence_fold
  given:
    - "a thread receiving paced Markdown with paragraphs, an indented fence, a loose list or a table, and a reply that names a path and an id"
  when:
    - "each prefix arrives, a later release extends the tail with bracketed inline code, the message ends, and a tool starts before the next message"
  then:
    - "every finished block has the same HTML as its portion of the final render and keeps its wrapper id"
    - "the parser sees only new blocks and the changed tail; each later delta sends bytes for the tail without resending the finished prefix"
    - "a trailing Evidence section never appears in the prose while streaming; both references target one sheet, and the turn's Evidence row lands under its last message"
- id: ontic.web.threads.scenario.reattach_without_fade
  covers:
    - ontic.web.threads.req.paced_page
  given:
    - "a running turn whose first paragraph went out and whose next one is held"
  when:
    - "a page opens /chat/triage-pm, and then the idle wait lets the held text out"
  then:
    - "the page shows the open message without `data-streaming`, and marks it once the live release lands"
- id: ontic.web.threads.scenario.streamed_keeps_fade
  covers:
    - ontic.web.threads.req.paced_page
  given:
    - "/chat/triage-pm open on a live session"
  when:
    - "a reply streams in, its message ends and the turn ends"
  then:
    - "`#msg-<id>-text` still carries `data-streaming`, so the last block faded like the others, and it sits in `article#msg-<id>` right after `#msg-<id>-head`, the ids each release patched in place"
- id: ontic.web.threads.scenario.follow_once_per_turn
  covers:
    - ontic.web.threads.req.paced_page
  given:
    - "/chat/triage-pm open on a live session"
  when:
    - "turn 1 writes text and starts two tools, turn 2 writes only text, and turn 3 asks for approval"
  then:
    - "the page gets `thread:follow` once in turn 1, never in turn 2 and once in turn 3"
- id: ontic.web.threads.scenario.follow_without_turn_started
  covers:
    - ontic.web.threads.req.paced_page
  given:
    - "/chat/triage-pm open on a live session whose harness stamps no turn_started, as Claude, Codex and ACP do on a prompted turn"
  when:
    - "turn 1 writes text and starts two tools, turn 1's first tool event reaches the page again, turn 2 starts a tool, and turn 3 asks for approval"
  then:
    - "the page gets `thread:follow` once in turn 1, none for the repeated event, once in turn 2 and once in turn 3"
- id: ontic.web.threads.scenario.follow_leaves_reader
  covers:
    - ontic.web.threads.req.paced_page
  given:
    - "/chat/triage-pm open on the fake harness, their message just sent and pinned 24 px under the header while the reply is still shorter than the screen"
  when:
    - "they scroll 300 px up with the wheel, and then the turn's first tool starts while the reply keeps streaming (scripts/pace_probe.sh anchor-up)"
  then:
    - "the tool's row lands inside the 20 patches the probe tracks, and their first visible element moves at most 1 px over them, at 1440 and at 390"
- id: ontic.web.threads.scenario.shown_files_inline
  covers:
    - ontic.web.threads.req.shown_files
  given:
    - "a stored turn where the Triage PM said \"Here they are.\", showed lib/long.ex at 1-100 of its 120 lines and the 3-line lib/short.ex, then said \"The long one folds.\""
  when:
    - "the owner opens /chat/triage-pm"
  then:
    - "the files stand between the two messages, not only in the drawer: lib/long.ex reads lines 1-100 of 120, elixir and Copy, and shows 20 lines with Show all 100 lines; lib/short.ex reads 3 lines, whole"
    - "once lib/short.ex is deleted, a reload reads \"Could not show lib/short.ex: no such file.\" where its block stood"
- id: ontic.web.threads.scenario.home_place_holds
  covers:
    - ontic.web.threads.req.home_place
  given:
    - "Home open with 57 items waiting, and 25 on the page with tall notes below them (test/browser/phone/wave14_home_place.js)"
  when:
    - "the owner scrolls down Home and up again, then settles rows there, in the middle of the list, at the end of a tall note, on the page's last row, and patches to the chief's thread and back"
  then:
    - "the page stays at the top, and elsewhere the row they read moves at most 2 px, at 1440 and at 390"
- id: ontic.web.threads.scenario.returns_to_last_seen
  covers:
    - ontic.web.threads.req.last_seen_spot
    - ontic.web.threads.req.last_sent_jump
  given:
    - "a thread with 40 turns that they last looked at after the 22nd, whose last message of theirs is the 4th, and a linked thread that gained 30 messages since they left (test/browser/phone/wave16_unread_jump.js)"
  when:
    - "they open each, read on, tap the count, read above while three more messages arrive, and tap Last turn, open the thread twice more without reading on, open its 8th turn once they read it all, and open a linked thread that gained 120 or 400 messages"
  then:
    - "each opens with the first new message on the screen and the count beside the arrow; the count falls as they read, a tap lands at the end without it, three arrivals count 3, and the jump lands on their own message; opening it again finds the same row and count, the 8th turn has nothing new, and 120 or 400 linked messages count as new each time, at 1440 and at 390"
- id: ontic.web.threads.scenario.reread_holds
  covers:
    - ontic.web.threads.req.follow_on_intent
  given:
    - "/chat/triage-pm open on the fake harness and following a reply that streams past a screen"
  when:
    - "they turn the wheel 100 px up, less than the 160 px that used to snap back, and 10 more patches land (scripts/scroll_check.sh reader)"
  then:
    - "their scroll position and their first visible entry move at most 2 px over them, at 1440 and at 390"
- id: ontic.web.threads.scenario.composer_keeps_end
  covers:
    - ontic.web.threads.req.follow_on_intent
  given:
    - "/chat/triage-pm open at its end"
  when:
    - "they write six lines into the composer (scripts/scroll_check.sh composer)"
  then:
    - "the newest entry still ends above the dock's top, at 1440 and at 390"
- id: ontic.web.threads.scenario.pill_lands
  covers:
    - ontic.web.threads.req.follow_on_intent
  given:
    - "/chat/triage-pm following a reply that asks for approval and keeps streaming, the reader scrolled to the top so the ask sits below the band"
  when:
    - "they tap the ask pill and more patches land (scripts/scroll_check.sh pill)"
  then:
    - "the ask lands between the header's bottom and the dock's top, has focus, flashes only once the scroll has arrived, and is still there after the patches, at 1440 and at 390"
- id: ontic.web.threads.scenario.switch_lands
  covers:
    - ontic.web.threads.req.follow_on_intent
  given:
    - "/chat/triage-pm open, scrolled up"
  when:
    - "they follow the rail's link to another thread (scripts/scroll_check.sh switch)"
  then:
    - "the first frame that shows the other thread is within 2 px of its end"
- id: ontic.web.threads.scenario.typing_reads_no_layout
  covers:
    - ontic.web.threads.req.typing_off_layout
  given:
    - "/chat/triage-pm open while a reply streams"
  when:
    - "they type 20 characters into the composer, under a Chromium trace (scripts/scroll_check.sh typing)"
  then:
    - "no layout runs inside an input or key event, and the field still grows a line at a time"
- id: ontic.web.threads.scenario.turn_spine_marks
  covers:
    - ontic.web.threads.req.turn_spine
    - ontic.web.threads.req.turn_jump
  given:
    - "the Env PM's stored conversation of two prompts, the second after a resume at High effort"
  when:
    - "the owner opens /chat/env-pm"
  then:
    - "the page carries `#thread-rail`, ignored by LiveView, with its marks aria-hidden, `#rail-reveal` on rail:reveal, one `#turn-index-toggle` in More controlling `#turn-index`, whose rows wait in a template; both prompts carry their stamped time and the divider \"Claude Opus · High\" carries its own, and the page's main node count stays inside its budget"
- id: ontic.web.threads.scenario.turn_spine_reads_no_layout_while_typing
  covers:
    - ontic.web.threads.req.turn_spine
    - ontic.web.threads.req.typing_off_layout
  given:
    - "a thread on a 1440 px desk with the spine showing while a reply streams"
  when:
    - "they type into the composer and the reply's deltas arrive"
  then:
    - "the hook reads layout only on #main's scroll frames and on a width change; it never uses an IntersectionObserver or watches a subtree, and a tick or row hands the entry to #rail-reveal after ontic:reveal"
- id: ontic.web.threads.scenario.shown_charts
  covers:
    - ontic.web.threads.req.shown_charts
    - ontic.web.threads.req.part_budget
  given:
    - "A chart call between two agent messages and a second chart backed by a JSON file."
  when:
    - "the owner picks Table or opens the thread again after the file changes."
  then:
    - "Table starts with 20 rows in the thread flow. Show all reveals row 25 and Show less hides row 21 again. On reopen the charts return to their place. A quiet lamp marks changed data, and it says the chart shows current values when the reread succeeds. The charts add no markdown work."
- id: ontic.web.threads.scenario.ticket_chip_opens_drawer
  covers:
    - ontic.web.threads.req.ticket_chips
  given:
    - "a board holding app-ab12, whose description names app-cd34, and app-cd34, and the Triage PM's thread"
  when:
    - "the agent replies \"Fixed in app-ab12, see `app-cd34`, and app-zz99 is next.\", the owner taps the app-ab12 chip and closes the drawer, then a board gains app-zz99"
  then:
    - "app-ab12 and app-cd34 read as chips and app-zz99 as text; the drawer names Quiet the poller at once, then shows the board, a chip for app-cd34 and Open ticket to /tickets/work/app-ab12, outside #entries; after the board change app-zz99 is a chip"
- id: ontic.web.threads.scenario.ticket_board_warms
  covers:
    - ontic.web.threads.req.ticket_chips
    - ontic.web.threads.req.thread_cost
  given:
    - "a thread whose stored replies name bw-7q2, which no board holds"
  when:
    - "a board state notice arrives, then a board gains bw-7q2, then the same board's change arrives again"
  then:
    - "the first notice inserts nothing; the board gain redraws only the agent messages naming bw-7q2, as chips, with no markdown call; the repeat inserts nothing"
- id: ontic.web.threads.scenario.find_jumps_to_an_older_turn
  covers:
    - ontic.web.threads.req.thread_find
  given:
    - "Env PM's thread over a stored Claude session of 30 turns, which loads its newest ten; turn 25's reply, turn 4's prompt and turn 3's reply hold \"needle\""
  when:
    - "the owner opens Find from the header, types needle, then taps Older match, presses Enter, presses Shift+Enter, searches for something no turn holds, and presses Escape"
  then:
    - "the count reads 1 of 3 and the page lands on turn 25's reply; then 2 of 3 on turn 4's prompt, which one load brought into the window; then 3 of 3 on turn 3's reply with turn 30 still drawn and no Show earlier left; then 2 of 3; then No matches with Older match disabled; then the bar is gone and the toggle reads closed"
```

```spec-verification
- kind: tagged_tests
  covers:
    - ontic.web.threads.req.turn_outcome
    - ontic.web.threads.req.restart
    - ontic.web.threads.req.starter_recall
    - ontic.web.threads.req.code_mode_script
    - ontic.web.threads.req.fast_tier
    - ontic.web.threads.req.composer_refusal
    - ontic.web.threads.req.move_card
    - ontic.web.threads.req.wake_quiet
    - ontic.web.threads.req.notices_together
    - ontic.web.threads.req.live_reply
    - ontic.web.threads.req.subagent_model
    - ontic.web.threads.req.compact_divider
    - ontic.web.threads.req.question_card
    - ontic.web.threads.req.side_chat
    - ontic.web.threads.req.settle_snooze
    - ontic.web.threads.req.thread_section
    - ontic.web.threads.req.composer_chips
    - ontic.web.threads.req.composer_quota
    - ontic.web.threads.req.session_info_usage
    - ontic.web.threads.req.selection_quote
    - ontic.web.threads.req.file_attachments
    - ontic.web.threads.req.paste_fold
    - ontic.web.threads.req.thread_find
    - ontic.web.threads.req.turn_spine
    - ontic.web.threads.req.turn_jump
    - ontic.web.threads.req.turn_provenance
    - ontic.web.threads.req.edge_commands
    - ontic.web.threads.req.remote_messages
    - ontic.web.threads.req.thread_groups
    - ontic.web.threads.req.group_picker
    - ontic.web.threads.req.new_thread
    - ontic.web.threads.req.new_where
    - ontic.web.threads.req.project_picker
    - ontic.web.threads.req.edit_agent_inline
    - ontic.web.threads.req.worker_card
    - ontic.web.threads.req.remote_thread
    - ontic.web.threads.req.linked_late_answers
    - ontic.web.threads.req.remote_first_page
    - ontic.web.threads.req.remote_find
    - ontic.web.threads.req.remote_thread_api
    - ontic.web.threads.req.thread_acts
    - ontic.web.threads.req.linked_owner_words
    - ontic.web.threads.req.linked_commands
    - ontic.web.threads.req.linked_find
    - ontic.web.threads.req.linked_info
    - ontic.web.threads.req.linked_messages
    - ontic.web.threads.req.linked_header
    - ontic.web.threads.req.linked_speaker
    - ontic.web.threads.req.linked_agent
    - ontic.web.threads.req.linked_tabs
    - ontic.web.threads.req.linked_turn
    - ontic.web.threads.req.older_part
    - ontic.web.threads.req.linked_part
    - ontic.web.threads.req.linked_history
    - ontic.web.threads.req.linked_artifacts
    - ontic.web.threads.req.linked_shown
    - ontic.web.threads.req.linked_diff
    - ontic.web.threads.req.linked_plan
    - ontic.web.threads.req.remote_activity
    - ontic.web.threads.req.remote_files
    - ontic.web.threads.req.remote_thread_usage
    - ontic.web.threads.req.thread_place
    - ontic.web.threads.req.session_info_watches
    - ontic.web.threads.req.page_budget
    - ontic.web.threads.req.image_attachments
    - ontic.web.threads.req.image_copy
    - ontic.web.threads.req.helper_lines
    - ontic.web.threads.req.helper_thread
    - ontic.web.threads.req.stop_what_it_started
    - ontic.web.threads.req.home_placeholder
    - ontic.web.threads.req.one_socket
    - ontic.web.threads.req.quiet_answers
    - ontic.web.threads.req.entries_and_chips
    - ontic.web.threads.req.one_line_tool_rows
    - ontic.web.threads.req.plan_bar
    - ontic.web.threads.req.rendered_markdown
    - ontic.web.threads.req.thread_lane
    - ontic.web.threads.req.prose_references
    - ontic.web.threads.req.evidence_fold
    - ontic.web.threads.req.subagent_strip
    - ontic.web.threads.req.subagent_evidence
    - ontic.web.threads.req.subagent_transcript
    - ontic.web.threads.req.own_work
    - ontic.web.threads.req.phone_width
    - ontic.web.threads.req.activity_copy
    - ontic.web.threads.req.call_detail
    - ontic.web.threads.req.composer_keys_and_draft
    - ontic.web.threads.req.message_once
    - ontic.web.threads.req.kept_messages
    - ontic.web.threads.req.send_in_new_thread
    - ontic.web.threads.req.linked_new_thread
    - ontic.web.threads.req.seen_while_visible
    - ontic.web.threads.req.since_card_before_session
    - ontic.web.threads.req.first_message_starts_session
    - ontic.web.threads.req.one_session_every_device
    - ontic.web.threads.req.queued_mid_turn
    - ontic.web.threads.req.stop_redirects
    - ontic.web.threads.req.end_session
    - ontic.web.threads.req.never_interrupts
    - ontic.web.threads.req.reattach_once
    - ontic.web.threads.req.per_thread_state
    - ontic.web.threads.req.chips_follow_facts
    - ontic.web.threads.req.linear_scanners
    - ontic.web.threads.req.honest_connection
    - ontic.web.threads.req.one_home_tick
    - ontic.web.threads.req.approval_object
    - ontic.web.threads.req.workbench
    - ontic.web.threads.req.workbench_frames
    - ontic.web.threads.req.workbench_place
    - ontic.web.threads.req.answer_buttons
    - ontic.web.threads.req.lineage
    - ontic.web.threads.req.turn_end_lines
    - ontic.web.threads.req.retry_allowed_profiles
    - ontic.web.threads.req.harness_select
    - ontic.web.threads.req.composer_switch
    - ontic.web.threads.req.switch_dividers
    - ontic.web.threads.req.harness_marks
    - ontic.web.threads.req.permission_toggle
    - ontic.web.threads.req.session_info_in_view
    - ontic.web.threads.req.slash_menu
    - ontic.web.threads.req.session_mcp
    - ontic.web.threads.req.session_skills
    - ontic.web.threads.req.deep_links
    - ontic.web.threads.req.thread_lists
    - ontic.web.threads.req.phone_nav
    - ontic.web.threads.req.sessions_list
    - ontic.web.threads.req.session_reader
    - ontic.web.threads.req.continue_session
    - ontic.web.threads.req.turn_anchors
    - ontic.web.threads.req.gone_from_storage
    - ontic.web.threads.req.pages_copy_nothing
    - ontic.web.threads.req.discoverable
    - ontic.web.threads.req.thread_cost
    - ontic.web.threads.req.async_history
    - ontic.web.threads.req.window_history
    - ontic.web.threads.req.earlier_history
    - ontic.web.threads.req.prompt_preview
    - ontic.web.threads.req.stored_call_lookup
    - ontic.web.threads.req.bounded_conversation_output
    - ontic.web.threads.req.paced_page
    - ontic.web.threads.req.shown_files
    - ontic.web.threads.req.follow_on_intent
    - ontic.web.threads.req.last_seen_spot
    - ontic.web.threads.req.last_sent_jump
    - ontic.web.threads.req.home_place
    - ontic.web.threads.req.typing_off_layout
    - ontic.web.threads.req.shown_charts
    - ontic.web.threads.req.part_budget
    - ontic.web.threads.req.shown_widgets
    - ontic.web.threads.req.widget_comments
    - ontic.web.threads.req.widget_annotator
    - ontic.web.threads.req.remember
    - ontic.web.threads.req.message_menu
    - ontic.web.threads.req.message_reference
    - ontic.web.threads.req.message_diagnose
    - ontic.web.threads.req.entity_links
    - ontic.web.threads.req.delegated_holds_queue
    - ontic.web.threads.req.inspector_context_and_continuity
    - ontic.web.threads.req.cockpit_flows_and_peek
    - ontic.web.threads.req.activity_own_workers
    - ontic.web.threads.req.activity_linked_workers
    - ontic.web.threads.req.activity_runs_on
```
