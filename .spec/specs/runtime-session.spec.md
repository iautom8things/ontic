# Session runtime: launch, lifecycle, recovery and records

A session is one live run of an agent definition on one harness. Ontic starts sessions itself, with no terminal panes, and every start goes through `Ontic.Runtime.start_session/2`: it checks that the profile is on, issues the session's MCP bearer, builds the launch and starts the harness process. Callers are a chat thread (on the first message), workers, evals, backfill extractors, quota Retry and Recovery. Each live session is one GenServer around `Ontic.Runtime.Session.Core`, a pure reducer that owns status, end reasons, seq stamps, the reattach ring and the idle and hang timers as effects. `Ontic.Context` builds what a fresh session knows: the context block, the since list and the handoff.

The spec's Runtime Must Haves drive this subject. Ontic keeps a record of every session (agent, definition version, harness, model, profile, start and end, why it ended, usage). A crash or hang ends only that session, and their next message resumes by id or starts fresh with a handoff. A reboot or app restart mid-turn resumes by id where the harness can, and otherwise ends the session as host restarted so the next one gets the handoff. A chat agent has at most one live session, which ends when they end it or after the idle interval with no running turn and no new message, and their next message after that idle end resumes it by id where the harness can, so the conversation keeps its working memory. When no session is live, the next one already knows the project and opens with "since you were here". The red team found the gaps this subject closes: the hang timer ended sessions that were waiting on the owner (04a T8), extractor and eval sessions collided in the Registry (T16), Recovery and Oban both restarted an extractor (T17), mid-turn messages and reattach had no rules (T21), detached children outlived the session (T28), and one runaway output line could eat the BEAM's memory (T32). 04b T5 and T13 asked for a pure core, a fake harness and time passed in, so every rule here is a table or property test, and only process behavior needs the host tier.

Readings 12 and 14 of the refined plan apply. A message they send while a turn runs waits in Ontic and goes at the turn's end, Stop, then a message, redirects, and Send now on a waiting message does both in one tap. A deploy restarts running turns, which resume by id or end with the handoff. The session inbox holds queued and system messages as rows so they survive a restart. This spec clears a row's text once it is delivered, so the inbox never keeps a copy of what the harness already stores, in line with pointers not copies.

Three stages advance this subject. S0e answers what the process rules rest on: erlexec stdin with large lines, `:kill_group` on a BEAM SIGKILL, and whether `ps eww` on macOS shows the environment of their own processes. It does only for binaries outside SIP: /bin/zsh, /bin/sh and /bin/sleep show none. So the reaper takes the union of an environment scan and a cwd scan of orphaned processes, as the C1 ticket set out. B1 creates the `sessions`, `turns` and `mcp_tokens` tables as records. C1 builds the rest. Path note: C1 picked `Ontic.Runtime.Launch` in lib/ontic/runtime/launch.ex, the name 05b, the ADR, visibility and floor use, and the surface list says so.

Out of scope: the four harness transports and their resume, quota and exit parsing (C2, G1, G2, H), the gate, holds and the tool-call cross-check (C3), the thread page, the since card and reattach rendering (C4a), and the quota Retry object (D2). Once C2 lands, the handoff also carries the last records of the harness session, read from its own transcript file.

```spec-meta
id: ontic.runtime.session
kind: module
status: draft
summary: "Runtime.start_session/2 is the only launch path: it checks that the profile is on, issues the MCP bearer, builds the launch and starts the process. Session.Core is a pure reducer that owns status transitions, exactly one end reason per path (finished, ended by them, idle after the configured interval, crashed, hung, host restarted, error), strictly increasing seq stamps and timers as effects, with the hang timer paused while the session waits on the owner. The hang timer cancels the turn and keeps a chat or worker session live when the cancel works, and ends the session as hung only when it does not. The next message after an idle end resumes the session by id where the harness can. Launch.build is pure: shims by absolute path (never cl or gx), ONTIC_SESSION, ONTIC_MCP_URL, ONTIC_MCP_TOKEN and ONTIC_GATE_URL in env, the cwd per project or worktree, no OS write fence, and no token in argv. Registry keys are {:chat, agent_id} (at most one), {:thread, thread_id} for each project thread, {:worker, ticket_ref} and {:session, id}. Prompts carry message ids; a per-session inbox delivers queued and system messages at the next turn boundary across restarts, and Send now jumps a waiting message ahead by stopping the turn. Recovery resumes by id where the harness can and otherwise ends the session as host_restarted so the next one gets the handoff, a BEAM SIGKILL leaves no harness or tagged child, and every transition writes a session record with definition version, harness, model, profile, usage and binary version. Context builds the context block, the since list and the handoff."
surface:
  - lib/ontic/threads/move.ex
  - lib/ontic/jobs/watch_tick.ex
  - lib/ontic/jobs/watch_reaper.ex
  - lib/ontic/watches/deliver.ex
  - lib/ontic/threads/onward.ex
  - lib/ontic/watches/reconcile.ex
  - lib/ontic/runtime.ex
  - lib/ontic/messages.ex
  - lib/ontic/runtime/inbox.ex
  - lib/ontic/runtime/inbox/row.ex
  - lib/ontic/runtime/records.ex
  - lib/ontic/sessions/turn.ex
  - lib/ontic/sessions/fill.ex
  - lib/ontic/sessions/compactions.ex
  - lib/ontic/runtime/session.ex
  - lib/ontic/runtime/session/core.ex
  - lib/ontic/commands.ex
  - lib/ontic/runtime/session/pace.ex
  - lib/ontic/markdown_blocks.ex
  - lib/ontic/runtime/reaper.ex
  - lib/ontic/runtime/session_tmp.ex
  - lib/ontic/runtime/recovery.ex
  - lib/ontic/runtime/launch.ex
  - lib/ontic/harness.ex
  - lib/ontic/harness/event.ex
  - lib/ontic/harness/command.ex
  - lib/ontic/context.ex
  - lib/ontic/context/checkpoint.ex
  - lib/ontic/context/snapshot.ex
  - lib/ontic/memory/start_list.ex
  - lib/ontic/context/handoff.ex
  - lib/ontic/context/since.ex
  - lib/ontic/jobs/session_distill.ex
  - lib/ontic/jobs/promise_wake.ex
  - lib/ontic/presence.ex
  - lib/ontic/sessions.ex
  - lib/ontic/threads.ex
  - lib/ontic/threads/pm_pilot.ex
  - lib/ontic/threads/thread.ex
  - lib/ontic/threads/starter.ex
  - lib/ontic/threads/tree.ex
decisions:
  - ontic.decision.one_launch_path
  - ontic.decision.domain_rule
  - ontic.decision.harness_transports
  - ontic.decision.pointers_not_copies
  - ontic.decision.split_endpoints
  - ontic.decision.deny_and_hold
  - ontic.decision.test_tiers
  - ontic.decision.friction_floor
  - ontic.decision.no_floor_run_free
```

```spec-requirements
- id: ontic.runtime.session.req.restart
  priority: must
  statement: "During an update drain, new launches return a retryable refusal and the session leaves pending prompts in the inbox until the drain lifts or the server restarts. On Claude, Codex, Antigravity and Grok, Restart waits for the current turn to finish and ends the chat as restarted without cancelling watches or spending a turn. Explicit session rotation (`Ontic.Runtime.rotate_session/2`, including automatic `:context_exhausted` rotation triggered from `Session.Core.handle/2`) synchronously captures a secret-screened `Ontic.Context.Checkpoint` from `Ontic.Context.Snapshot`, ends the session with reason `:handed_off` while preserving all active watches and PR watches and carrying queued inbox rows across `:handed_off`, enqueues `Ontic.Jobs.SessionDistill`, and optionally prewarms the fresh replacement session. External CLI sessions imported via `Ontic.ExternalSessions` / `Ontic.ExternalSessions.Attach` support zero-copy native resume with one-time `:takeover` context priming (`sessions.source`, `sessions.context_primed_at`, `sessions.external_path`). `Ontic.Context.Checkpoint` (`latest_for_session/1`, `sanitize_text/1`, `sanitize_multiline/1`, `truncate/2`) and `Ontic.Jobs.SessionDistill` strip `<ontic-context>` blocks and stray tags, internal `[Ontic: ...]` dispatch prefixes, and `## Evidence` sections, collapse excess whitespace, and truncate cleanly at sentence or word boundaries before secret screening. End session still cancels watches. The next message, including a worker notice, starts a fresh session on the current definition with the permitted recent turns. Never resume the restarted harness id. Restart waits for open approvals, background work, jobs and outstanding Codex steer replies. Accepted steers never replay. A failed replacement launch leaves waiting messages on the restarted chat for the next attempt. Messages queued during the final turn wake the fresh session and keep their order within the same agent, thread, project and domain."
- id: ontic.runtime.session.req.plain_thread
  priority: must
  statement: "A New thread with no project talks to the seeded plain chat agent (`Threads.default_agent/0`), in both the home and work seed sets: kind chat, `thread.*` plus the read-only `projects.list`, `status.threads` and `status.sessions` (ontic.domains.req.plain_thread_any_profile), no mcpd mounts, instructions to call thread_propose_project when the owner starts working on one of their projects. It has no chat of its own: Presence lists no canonical row for it, the Agents list hides it, and /chat/plain opens a New thread once its page is connected, so a GET alone makes none. Its threads wear their harness's mark (`Icon.mark_for/1` gives :harness), speak as their harness and offer no Edit agent. The chief of staff's chat and existing standalone threads keep their agent."
- id: ontic.runtime.session.req.changed_instructions
  priority: must
  statement: "Codex, Antigravity and Grok take instructions on a new session alone. When a session resumes a conversation there and the agent's instructions differ from those of the conversation's newest session that ran a turn, its first prompt carries the new ones in the context block and says that they replace the old. The session names the version it runs, so the next one carries none. A session that ended before its first turn does not count. Claude takes them at every start and carries none."
- id: ontic.runtime.session.req.thread_place
  priority: must
  statement: "The owner moves a started thread to another project, folder or both on this machine, and it goes on there with its conversation (`Ontic.Threads.Place.go/3`). The move saves the new place on the thread and the session whose conversation it takes along (`carry_from_id`). A running turn ends first, messages behind it start the next session, and a move back before that ends nothing. The next session starts in the new folder and resumes that conversation whole on Claude, Codex and Antigravity, each tried on a real session. Its first prompt carries the context block with what the move changed, and the instructions of a new agent where the harness takes none on a resume. Grok, a changed login and a store that is gone take the handoff (req.handoff). This holds for every pair of projects, whatever their marks. A new worktree is made before anything ends: until it is ready the thread goes on where it was, and one that cannot be made puts the thread back there with the reason. No file moves and no folder is removed. A move is refused only for a folder that is not there, one another live session works in, or a new worktree of a project with no repo. A thread that leads its project leads the next one too, unless another conversation leads that. A restart during the turn continues it in the new place."
- id: ontic.runtime.session.req.thread_away
  priority: must
  statement: "The owner moves a thread to another of their machines, or from there to this one, and it goes on there under its name with its conversation (`Ontic.Threads.Away`). `Ontic.Jobs.ThreadAway` runs the move on the machine they look from: it waits until the turn is over and no message of theirs waits, ends the session, brings the conversation's file over and links the old thread to the new one. The move's id is the new thread's id, so a step that runs twice makes one thread. Claude and Codex go on from the file whole, but a Codex file with sealed reasoning only on the same account. Otherwise, and on Antigravity and Grok, the next session there takes a summary. A file that is there already is replaced only by one that starts with it, and one that went on by itself is left as it is. The new thread takes the login of the same account there, the model when that machine offers it, a folder of its own and the place of a lead that the project there does not have. The first prompt there says the machine and the folder it runs in now, that it no longer runs on the old one, and that its earlier files are still there. A machine it went on to already takes it no second time. Its subscriptions to events go along (ontic.events.along). Files and watches stay with the old thread, which keeps its history and in which the owner can go on. What wakes it follows the thread (ontic.runtime.session.req.wake_follows). A move is taken back while it waits, and also once no attempt has touched it for 20 minutes, since its job is gone then. One that arrives after all still links the old thread. One that fails leaves the thread where it is, with the reason. The other machine deletes the conversation of a move it refuses, and of one that never made its thread after a day. The other machine's grant of domains holds for both ends."
- id: ontic.runtime.session.req.thread_adds_project
  priority: must
  statement: "A move to a machine that does not have the thread's project can add it there first (`Ontic.Projects.AddThere`). The place menu asks that machine whether it can take the project (`Ontic.Projects.Setup.offer/2`), and its row then says that a tap adds it and moves the thread, or why it cannot. The machine the owner looks from asks and sets up. So a project of a linked machine comes to this one, one that is here goes to a linked one, and one of a linked machine goes to a third only when it is here too. After the tap `Ontic.Jobs.ThreadAway` sets the project up by itself, while the thread goes on here, and only then enqueues the move into it. A second attempt finds the same project. A machine with no checkout of its repository clones it first (ontic.agents.project_clone), and the job looks every few seconds whether the clone is whole. When it cannot be added, or that machine does not answer after five attempts, the thread stays with the reason. A move that is taken back in between moves nothing and stops a clone, and a project that was added stays."
- id: ontic.runtime.session.req.thread_fetched
  priority: must
  statement: "A thread whose card offers a move (move_thread of ontic.attention.answer_acts) to a machine that only connects to this one is fetched by that machine, since it reaches both, and this one sends it no act. The owner taps the card there. That machine first puts its own `Ontic.Jobs.ThreadAway` in the queue, with the id of the tap, and sends that id with the answer. This machine takes the answer from that machine alone, and only with such an id. The job looks for the first time after 7 seconds and then every 3. It asks this machine about its tap each time: the answer is held here and has not begun, it has begun, or there is none. Only after it has begun does the job look for the project there, add it when it is missing, and fetch the thread. An answer that was lost, refused or taken back, and one of another tap, count as none, and the job ends, stops a clone it began and says nothing here. While the thread waits, this machine notes when it was last asked. After a minute without a word the thread stays, its card is open again and says that the machine went away, so a job that wakes later finds nothing to fetch. A thread that is on its way already is settled as every other one (ontic.runtime.session.req.thread_away). A machine whose Ontic lacks the step card_move is not offered. One that lets no snapshot be read is asked for its step and its projects on its open stream (ontic.platform.open_line), and is not offered when it lacks the project."
- id: ontic.runtime.session.req.thread_starter
  priority: must
  statement: "A thread keeps who started it (`started_by`: owner, agent or routine) and, when an agent did, that agent's name as a work session may read it (`starter_name`) and the conversation it did it from (`Ontic.Threads.Starter`): a thread of this machine as `parent_thread_id`, without a foreign key, and an agent's own chat, a worker or a conversation of another machine as `opener` (`chat:<agent id>`, `worker:<ticket ref>`, `<machine>:<key>`). A helper stands for the conversation that asked it. `thread.open` and a create call that names a `starter` start an agent's thread, a routine its own (`Ontic.Schedules.Target`). Everything else is the owner's, also the same create call without a starter, which is how their New page on another machine starts one. A thread that an older release writes reads as theirs. The project's lead is never stored as a parent. `owner_last_wrote_at` is when the owner last wrote in the thread, or started it, and nil when they never did. Only a message of theirs moves it (`Ontic.Runtime.Inbox.put/2`): no agent's, watch's, routine's or system message, no decision on a card and no message that names a `starter`. A move to another machine takes all of it along, with the parent as an opener on the old machine, and leaves out a parent of the other domain with its name. Rows from before are filled from each thread's first message: thread.open is an agent's, all else the owner's, and the time from their stored messages, else when the thread was made."
- id: ontic.runtime.session.req.thread_tree
  priority: must
  statement: "`Ontic.Threads.Tree.read/2` says for every row which row it stands under and what is active and done below it. A thread stands under the conversation it was started from, a worker under the one that started it. A conversation without a row, settled, snoozed, archived or gone, hands what is under it to the one above it. A thread an agent started that finds no row this way stands under the conversation that leads its project (`Ontic.Projects.Lead.chat/2`), and without one has a row of its own. A lead always has its own. Active is a thread, worker or helper that works or waits on the owner. Done is a child thread at the earlier of settled_at and archived_at, archived ones included, a worker whose session is over at merged_at, else when its session ended as finished or idle, and a helper when its session ended so. A stopped, dismissed or crashed worker is not done. Each counts once for every row above it, on the machine that ran it, over the last 24 hours and 7 days, and apart by domain. All rows are read with one query per table, never one per thread, and a loop ends. For a worker it also says the name that the conversation which started it has now, or the name its start gave for an agent on another machine, and none when the owner started it."
- id: ontic.runtime.session.req.move_into_project
  priority: must
  statement: "`Ontic.Threads.Move.propose/4` stores one open thread_move item per thread (a new one settles the last), which counts as waiting on the thread's row; it refuses a thread already in a project or bound to a worktree, one for which the owner chose Stay before, an agent of a project and an unknown project. `Threads.accept_project/4` moves the thread in one change: a chosen profile pair saved first, the project's domain rule checked, the thread filed under the project and handed to its PM (`project.lead_agent_id`), and for a project with a repo bound to a new Ontic worktree on thread/<last 6 of its id> through WorktreeCreate, never the main checkout; then the live session ends. The next session's previous session is the thread's newest whoever spoke in it, and route/5 resumes only for the same agent, the same service tier and, in a bound worktree, that worktree's cwd, so a thread handed to a PM, moved into a worktree or switched on or off Fast starts fresh with the handoff."
- id: ontic.runtime.session.req.watch_wake
  priority: must
  statement: "Worker session admission spends the PM instruction and stores the kickoff in the same transaction. Recovery reopens that reservation even before a harness id exists. PM handoffs use the canonical inbox. At turn claim the runtime discards a superseded instruction or a disabled pilot notice and rechecks project policy. Each watch wake records its watch id and run on the turn at inbox delivery. Each repeating wake counts toward its target's wakes of the day, which Schedules and Settings show. The owner can set a daily limit in Settings (`watch_daily_cap`), which is off by default. With one, repeating watches reserve one wake under it until local midnight. Only sent messages attribute turns. When pending reservations fill the daily budget, a competing watch checks again in 60 seconds or at local midnight, whichever comes first. When committed wakes reach the limit, it checks again every five minutes, so a new limit counts at once. Cancellation, expiry and loss of the target refund only abandoned reservations under the daily budget lock. An executing delivery keeps its reservation until success or failure. A wake accepted into the inbox or a turn stays charged even if the tick crashes before recording the run. Before redelivery or a failure refund, a retry records an already accepted run without waking a replacement session. A repeating wake that times out retains its reservation through Stop and expiry while the original recipient can still process the call. A retry checks for acceptance before sending again and treats the recipient’s death without a receipt as a failure. Confirmed failures with no receipt refund their reservation. A retry after local midnight checks the limit again. A delayed change report recomputes the wait from the remaining quiet streak. Quota never holds a watch: no usage reading delays or refuses a wake. The daily limit does not affect timers, routines or PR events. Each night a job pauses a repeating thread watch after seven quiet days if no session in the thread has a visit in the last seven days. A watch's run reaches its target's newest session through one `Ontic.Jobs.WatchTick` job per active watch on the `watches` queue, delivered by `Runtime.send_peer/4` as a peer message that starts with \"Watch\" under the id `watch-<id>-<run>`, so it never reads as a command and a retried run starts at most one turn. Before sending a Personal watch, including a PR event or a timer expiry notice, delivery checks the recipient profile's current Personal access. A revoked session receives no message or queued text. Live and recovered sessions recheck access when each queued Personal watch reaches the front of the inbox. A claim locks the profile and then the live session before consuming the inbox row. An authorized live session takes the message. A session Recovery left idle wakes, an ended one resumes by its harness id, and a chat or thread that cannot resume starts fresh. The session holds no harness schedule while it waits, so the idle reap still applies. A repeating tick commits the run and exact recipient process before dispatch. A crash after dispatch keeps the reservation while that process can accept the call. Once the sender exits, a mailbox barrier that returns without a receipt releases the slot. The barrier runs before the transaction that settles the watch, and a barrier timeout, or an answer for another run or recipient, keeps the slot reserved. Late acceptance restores a settled thread just like immediate delivery. Ticks use short transactions, deliver outside row locks and fork no bw or other command. A tick ends the watch when the owner ended its target's newest session, its worker stopped, or its thread was archived (a merge or a removed worktree ends none, ontic.workers.over_by_owner), and expires a repeating watch past `expires_at`, telling only a live session why in either case. A timer never expires: it runs once, however late, and its message says how late it is. An archived thread receives no notice, inbox receipt or new prompt. The tick defers a worker's run 60 seconds while every worker slot is busy and the worker has no live session; and counts the next run from its own run, so a Mac that slept through several runs wakes the session once. A failed delivery waits 60, 180, then 600 seconds, and the fourth in a row fails the watch. A timer goes on every 15 minutes until it is a day late, and then the owner reads under Needs you that nobody took it. While Ontic waits to restart for an update, a run waits without counting as a failure. The last run says it is the last. If only a change can fit another wake before expiry, the prompt says so and the watch stays active until expiry or the report. Ticks snooze 5 seconds until `Ontic.Watches.Reconcile.boot/1`, which Recovery runs last, has expired overdue watches, requeued the ticks a stopped VM left executing and given each active watch a job. The owner's End session (`end_session/2` with `:ended_by_owner`), a worker's stop and a thread's archive end the target's active watches. Routines and command routines reach their agent through the same delivery, and a personal command's message is checked as a Personal watch is. When a launch is refused while Ontic drains for an update, their message waits 30 seconds and goes out again under the same id."
- id: ontic.runtime.session.req.wake_follows
  priority: must
  statement: "A wake finds the work where it is now. A timer, a routine, a PR event, a decision, a worker's or a helper's answer and an agent's message for a thread that moved to another machine never start the old copy. Each goes on through the outbox (`Ontic.Threads.Onward`) to the machine and thread that its `away` names. The outbox id comes from the wake's own id, so a repeat sends nothing more. Such a wake of Ontic's own waits past 24 hours while the machine is linked, and nobody is woken when it fails. A watch has one run waiting there, the newest. A machine the thread has left again passes the wake on. A personal wake goes only to a machine that takes personal messages. While the thread is on its way the wake fails for now and its sender tries again, and an agent reads \"That thread is moving to annex. Send it again in a few minutes.\" An agent on a linked machine that writes to the old copy reads where the thread went. The owner can still open the old copy, and a message to the id of its live session reaches it. A move that is still on its way is asked about on the other machine every two minutes (`Ontic.Threads.Away.settle/2`): one that arrived is linked, one that did not and that no attempt touched for 20 minutes stays here with the reason, and no answer changes nothing. A decision notice reaches its target's newest session through `Ontic.Watches.Deliver` as other wakes do, and a worker whose conversation is lost starts over with the handoff. With no thread moved, nothing is asked of another machine."
- id: ontic.runtime.session.req.image_messages
  priority: must
  statement: "A user message may carry thread image references. The inbox retains those references across queued delivery and replay while still clearing prompt text after delivery. The session passes the references with the prompt and each harness gets images in its native input format."
- id: ontic.runtime.session.req.agent_message_delivery
  priority: must
  statement: "Check the personal project boundary on direct names, session IDs and replacement sessions before waking a recipient. A held message cannot follow its recipient to another personal project. Local and remote deliveries check the effective recipient before launch and the final session before insertion. Before a chat or worker resumes, Runtime checks host and project policy, history, speaker, working directory and service tier. Recovery keeps the launch domain of an idle session it can reopen in place. A replacement requires authorization against its new launch domain before the old row ends. A resume uses the current domain of the saved profile. An ineligible resume checks the fresh chat before starting it. A peer can address a session UUID, a worker ticket (live before newest), or a chat agent by id, slug or case-insensitive name, in that order. A duplicate name, unknown destination, template, system agent without a session id, or the caller's session is refused with a reason. An idle recipient wakes. A starting or idle row Recovery left without a process resumes in place when its harness history is available. A running or waiting recipient takes it at its next turn boundary. An ended chat or worker resumes using its harness session, unless the worker's ticket is closed. A resumed worker keeps its ticket and worktree. An ended helper whose harness can resume it reopens in its own row through `Runtime.resume_for_message/1` and takes the message there, so its thread keeps its link; a send that races another to it finds it live under its own key and goes to the same session. If a chat cannot resume, or another session is live under the key, that session takes the message with a note for sender and recipient. An ended helper its harness can no longer resume, an ended extractor or eval cannot take it. An idle helper whose harness history cannot resume returns the same ended-session error on the first send. A leading command keeps its first word and bypasses the peer header and reroute note. A durable row left on a session during restart goes to the adapter once on recovery. A message from one domain to the other takes this same route at once (ontic.domains.req.cross_domain_notice). Only an ended worker of a personal board or project waits for the owner's yes in the chat before a work session wakes it."
- id: ontic.runtime.session.req.cross_domain_allowance
  priority: must
  statement: "A start that crosses domains honors `autonomy.cross_domain` and in-memory session allowances (`Ontic.Runtime.Gate.Rows.allow_cross_domain!/2` / `cross_domain_allowed?/2`) before it asks for a yes in the chat (ontic.domains.req.crossing_caution). Allow for this session on a cross-domain hold of an older build records an allowance in the gate's in-memory rows keyed by the sender session and the recipient's domain, and `cross_domain_allowed?/2` reads it with no database query. Allow once records none. Closing the sender session's row clears it with the session's other allowances, so a new session asks again."
- id: ontic.runtime.session.req.remote_message_sender
  priority: must
  statement: "Remote sends use the launch domain for the first key and require approval to switch domains. The receiving session checks the key against its launch domain. An ended chat or worker follows the live replacement by thread, canonical agent or ticket before checking the key. Without a replacement or resumable chat history, the current chat profile determines the key before launch. Remote sends and retries resolve the sender name for the delivery domain, including when approval switches keys. A recipient remapped to work loses personal labels immediately. A message from an agent on another of the owner's machines keeps that machine and the agent's cleaned name in `sender_instance` and `sender_name` on its `session_inbox` row and on the `turns` row of the turn it starts (`Session.Core` carries them through the turn's attribution to `Records`), beside the sender's session id there. Its prompt opens with \"[Ontic: <name> on <machine>, session <id>, sent this with <via>. Not from the owner.]\"; a command carries that line as its last paragraph under the unchanged `command-peer:<session id>:<message id>` id. `Inbox.deliveries/1` returns both columns, so a page names the sender from the row, never from the header, including after restart. Queued outbox rows store only the agent name in `sender_name` across key switches so a rollback cannot expose private titles. The wire computes the title at delivery. Pull filters queued rows by the requesting peer’s allowed domains before selecting the oldest twenty and computing labels. An operator key alone allows only work rows. The legacy `sender_name` stays work-visible. Only personal deliveries may carry `personal_sender_name`, which requires personal read access at insertion and dispatch. When an older personal delivery lacks separate labels and access narrows, the recipient sees Unknown agent. A work-launched session preserves a queued legacy work name on upgrade. Remote thread.open uses the supplied agent name when no separate label was sent. `messages.reply` in that turn goes back to that machine and session."
- id: ontic.runtime.session.req.agent_message_sender
  priority: must
  statement: "A peer message records the caller's session UUID and route on the inbox row and the turn it starts. Queued rows keep a work-safe header and sender name for rollback. Only authorized dispatch restores a personal title from metadata to the prompt, delivered row and turn. A work prompt uses the agent name for a personal sender thread, including on an approved reply. Peer headers, command history, owner hold cards and receipts name a chat by its thread title alone or by its agent when the title is absent, blank after cleaning or reserved. Local owner cards read the full title from `owner_target` and fall back to `target` on older holds. Shared hold summaries and the legacy `target` use the local agent name or the original remote address. Only `owner_target` keeps a returned target title, so queued system replies stay safe after a profile change or rollback. When a work peer asks to message a personal thread, the remote refusal carries only the agent name, so the sending machine uses that name on its owner card. Receipts use the current read scope. Work replies, notices, pending summaries and session handoffs use the agent name for a personal target thread, even when delivery is allowed. The same 60-character cleaning and reserved-name checks apply to thread titles. Runtime.info keeps the turn number in turn and returns the turn map with those fields in current_turn so a reply reaches that sender, even after it has ended. System rows and turns keep the route alone. The owner's and unprompted turns have neither field."
- id: ontic.runtime.session.req.agent_message_order
  priority: must
  statement: "Messages from one sender serialize recipient resolution, resume and inbox insertion. Waiting rows are ordered by insertion time and then UUID v7, so rows with the same timestamp are delivered in id order."
- id: ontic.runtime.session.req.launch_order
  priority: must
  statement: "`Runtime.start_session/2` is the only code that starts a session process under the session supervisor. In a quiet boot (ontic.platform.quiet_boot) it answers `{:error, :quiet}` and starts nothing. Otherwise it checks that the owner left the profile on (`Domains.refusal/1`) before it writes or starts anything, and a refusal names the disabled profile with no `sessions` row and no `mcp_tokens` row written. `Launch.build/3` computes effective `autonomy`, suppresses no host skills (`hidden_skills/0` is `[]`), appends `WritingRule` only on owner-facing `:chat`/`:thread`/`:side_chat` sessions, and passes `:run_free` to native Codex `HookPlan.argv/1` without locking `networkAccess=false` or `on-request`. A successful call leaves one `sessions` row, one `mcp_tokens` row for it and one harness process, and returns the session id. A failure after the bearer is issued, such as a missing executable or erlexec refusing the start, revokes that bearer, ends the row with end reason error, frees the registry key and leaves no harness process."
- id: ontic.runtime.session.req.project_threads
  priority: must
  statement: "Threads store the entire title after any required screening. Lists and headers display the first 120 Unicode code points. `Threads.get/1` only accepts hyphenated UUID strings as thread ids. A 16-byte agent slug cannot select a project thread. A new project thread takes its PM's permission on every harness unless the caller picks one, and a switch to Codex keeps the thread's permission. Neither changes the agent’s version history. A project can hold any number of chats with its PM beside the canonical one, each a row in the unaudited `threads` table (`Ontic.Threads`) with its own title, harness, profile, model, effort and permission picks, checked by `Ontic.Harness.Models.check/3` when saved, on any enabled login; an agent's title is screened for secrets first. `start_session/2` with `:thread_id` (or a resumed row that carries one) runs the PM under the key `{:thread, thread_id}`, in the thread's own workdir (or its bound worktree, ontic.worktrees.thread_binding), and records the thread on `sessions.thread_id`; the PM's canonical chat keeps a nil thread, and `live?({:chat, pm_id})` never counts a thread's rows. Each pick resolves resume, then the caller's options (quota Retry), then the thread, then the PM's definition, which no thread pick ever writes. For the model, a thread's row still live in the record (a wake or Recovery's relaunch) runs the model it ran on, and an ended one resumes on its thread's model when the thread runs its harness, else on its version's rule; neither runs the PM's model because the row's version is the PM's. The row of a thread's session holds the mode it runs in. A thread continues only its own chain: the session it resumes or hands off from is the newest of the same thread, and `Session.resumed?/2` requires the same thread. Recovery, `resume_for_message/1`, `wake_for_message/1` and a fresh start after a resume that cannot continue keep the thread. `Threads.archive/1` takes the thread's launch lock, ends its live session (and any row Recovery left live) as ended_by_owner and sets `archived_at`; a start for an archived thread answers `{:error, :archived}` and writes nothing until `Threads.unarchive/1`. A tool hold's or draft's decision and a helper's answer that reach an ended session of a thread continue in that thread, never in the PM's canonical chat."
- id: ontic.runtime.session.req.standalone_threads
  priority: must
  statement: "On a personal-only starter without a chat agent, the first owner New thread activates an enabled Ask-ready profile and creates the thread in one transaction. A project needs no lead: the owner's New thread in a project without one opens in that project with `Ontic.Threads.default_agent/0`, made the same way when missing. Skip disabled profiles before ranking personal mappings ahead of unmapped default or personal accounts in harness order. A standalone thread created on starter Codex also starts in Ask unless the caller picks. A thread may have no project (threads.project_id is nullable, with a partial index on (archived_at, inserted_at DESC) for standalone rows), so the owner can start talking before they know where it belongs. `Ontic.Threads.create_standalone/2` opens one on the named chat agent or `Ontic.Threads.default_agent/0` (the plain chat agent, req.plain_thread, else the chief of staff where the home seed set made one, else the oldest chat agent with no project, else the Operator), with that agent's current harness, profile, model, effort and permission unless picked, checked by `Ontic.Harness.Models.check/4`, on any enabled login; it writes no session. `start_session/2` runs it under `{:thread, id}` with no project, in `Ontic.Paths.thread_workdir(\"chief\", id)`. `Ontic.Threads.attach_project/3` moves any thread to a project, or takes it out with nil, keeping its picks, login, history and worktree. An agent of no project stays with the thread. A project's PM hands it to the new project's PM, or to `default_agent/0` when there is none, and the live session ends after its turn, so the next message starts fresh with the handoff. A thread's new row that resumes its harness session by id runs in the cwd that session ran in, so a standalone work chat filed under a work project keeps its conversation. When a chat on a work login enters or leaves a personal project, it starts a fresh harness session there. The handoff carries its conversation in, and the project's own turns stay behind when it leaves. `Ontic.Threads.list_standalone/1` lists them newest first, and `Ontic.Threads.label/2` reads a standalone thread with no title as New thread. `Ontic.Threads.name_from_message/3` names an untitled standalone thread after the owner's first message only when that message says something (`Ontic.House.substantive?/2`, ontic.house.req.substantive), so a greeting never becomes its title. The write checks that the stored thread still has no title or project. A stale send returns the saved thread and preserves any title and source another send or manual rename already wrote."
- id: ontic.runtime.session.req.registry_keys
  priority: must
  statement: "Live sessions register under `{:chat, agent_id}` for a PM's canonical chat, `{:thread, thread_id}` for a project thread's chat (ontic.runtime.session.req.project_threads), `{:worker, ticket_ref}` for workers and `{:session, id}` for extractor and eval sessions. An agent has at most one live chat session and a ticket at most one live worker: `start_session/2` for a key that is already live, including two calls that race, returns the live session's id and writes no `sessions` row, issues no bearer and starts no process. Extractor and eval sessions never share a key, so any number run beside each other and beside the same agent's live chat. A key is free again once its session ends, and `Runtime.lookup/1` answers nil for a key whose session process has died, even before Registry drops the key. `Runtime.live?/1` answers for each of these keys, and false for any other key, without raising. A worker's session records the project whose board holds its ticket (`:project`, kept on a relaunch for the same ticket) and the session that started it as `parent_session_id` when it resumes no other session by id."
- id: ontic.runtime.session.req.mcpd_registry_snapshot
  priority: must
  statement: "The live session registers its id and its mcpd launch nonce together in the existing Registry before the harness starts. Runtime.active_mcpd_sessions/0 reads those pairs from the Registry and excludes entries without a nonce and entries whose session process has died, including after a kill while Registry still holds the key."
- id: ontic.runtime.session.req.core_deterministic
  priority: must
  statement: "`Session.Core` maps a state and one input (a harness event, a command, a process exit or a timer message) to a new state and a list of effects. Called twice with equal arguments it returns equal results, whatever the system clock reads. It reads no clock and touches no process, file or database: the time arrives in the input, and timer arming, harness writes, record writes and broadcasts leave as effects."
- id: ontic.runtime.session.req.status_transitions
  priority: must
  statement: "A session's status is starting from launch until its first turn starts, running while a turn runs, waiting while a turn, or work that outlives it (ontic.runtime.session.req.work_outside_turn), waits on an unanswered approval request, idle between turns, and ended after its end. Every status change emits exactly one record write naming the new status. Ended is final: no later input changes the status."
- id: ontic.runtime.session.req.one_end_reason
  priority: must
  statement: "Every session ends once, with exactly one end reason. End session from the page gives ended_by_owner, and an owner that gives up on a session it drives names the real reason through `Runtime.end_session/2` (the eval runner gives hung for a turn past its limit and error for a run it abandons); the idle timer gives idle; the hang timer gives hung when the harness does not end the turn within the cancel wait, and always for an extractor or eval session; a harness exit during a turn gives what the harness module's `classify_exit` returns (crashed, quota, login_expired or error), and the core first ends that turn with `turn_failed` carrying the same reason and the detail \"Exit <status>\"; a `turn_failed` for a quota or an expired login gives quota or login_expired and records its `reset_at`; a harness switch gives harness_switched; Recovery gives host_restarted; an output line over the cap gives error; the owner closing a worker, extractor or eval session after its last turn gives finished. After the end, no exit, timer, event or second end changes the reason or `ended_at`, and the core emits no further record write. Readers also recognize ended_by_owner as an owner stop. Either spelling cancels the same session watches and starts a fresh Operator session on the next request."
- id: ontic.runtime.session.req.seq_strictly_increases
  priority: must
  statement: "The session stamps every harness event other than background job events with a per-session `seq` and an `at` before it broadcasts the event on the session's topic. Within a session the seqs strictly increase and never repeat, including after a Recovery resume, which continues from the row's `last_seq`. The in-memory ring holds exactly the stamped events of the running turn, in seq order, and is empty between turns."
- id: ontic.runtime.session.req.idle_timer
  priority: must
  statement: "With no running turn or message waiting, a session ends as idle after the configured idle interval (one hour by default) from when it starts, its last turn ends, or its last live work or job ends between turns. A turn start disarms the timer, and stale firings do nothing. If a live firing finds work, approvals, jobs or crons, it arms another configured idle interval. If it finds live children or leftover processes only, it first rechecks in five minutes. Both intervals come from config and can be set per session. The owner's next message to a chat agent whose last session ended as idle starts a new session row that resumes the idle session's harness session by id when the harness module's `resumable?` is true, so the conversation goes on with its working memory; otherwise it starts a fresh harness session. The session reader's Resume passes an ended chat session's row to `start_session/2` as `:resume`, and the new row resumes that harness session by id whatever the end reason when `resumable?` is true. It runs the agent's current definition version, so a permission, tool or mount taken away since stays away. While the agent has a chat row still live in the record, as Recovery leaves an idle session after a restart, `start_session/2` answers that `:resume` with `{:error, :live}` and writes nothing. Consecutive busy checks wait one, two and then three times the configured recheck interval, capped at three times until the normal idle timer is armed again."
- id: ontic.runtime.session.req.idle_holds
  priority: must
  statement: "Background job events update idle holds without hang timer changes or status changes, and are stamped like any other event so the page can show them. When the last job or live work ends between turns and neither kind remains, the idle timer starts a full configured interval. A successful CronCreate adds a recurring hold by default or a one-time hold when recurring is false. CronDelete removes a recurring hold first, or a one-time hold if there are no recurring holds. ScheduleWakeup adds a one-time hold. Each completed call counts once. A turn the agent starts between turns clears one one-time hold, even when that turn started for another reason. A live idle firing before the first turn or with a hold in the reducer skips the database and process checks. Otherwise, Session.still_busy?/1 checks in a separate task for live workers and helpers started by this session or an earlier row it resumed, and for processes Reaper.leftovers/4 finds. A resumed worker or helper still counts under its starter. A row in the session's own resume chain never holds its release. Those children and processes hold idle release. An answered helper also skips immediate close when the reducer holds it open or Session.still_busy?/1 finds children or processes, since an agent it asked hands over its answer before it ends itself. It looks again after 1, 5 and 30 seconds, unless a new turn began, and its idle timer remains armed. A result applies only while the idle token still matches, the status is idle, and there is no current turn or queued message."
- id: ontic.runtime.session.req.own_schedules
  priority: must
  statement: "A timer or loop of the program (job_started with shows timer or loop) holds the idle end and never a restart. When the agent starts a turn by itself, each one due by then rang: a timer is done, and a loop counts a round and takes its next time from its cron rule. A loop the agent paces itself ends with the turn that sets no next wake. `live_jobs/1` and `finished_jobs/1` give a page that opens later what runs and the newest 20 that ended."
- id: ontic.runtime.session.req.leftovers_dry_run
  priority: must
  statement: "Reaper.leftovers/4 (`Reaper.scan_snapshot/5`, `Reaper.managed_cwd?/1`) lists what the cleanup scan would match, plus descendants that left the harness group and their descendants. It excludes the harness group and the BEAM's ancestors and neither kills nor logs any processes. The idle scan skips `erl_child_setup` and `inet_gethost`, which every Erlang program such as a tool server keeps in groups of their own, and still counts what they started. Only for a Codex session, the idle scan also skips a direct child of the harness named `codex-code-mode-host`. Its descendants outside the group still count. Without a harness pid cleanup skips both exclusions."
- id: ontic.runtime.session.req.idle_hibernate
  priority: must
  statement: "An idle session process hibernates on replies and messages until work wakes it, as long as it has not finished."
- id: ontic.runtime.session.req.hang_timer
  priority: must
  statement: "During a turn, a session that gets no harness event for the configured hang interval (20 minutes by default), or for the longer of that interval and 60 minutes while a tool call it started has neither completed nor failed, a reply that ended for a call waits for it (`next_step`, also when the harness hides the call, as Claude hides a Code Mode script and the wait for one) or a subagent or workflow it reported is live, sends its harness a cancel. Before that it looks, beside the session and for at most 3 seconds, for a program that this session started after the turn began and that still runs, whatever the harness: a process below the harness or with its `ONTIC_SESSION` (`Ontic.Runtime.Reaper.working/4`, from /proc on Linux and ps on macOS). While it finds one, the turn goes on and it looks again every 5 minutes, up to 2 hours without an event. A look that fails counts as none found. An MCP server started before the turn does not count, and a server the turn itself left running does. ps on macOS shows whole seconds, so there a program that started up to two seconds before the turn may count too, and none that the turn started is missed. The prompt after a turn that stopped as hung starts with a line that Ontic stopped it, after how many minutes, not the owner, the names of the programs that may still run, never their arguments, and that the agent may go on. In a chat or worker session, when the harness ends the turn within the cancel wait (30 seconds by default), the turn ends with stop reason hung and the session stays live and idle, as after Stop, so their next message goes on in the same session. When the harness does not end the turn within the cancel wait, and always in an extractor, eval or helper session, the session ends as hung. Each event other than a background job event re-arms the timer. While the session waits on the owner's answer to an approval request the timer is paused, however long they take, and their answer, a deny carrying their note to the agent when they give one, re-arms it from that moment. No hang timer runs between turns. The thresholds and the cancel wait come from config and can be set per session."
- id: ontic.runtime.session.req.silent_turn
  priority: must
  statement: "On every harness, a turn that its harness ends as end_turn, max_tokens or refusal with no text but blanks and no tool call, approval, work, job or compaction is recorded with stop reason `no_text`, not as done, and Ontic logs a warning. It is not sent again. This holds for a turn that answers a message from the owner or an agent, a routine, a worker's first prompt or Recovery's continue line. A turn the agent began itself, a command of its harness, a watch, a pull request watch, a command routine, a worker notice, a swarm post and any other line Ontic sends may end in silence, and a turn that was stopped keeps the stop's reason."
- id: ontic.runtime.session.req.failed_turn_words
  priority: must
  statement: "On every harness, a turn that ends as turn_error or context_exhausted is recorded with the words of its last error notice (`turns.stop_detail`), so the thread says after a reload why it failed. `Ontic.Runtime.Records` screens them for secrets, takes each one out, and then cuts them at 500 characters. Words it cannot screen are not kept. A turn that ended any other way, and one from before Ontic kept them, has none. Only the thread shows them: no list, count or log line reads the column, and a linked machine gets them with the thread itself, by the rule its messages have."
- id: ontic.runtime.session.req.kept_plan
  priority: must
  statement: "A turn's end, also one that its session's end brings, is recorded with the last whole step list its agent wrote (`turns.plan`): each step's words and state, at most 100 steps. `Ontic.Runtime.Records` screens the whole list in one scan, a line for each step, takes each secret out, and then cuts each step at 300 characters. A list it cannot screen is not kept, nor one where a secret ran over two steps. An open step stays open. An empty list, no list, a turn from before Ontic kept it and one that a restart cut have none. Only the thread and the card of an idle worker show it: no count or log line reads the column, and a linked machine gets it with the thread itself, by the rule its messages have."
- id: ontic.runtime.session.req.message_ids
  priority: must
  statement: "Every prompt carries an Ontic message id. A prompt whose id the session has already accepted, from any device, is dropped: it adds no inbox row, writes nothing to the harness and starts no turn. The inbox enforces uniqueness for the life of the session. Core keeps queued ids and at most 256 finished ids, dropping the oldest finished id as each turn ends."
- id: ontic.runtime.session.req.queue_and_stop
  priority: must
  statement: "The event ending a turn identifies its session and turn sequence even when the next queued turn starts at the same instant. A message the running turn does not take (req.next_step) waits in the session's inbox, and waiting messages go to the harness in the order they arrived, each starting the next turn once the running turn ends. Stop during a turn sends the harness its cancel, the turn ends with stop reason cancelled, and the session stays live and idle; their next message starts a new turn in the same session. Send now on a waiting message stops the running turn the same way and makes that message the next turn, ahead of any other waiting message, which keep their order after it."
- id: ontic.runtime.session.req.next_step
  priority: must
  statement: "While a turn runs, the session hands waiting messages from the owner and from agents to a harness that says it can take them (`Ontic.Harness.steers/1`: `:turn` for Codex, `:step` for Claude, whose adapter says with `:next_step` events when another step follows, nil for Antigravity and Grok), in the order they arrived, and the agent reads each at its next step without the turn stopping. A peer message gets the same header and the same recheck of access as at a turn boundary. System messages and commands wait for the turn to end, and hold the owner and peer messages behind a command back with them. An agent's message also waits while an approval is open. Nothing is handed over after Stop, a pause or a switch. A handed-over message keeps its inbox row and text until the harness says the agent read it: only then is the row delivered, its text cleared and the read announced to the open pages and to the session that sent it. If the turn ends, is stopped or the session ends first, the harness takes the message back and it starts the next turn, or goes to the resumed session, once. Cancel on a handed-over message waits for the harness and withdraws it only when it was not read."
- id: ontic.runtime.session.req.notices_together
  priority: must
  statement: "Notices of workers (`via: \"workers.notify\"`) and of pull requests (`via: \"pr.watch\"`) that wait together run as one turn. When a turn starts and such a notice is the next message, the notices right behind it go with it, up to 20 and up to 16,000 bytes, and the rest wait for the next turn. The turn ends its list at the first message of another kind, so every message keeps its place, and it waits for no more to come. A single notice runs as before. Under one lock the session checks each notice by itself as at any turn boundary. One it may not read is marked skipped and falls out. The delivered mark of each of the others, the status and the one open turn commit together before the prompt goes out, and a prompt that does not go out gives every notice its text back. The prompt starts with \"[Ontic: <n> notices in one turn. Not from the owner.]\", then has each notice with its own header, in order. Of several notices about one pull request the newest stands in full. An older one whose every event a newer one replaces (checks by checks, a review by a review, all by a merge or a close) keeps its header and says that it is out of date."
- id: ontic.runtime.session.req.inbox_survives_restart
  priority: must
  statement: "The session inbox is a table, so queued messages and system messages (hold decisions, Recovery's continue line, the missed-question task) survive an app restart. A decision's answer that still waits to go out survives one too: boot inserts a job for each that is past its time (`Ontic.Jobs.DecisionAnswer.reconcile_boot/1`). The session serializes owner cancellation with dispatch and announces owner delivery only after the turn commits. Cancellation clears only an owner row the agent has not read, keeps its ID to prevent retries, and removes the live queue entry without starting a turn. Each row is delivered at most once, in the order the rows were inserted, in the running turn where the harness can take it (req.next_step), otherwise at the session's next turn boundary. A row undelivered when the app stopped is delivered after the session resumes if still authorized, and a row delivered before the stop is not sent again. At dispatch, including restart replay, the session locks the receipt and hold and checks the deadline in the same transaction that claims the inbox row and starts the turn. It checks expiry again after inserting the turn. If the deadline has passed, it rolls back the turn and discards the notice. It drops a patch approval if its receipt has expired or been used or the worker has ended. It clears that row without starting a turn and continues with the queue. Once a row is delivered its text is cleared. At revocation, even the previous release sees no waiting Personal notification. Concurrent inserts and Personal dispatch lock the profile for share before touching the inbox. Live and replayed peer messages recheck access under the profile lock at dispatch. If access narrows, the prompt and recorded attribution use the work-visible sender label. Personal watch dispatch commits the inbox claim, status and turn together under that lock before sending the prompt or announcing delivery. A revoked watch is marked skipped and its text is cleared without a turn, delivery broadcast or history entry. Its message ID still prevents retries. When a message starts a turn, the session commits delivery, the status change and the open turn together before sending the prompt to the harness. The inbox stamps system prompts with their source and peer prompts with the sending session, its name, and how it sent. The owner gets no header. Every body escapes lines beginning with \"[Ontic:\" with a word joiner after the opening bracket, in any letter case and also behind spaces and characters a reader does not see. A command has to lead its prompt, so a leading slash command with no second slash in the word, from an agent, a linked machine or Ontic, carries the header line as its last paragraph. `$name` is a command only when the recipient's live catalog lists that name, and otherwise text under its header. Only a command the harness runs itself and that asks the model for nothing goes bare: `/compact`, `/clear`, `/context`, `/cost`, `/usage`, `/model` and `/effort` with no words after it, and the last two with a known model name or effort level. A new project restriction queues one correction per affected live worker and ledger change. Routine, command routine and watch messages recheck the recipient against current agreements at the turn boundary. What a command routine has to say (`via: \"command.routine\"`) is stamped \"[Ontic: command routine \\\"<name>\\\". Not from the owner.]\". A script wrote part of it, so it never runs as a command, also when it begins with a slash. When the claim skips it, its run turns to not told and the result waits on Home."
- id: ontic.runtime.session.req.launch_executable
  priority: must
  statement: "`Launch.build/3` is pure: equal inputs give an equal executable, argv, env, cwd, MCP config, permission mode and mcpd mounts, all taken from the agent version (with mcpd mount names normalized to trimmed, lowercase, deduplicated form so legacy capitalized versions still hit mcpd's case-sensitive routes), and it writes no file and starts no process. Runtime hands it the version with Exoterm's mount added where ontic.artifacts.exoterm_mount says so. The instructions it hands the harness are the version's own followed by the house writing rule (`Ontic.Agents.WritingRule.append/1`), once, or the rule alone for a version with none, then the house lines for its grants and harness. For Claude the MCP config names Ontic's server and one entry per mcpd mount of the version, through `Ontic.Harness.Claude.mcp_servers/4`, with the credentials passed in by Runtime. When a launch mounts mcpd, Runtime mints a fresh nonce and issue time and signs the harness, profile header, working directory, boot ID and session ID before the build. A launch of an existing session uses a fresh nonce. Inspecting the launch omits credentials and the environment. The executable is an absolute path. Starter hosts reject disabled harnesses during executable discovery and launch, even with an explicit registry. On starter installs with an explicit registry, a valid executable pin takes precedence over the shim, including for Antigravity default profile discovery. If neither a pin nor a shim is configured, registry discovery and launch check the service search path for an executable outside checkouts. Without a registry a background scan finds each enabled native binary outside checkouts and checks its account and the built-in scanner. A signed-in CLI takes Ask me and Run free, with MCP servers, on macOS and Linux, and an update of it changes nothing. Health records OS, CLI version, account status and modes per harness. Reading profiles or models runs no probes. Only a successful probe exposes default. Launch resolves the binary again and refuses an unknown account. On legacy hosts, for Claude, Codex and Antigravity it is the agent shim of that name in the configured shim directory (dotfiles' bin/agent-shims on homebox). It is never `cl` or `gx` and never a bare name left to PATH lookup."
- id: ontic.runtime.session.req.native_same_account
  priority: must
  statement: "On a starter host without a registry root, a Codex or Grok profile other than default launches on the default account only when both homes resolve, links followed, to one existing folder (`Ontic.Runtime.Profiles.Native.same_account?/2`). The registry entry of the name says where its home is, and an entry with variables of its own never matches. Without an entry the home is the folder beside the default one, such as ~/.codex-team for team, and only when the default home is itself a link. The name has to be one segment of letters, digits, hyphens and underscores. Anything else is refused as `{:unknown_profile, harness, name}`, and nothing starts on another account in its place. Claude never matches, since on macOS its login does not follow the folder. `Profiles.installed?/2` and `HostCatalog.installed?/3` answer true for a match. The session keeps the saved name and that name's domain mark, every launch checks the folders again, and the name is refused while the owner has the default account turned off (`Domains.refusal/1`). A message that cannot start its agent for an unknown profile says which machine lacks which profile and where the owner picks another one."
- id: ontic.runtime.session.req.launch_env
  priority: must
  statement: "Named starter Codex profiles set CODEX_HOME to the registry directory and keep the operating system user’s HOME. Native children start with a cleared environment and only their own account home, required system variables and session credentials. The launch env sets `ONTIC_SESSION` to the session id, `ONTIC_MCP_URL` to the agent endpoint's /mcp, `ONTIC_MCP_TOKEN` to the session's bearer and `ONTIC_GATE_URL` to the agent endpoint's /gate, on 127.0.0.1:4849 in production and never on the browser endpoint's port 4848. It sets the profile home (`CLAUDE_CONFIG_DIR`, `CODEX_HOME` or `GROK_HOME`) from the dotfiles profile registry read through `Ontic.Runtime.Profiles`, which lists active names only and reports an unset variable in a configured home. On a profileless host, Claude and Codex resolve only default. Its history home is the inherited harness home or the usual home directory for that harness, and the launch adds no home override. The profileless environment switch takes precedence over the marker using agentic-profileless spellings. Ontic writes no profile file. For a harness with no agent shim, Grok in week one, every name listed in the secret-env names file is unset in the env. A Claude session whose version mounts mcpd also gets `ONTIC_MCPD_TOKEN`, mcpd's client token, which its MCP config references as `${ONTIC_MCPD_TOKEN}`. Claude and Codex pass the signed mcpd launch credential in `ONTIC_MCPD_SESSION_TOKEN`. Antigravity and Grok send it inline in their ACP mount headers on each open, resume or load. Every launch unsets the markers of an agent's tool shell (`CLAUDECODE`, `CLAUDE_CODE_CHILD_SESSION`, `CLAUDE_CODE_ENTRYPOINT`, `CLAUDE_CODE_SESSION_ID`, `CLAUDE_CODE_MESSAGING_SOCKET`, `CLAUDE_CODE_MESSAGING_TOKEN`, `CLAUDE_PID`, `CODEX_THREAD_ID`, `AGENT_SHELL_CONTEXT`), which the BEAM inherits when an agent starts it, as `make e2e` in a stage session does. A session is no agent's nested launch, so it starts as it does under launchd: the agent shim does not refuse it as one, and the harness does not inherit the parent agent's session id or messaging token. Every harness launch, canary, and model probe also strips inherited OTP release, Erlang, Mix, Elixir, and Heart variables (`ROOTDIR`, `BINDIR`, `EMU`, `PROGNAME`, `RELEASE_*`, `ERL_*`, `MIX_*`, `ELIXIR_*`, `HEART_*`) and `PHX_SERVER`, so an app an agent starts opens no web server by itself, and removes the running release's `bin`, `erts-*/bin`, and `releases/*/bin` directories from `PATH` through `Ontic.Runtime.ChildEnv` without clobbering intentional non-release variables or `PATH` tool directories. Executable discovery and native children share the configured service PATH."
- id: ontic.runtime.session.req.own_places
  priority: must
  statement: "No agent, worker, helper, hook, routine or any other command an Ontic that bin/ontic started runs gets the variables that say where Ontic's own database and folders are: every PG* (PGHOST, PGPORT, PGREQUIREPEER, PGCONNECT_TIMEOUT), ONTIC_LOCAL_DATABASE, ONTIC_STARTER_ROOT, ONTIC_UPDATE_KEY, BROWSER_PORT, AGENT_PORT, and on Linux XDG_CONFIG_HOME, XDG_STATE_HOME and XDG_DATA_HOME while they hold the default folder, which means the same as unset. A folder the owner chose stays. `Ontic.Runtime.ChildEnv.forget_own_places/0` takes them out of the server's environment as the last thing config/runtime.exs does, before erlexec's helper starts, so no caller has to. A profile's folder may still name them, and the nightly backup gets its port, the user its server must run as and the time a connection may take from its config. A command of bin/ontic that serves no pages keeps them."
- id: ontic.runtime.session.req.launch_cwd_and_fences
  priority: must
  statement: "The cwd comes from the session and never from a caller's choice: the project's workdir projects/<slug>/ under the Paths state root for a project's chat session, the chief of staff's own chief/ workdir, the ticket's git worktree for a worker, for a helper its own helpers/<slug>--<session id>/ beside them (`Ontic.Paths.helper_workdir/2`, chief for a helper with no project), and for a project thread's chat its own threads/<slug>--<thread id>/ beside them too (`Ontic.Paths.thread_workdir/2`), which every session of that thread reuses, or, for a thread bound to a git worktree, that worktree, carried as the session's cwd and never as its `worktree` (ontic.worktrees.bound_launch). `Runtime.start_session/2` allocates a new session's UUIDv7 id before it picks the cwd, so a helper's directory names the row it launches; a helper reopened in place keeps the cwd its row recorded. Native launches refuse external mounts and lock the verified mode for the session. Starter Codex requires the trusted hook, also when a registry supplies its profile. In Ask it runs in workspace-write, and in Run free without a sandbox. On macOS, Claude Code, Antigravity and Grok require a matching CLI version opted into Run free, a successful protocol canary and an explicit Run free launch. They refuse Ask without sandbox proof. On legacy hosts `Launch.build/3` sets no OS write fence for any harness: Codex runs with sandbox danger-full-access, Claude's launch carries no sandbox settings, and agy's argv has no `--sandbox`, so a write outside the cwd, such as a vault field note or a package cache, succeeds. The one exception is an eval that was given a clean room (ontic.evals.room_wall_only_for_trials)."
- id: ontic.runtime.session.req.launch_builtin_tools_off
  priority: must
  statement: "A version whose `builtin_tools` is false runs with no tool of the harness's own, only its MCP servers. `Launch.build/3` gives Claude `--tools \"\"` beside `--strict-mcp-config`, so Claude offers no Bash, Read, Write or other built-in tool, and its system/init lists only Ontic's tools. Such a Claude launch also goes without Code Mode (ontic.harness.claude.req.code_mode), whose scripts run Claude's own tools. Codex, Antigravity and Grok have no switch that turns their own tools off, so `Launch.build/3` refuses such a version on them with {:error, {:builtin_tools_on, harness}} and no session starts. A backfill chunk whose extractor is refused this way fails with a reason that names the harness in plain words. A version with built-in tools on gets no `--tools` flag."
- id: ontic.runtime.session.req.plan_nudge
  priority: must
  statement: "Ontic turns on the tool a program keeps a step list with, and asks for a list only where that tool is known to be there, because an agent without it types the list into the chat. A Claude launch in Code Mode sets CLAUDE_CODE_ENABLE_TODO_TOOLS to 1 and CLAUDE_CODE_ENABLE_TASKS to 0 in the env of its --settings. Codex gets tools.update_plan.enabled in the config of thread/start and thread/resume, never as a -c flag: Codex passes over a setting it does not know there, and does not start at all on one after -c. Grok's tool is on by itself. The one sentence that asks for a list (`Ontic.Agents.HouseLines`) goes to chats, workers and helpers on Claude, Codex and Grok, when `Ontic.Harness.PlanTool.known?/1` says so: for Claude unless the newest session of the model listed no TodoWrite in its system/init, for Codex and Grok when their newest session ran a version the tool was tried on. Antigravity plans without it. Side chats and launches with the built-in tools off never read it, and an eval only when it plays a chat. A Claude session that asked for the tool keeps whether it was listed (`sessions.plan_tool`); one without it is logged and Session info says so."
- id: ontic.runtime.session.req.token_never_exposed
  priority: must
  statement: "A session's bearer appears in its launch only as `ONTIC_MCP_TOKEN` in the env and, where Claude's MCP config file must hold it, in that file. No argv element contains it, `mcp_tokens` stores only its hash, no `sessions` or `turns` value holds it, and no log line written while the session launches, runs or ends contains it or the profile home from the launch env. Claude's MCP config file is written with mode 0600 under the Paths state root's mcp/ directory, never in the session's cwd, so a worker's git worktree never holds it, before the harness starts, references the bearer as `${ONTIC_MCP_TOKEN}`, which Claude expands (S0b), holds the bearer and mcpd's client and session tokens themselves only when that expansion is turned off, says so in `holds_token?`, and is deleted when the session ends."
- id: ontic.runtime.session.req.own_tmp
  priority: must
  statement: "Each session's program and all it starts get a `TMPDIR` of their own (`Ontic.Runtime.SessionTmp`), a folder that only this user can read, `/tmp/agent-` and the last 12 characters of the session's id. It is not under /tmp/ontic-, where the sockets to linked machines are and `thread.show_file` shows nothing. The house lines say that it goes with the session (ontic.tools.house_lines). The path stays under 30 characters, since a socket's path on macOS has room for about 100. Ontic makes it before the program starts. A `TMPDIR` that the profile or an eval's room names stays, and when the folder cannot be made, or something of that name belongs to somebody else, the session starts with the machine's. What outlives the session gets none of it: `bin/ontic-ship` works in a launchd job with an environment of its own, and `bin/ontic-app-install` opens the app without it. The folder goes with all in it when the session ends, after the reaper ran, whether its process ended it or its row ended without one. A session that goes on under its id after a restart of Ontic keeps its files. Ontic deletes nothing else in /tmp."
- id: ontic.runtime.session.req.end_cleanup
  priority: must
  statement: "When a session ends, for any reason, its harness process group is killed, its bearer is revoked so /mcp answers 401 to it, its registry key is freed, and each of its open ask holds settles with the receipt \"The session ended before you answered; nothing ran.\" The reaper then kills every process whose environment carries this session's `ONTIC_SESSION`, including children that left the process group, and logs the pid and command name of each one it found and never its command line or environment. On Linux, for a session that runs in Ontic's own state directories, the reaper also kills each orphan of the same user whose cwd is the session's cwd or under it, unless its environment names another session. An orphan's parent is pid 1, or the user's own systemd when Ontic runs as its service. macOS hides the environment of SIP-protected binaries such as /bin/zsh and /bin/sleep (S0e) and has no cgroups, so there nothing tells such an orphan from a program the owner started in that folder and detached. It stays, and the log names its pid and command. It kills only what surely belongs to a session that ends: while another session's process works in that folder, or a process that is not the session's is in the orphan's process group, the orphan stays and the log names its pid and command. In a checkout, a worktree Ontic made included, only the environment counts, so a server the owner started in the same folder keeps running, and a leftover that hides its environment stays, with one exception. When a session ends in order, Ontic notes what runs below its harness outside the process group before it stops the harness, and then ends what is left of that, wherever it works. On Linux the start time must still match, on macOS the user, the group and the command. A child that had let go of the harness before the end stays, because nothing tells it from a program somebody else started there. Every descendant of a match is killed with it. A macOS desktop app and what runs below it is never found or killed, except that the session's own harness may run from an app: its pid alone does not count as one. A process whose parent is still alive, such as a command in the owner's own shell, never matches by cwd. Session kills the remaining group even after the harness leader has exited. Linux reads procfs directly, checks PID start time before signaling and limits cwd matching to orphans with no terminal in Ontic's own cgroup, so a service of its own, a program from a login of the owner and what a routine's command started never match by cwd. The Reaper gives each OS discovery command at most three seconds. Linux requires a PID descriptor to signal a leftover and checks UID and start time while holding it. Unavailable or denied descriptors produce a warning. An exited process needs no warning. The reaper reports only successful signals and recognizes a direct Codex helper from exe or argv[0], including a replaced executable. Managed directories include the chief chat directory."
- id: ontic.runtime.session.req.mcpd_async_close
  priority: must
  statement: "After Session.finish/1 frees the Registry key, an unlinked task asks mcpd to close that session id, boot id and launch nonce. The request has a two-second deadline and the session can exit while it waits. Failure marks the poller's session snapshot dirty for reconciliation. App shutdown ends harness groups without sending a close request."
- id: ontic.runtime.session.req.beam_kill_leaves_nothing
  priority: must
  statement: "When the BEAM running a session is killed with SIGKILL, no process of the session's harness process group remains. Recovery runs the reaper for every session it ends or resumes, before any relaunch, so once Recovery has run on the next boot no process whose environment carries that session's `ONTIC_SESSION` remains either, including a setsid child of a SIP-protected binary in Ontic's own state directories, which the reaper finds by its cwd."
- id: ontic.runtime.session.req.line_cap
  priority: must
  statement: "The session splits harness output on newlines itself, so each line up to the cap reaches the harness module whole and exactly once, whatever the size of the reads that carried it. A line that grows past the cap, 32 MB by default and settable per session, ends the session as error."
- id: ontic.runtime.session.req.crash_isolated
  priority: must
  statement: "A harness crash or hang ends only its own session: every other session keeps its process, registry key and status. The owner's next message to that agent starts a new session row, and the ended row stays ended. The new session resumes the old harness session by its id when the harness module's `resumable?` says it can, and otherwise starts a fresh harness session whose context block carries the ended session's handoff."
- id: ontic.runtime.session.req.turns_at_once
  priority: must
  statement: "`Ontic.Runtime.Places` limits how many turns of started agents run at once on this machine, at any depth: 48, or six times `worker_cap` when that is more, since an agent mostly waits for its model. It is only the brake on agents that start agents without end. Counted are the running turns of helpers and workers and a chat's turn that another agent's message began. A session between turns, one that waits for agents it started and one that waits for the owner hold no place. A turn without a place waits in its inbox. An agent woken by a message goes before one that has not begun, then the oldest goes first. The owner's own message runs at once. A new helper, council seat or flow step without a place gets its row and brief and no program, the answer of the tool says that it waits in line, and it starts by itself. An update does not wait for one that only waits, and after a restart it lines up again (`Ontic.Helpers.line_up_again/1`)."
- id: ontic.runtime.session.req.recovery
  priority: must
  statement: "When recovery or a hold decision requires the original chat or worker, reload its row under the launch lock. Return `{:error, :not_live}` if the row disappeared or ended. Boot withdraws pending cross-domain holds for ended senders or targets and preserves them for sessions that resume. During `Recovery.boot/1`, Ontic also withdraws pending `:decision_ask` holds from Ontic ship workers or deploy sessions whose target commit SHA is already live in the serving release (`Ontic.Runtime.Asks.withdraw_superseded_ship_holds/1`), closing their open pending items and refreshing presence. `Recovery.run/2` takes the session rows that were live when the app stopped and a launcher. After recovering live sessions, boot checks live and offline helper settlements for missing answer receipts under each helper’s session lock. It finishes interrupted cleanup and delivery without reopening the helper. Recovery reloads a thread chat under its thread launch lock. It preserves ended chats. On an archived thread it finishes a processless chat and closes its open turn as finished without queueing a continuation. Recovery reloads each helper under its session launch lock and skips helpers that ended after the boot snapshot, preserving the recorded end and leaving the watcher stopped. A chat or worker session stopped mid-turn on a harness that resumes by id is relaunched through `start_session/2` with its harness session id, and its inbox gets \"Ontic restarted during your last turn. Continue where you left off.\" The marks of its login, changed since it started, do not count. When that relaunch is refused, or the harness cannot resume, the session ends as host_restarted and a new one starts in the same thread or on the same ticket, with the handoff, the waiting messages and the continue line. Every extractor and eval session stopped mid-turn ends as host_restarted and is not launched; Oban retries its job. A session that was idle at the stop stays live and launches nothing, unless the idle interval has passed, in which case it ends as idle. When subagents, background commands or timers of its own program still ran, a session keeps their names in the state folder while they run (`Ontic.Runtime.Recovery.Background`). After a restart the chat or worker reads once what was stopped, in a message of its own when its turn had ended and in the continue line when the turn was cut. Every open ask hold of these sessions settles with a receipt, and none of the held calls runs. Recovery consumes a helper queue containing only refused side chats without launching a session for them. A real prompt in the queue still runs. An owed helper with no open turn or prompt after refusal ends without an answer and releases its parent. Recovery closes the interrupted turn and inserts its continuation in one transaction before relaunch. The continue line has the system header \"[Ontic: recovery]\" and ends with how often Ontic restarted in the last hour (ontic.platform.restart_storm). Recovery reaps all rows from one shared process snapshot before launching any of them. When a chat or worker row (including one left in `starting`) matches an active or unresolved deploy attempt (`Ontic.Ops.ShipReceipt`, ontic.deploy.req.ship_receipt), Recovery still settles its open holds and reaps its leftovers first, then hands that row to `ShipReceipt` instead of resuming it immediately: `ShipReceipt` holds only its logical launch key until the deploy reaches a terminal state or deadline, delivers one deterministic `[Ontic: deploy]` inbox row, resumes resumable callers on verified (0) or verified rollback (3) with `require_same_row: true`, and ends non-resumable or unresolved (4) callers as `host_restarted`."
- id: ontic.runtime.session.req.facts_before_agents
  priority: must
  statement: "Before the first session goes on after a restart, Recovery reads the facts of each project that has a live session once, one project after the other. The pages are then in memory when all agents start at the same moment and keep the disk busy. It begins no further read after 10 seconds, and one that fails is logged and holds nothing up."
- id: ontic.runtime.session.req.news_after_recovery
  priority: must
  statement: "Recovery reaps every session the stopped app left, so a session that started before that cleanup would be reaped with the message that woke it. So every session start and every launch lock first waits for the cleanup of this boot (`Ontic.Runtime.Recovery.await_cleanup/0`), whatever asks for it, and the log names who asked. Recovery and its own tasks do not wait. The wait ends when the cleanup is done, when the Recovery process exits, also when it fails, or after 60 seconds. Then the start goes on, and its message needs no other one to be delivered. After the cleanup a message wakes an idle session at once, also one that Recovery has passed. Only a session whose turn was cut keeps the message in its inbox until Recovery starts it again. Recovery looks at each row again under its launch lock, and a session with a live process is never cleaned up, also when Recovery tries again after a failure. Until the Recovery process exits (`Ontic.Runtime.Recovery.running?/0`), a notice of `Ontic.Holds.Notify` stays in its job, this machine fetches no message from another one (`Ontic.Fleet.Outbox.pull/2`), and a call of another machine's agent that is no question gets 503, so that machine sends its message again. Recovery's own notices go at once."
- id: ontic.runtime.session.req.recovery_report
  priority: must
  statement: "`Ontic.Runtime.Recovery.Report` keeps, in recovery.json in the state folder, the chat and worker sessions a restart cut and why one could not go on. GET /ops/recovery answers how many worked, go on, wait and stopped, following each to the session that carries it on, and the updater waits for it before it calls a switch done. Once per boot a session whose harness ended again gets one fresh session with the handoff. Then the record keeps the sessions that stand still (`left/0`), over later restarts too, and Home draws a row for each one that has not gone on since (ontic.attention.stopped_agent). One that could not start and that an agent started is that agent's to hear of, once, and no row. It opens no report, and settles those that an older Ontic opened. The thread of a stopped agent says why and offers Retry."
- id: ontic.runtime.session.req.session_records
  priority: must
  statement: "From launch, the `sessions` row records the agent, the agent version that ran, the kind (chat, worker, helper, extractor or eval), a nullable helper title from the first 120 Unicode code points of an explicit topic screened in full, harness, model, profile, domain, project, the ticket ref and worktree where there is one, cwd, the harness binary's version, and the pointer to the harness session (harness, home, id, store path) once the harness reports its id. In the same transaction, session creation pins the current workspace and project setting revisions in `session_setting_refs`. Later edits leave these references unchanged. What the harness reports about its session (the pointer, the binary's version, the foreign MCP servers) is on the row before the session broadcasts that report, so a reader that acts on the event finds it there. Every status change writes the row's status, and the end writes `ended_at` and the end reason. Before dispatching a prompt or applying a turn start, completion or status change, a thread chat checks that the session is live and the thread is open. The same check runs under the turn lock before inbox insertion, MCP refresh, process retry, buffered replay or any harness command. The session keeps the lock through the decision write and any session allowance after sending a manual approval or answer. Manual approvals and question answers refused after archive report that the session is no longer live, even if another pending request would keep it waiting. This also applies when a work approval keeps the status waiting across turns. A queued completion after archive cannot dispatch another prompt, open another turn, replace the closed turn, revive an ended session or announce another presence change. Archive and boot recovery revoke the bearer and settle pending asks and questions in the same transaction as the finished chat, including on shutdown timeout. On timeout, archive closes the monitored session’s gate and clears allowances even if the process already committed its end and stalled before cleanup. The session write precedes hold locks and pending item updates. Each turn writes a `turns` row with its seq, who started it (owner, agent, peer or system), start and end times, stop reason and the usage the harness reported, and the session's usage equals the sum of its turns' usage, key by key over the numeric values, written at each turn's end by one SQL statement that sums the turns' usage, so a turn's end never loads the session's turns. When `Runtime.permission_mode/2` or the owner's live permission pick (`Ontic.Runtime.Session.set_permission/2`) changes a session's mode, the row records the mode it moved to, gate-answered or ask-me, and the session broadcasts it; a session that runs as its definition says records none. `Runtime.info/1` keeps the latest turn number in `turn_seq` even while idle. Helper `turn_done` events carry that session turn number in `turn`, including after a harness resumes. For a helper completion with no nonblank assistant text, the core records `no_text` unless cancellation or a terminal error takes precedence. Other session kinds retain their original stop reasons. For a helper prompt that ACP cancelled before sending, the core records `cancelled_before_send` as the stop reason without storing prompt or answer text."
- id: ontic.runtime.session.req.context_fill
  priority: must
  statement: "The `sessions` row keeps how full the context window is (`fill`, `Ontic.Sessions.Fill`), apart from the usage, which adds up every request. It is the last request of the main conversation alone: `input`, `cached` and `output`, which make up `used`, then `window`, `auto_compact_at` and the time. A harness says it in a `fill` event, a newer one takes the place of the older, a key left out stands, and a subagent's requests never count. What a program does not say is absent and no window is guessed. Claude gives a reply's usage in the stream, the window in the result for the model that answered, and its own compaction threshold once, in the answer to `get_context_usage`. Codex gives the last request and the window with its token usage. Antigravity gives the total and the window, and the parts are what its turn's counts grew by, kept only where they make up the total. Its 0 before a first request is no reading, so a resumed session keeps the one it had. Grok has the total and the window in `signals.json` beside its store, read at a turn's end. The pages of a session hear each reading at once; the row has it at the turn's end, in the write of the usage, and at a compaction. A compaction sets `used` to what it left, or to nothing until the next reply, and adds a row to `compactions`: its id, time, trigger, tokens before and after and session, never its summary. The newest 50 stay, one id counts once in `compactions_total`, and nil and [] both say that no row is kept. One whose program gave no id is not kept and clears `compactions_backfilled_at`, which says whether the transcript was read for earlier ones. A session that resumes another takes all four columns over. A helper, a worker and a session that starts with a handoff begin with none. The copies of a retired machine bring them and take them again when they changed."
- id: ontic.runtime.session.req.compactions_backfill
  priority: must
  statement: "A compaction has one id in the live stream and in the program's files: Claude's own uuid, and for Codex, Grok and Antigravity the conversation's id and the item, the segment or the step in it. So a compaction that is said again counts once, and an old one that a resume says again, no longer among the newest 50, does not count either. What ran before Ontic kept them is read from the program's files once, the first time somebody opens Context while `compactions_backfilled_at` is nil (`Ontic.Sessions.Compactions.look/2`), in a task of its own, one for a session however many look. No page load starts it, and it never runs in the session's process. A live session writes what was found through its own process, and an ended one in a write that holds only while it is ended. The write merges by id, keeps the newest 50, and counts every compaction of the transcript once in `compactions_total`. Codex names a stored one and a live one differently, so two within 10 seconds with the same tokens before are one. Each row names the session of the conversation that ran then. `compactions_backfilled_at` is set only after a read that worked, so one that failed is read again the next time Context opens."
- id: ontic.runtime.session.req.turn_model
  priority: must
  statement: "A turn's usage names what answered beside its numbers. `model` is one name: the session's own when it answered, else the one with the most output tokens, and the last one when Codex moves the turn. `models` lists every name when more than one answered. `model_confirmed` is true only when the program named the model: Claude and Grok in the turn's result, Codex for its thread, a switch or a reroute. Otherwise the name is the one Ontic asked for and it is false, as always for Antigravity. A confirmed name takes the place of an asked one, never the reverse. `binary_version` is the program's version in that turn. The session's usage and every total add up the numbers alone, and an earlier turn without these keys reads as before."
- id: ontic.runtime.session.req.cut_turn_usage
  priority: must
  statement: "A Claude turn that ends with no usage, as one that a restart or a crash cut, gets what its transcript holds: the tokens of each model call since the turn began, of the main conversation and of its subagents, each call once, and the models that answered. It has no cost, which only a result gives. A transcript that is gone or cannot be read leaves the usage empty and never keeps the turn open. Turns that ended before this was kept stay as they are."
- id: ontic.runtime.session.req.turn_tools
  priority: must
  statement: "A turn's end writes what each tool did, under the name its calls started with: how many calls ended, failed and were denied, their milliseconds, how often one asked the owner and how long it waited. The wait is not in the call's own time. A call that still runs when the turn ends is not counted. It is one map on the turn's row, written with its usage, and holds counts alone. A turn that a restart cut has none."
- id: ontic.runtime.session.req.records_hold_no_text
  priority: must
  statement: "No column of `sessions`, `turns` or a delivered inbox row holds prompt text, reply text, thinking, or a tool call's input or output, except `sessions.council_answer_text` which persists the secret-screened council/flow helper settlement answer once so synthesis survives restarts (`ontic.helpers`, `ontic.workers`) and is never written for chat or worker sessions, and `turns.stop_detail`, the screened words of a harness's error (failed_turn_words), and `turns.plan`, the screened step list a turn ended with (kept_plan). The only helper labels are explicit metadata from the caller (`title`, `council_topic` and `council_role`). Ontic never copies any of the brief into these fields. Without an explicit topic, a lone helper has a null title. The pointer is the only way from a record to the conversation."
- id: ontic.runtime.session.req.context_block
  priority: must
  statement: "Quiet provisional agreements stay out of ordinary context, and so do who decided, why and what the decision replaced while it has no other claim. Delegated decisions name the agent role and rationale. Since includes provisional agreements when a premise changes. `Ontic.Context` renders a structured `Ontic.Context.Snapshot` built from Ontic's records (standing approved non-activity facts across all approved kinds for both project threads and projectless Chief/standalone threads, open `agent_promises` and `pm_commitments`, active PR watches using safe enum fields only, standing watches and enabled routines, live/blocked/recently-failed workers, in-flight helpers/councils, open asks/conflicts, active threads, latest `session_checkpoint`, and continuity stats), the previous session's transcript where a handoff carries its turns, and the time it is given, so equal records, an equal transcript and an equal time give a byte-identical block. The block is wrapped in `<ontic-context>` and holds the project brief (name, kind, domain, lead, shared folder, people with roles, decisions whose world time, the fact's valid_from or else the earliest observed_at of its sources (in a work profile's block, only sources of a work project or of none), falls in the last 30 days, excluding replaced claims and redundant status rows, then the standing decisions the owner confirmed or corrected from before, newest first, other standing approved non-activity facts, open commitments/promises, active PR watches and watches/routines, open conflicts, open asks, workers and their state, in-flight helpers, latest session checkpoint, and under `## Active threads` the project's other open threads with its PM, one line each with title, id, harness and what its live session is doing, leaving out the session's own thread), then the since list, then the handoff where one applies (ontic.runtime.session.req.handoff), then the line naming the previous session. The brief prefers the explicitly linked and listed private companion over a listed checkout board and names the board only when the profile can read it. The brief and the since list read records only; the handoff alone reads a transcript, the previous session's, at launch. The brief and the since list read a project's facts as those it holds and those whose subject or object is its node or its repo node. The shared folder line sits immediately after the Kind line, stays in the header when the brief is trimmed and is absent for a projectless agent. Right after it, a repo project's brief reads \"Repo: <checkout>, read only. Send code edits to workers_start.\", and a project whose working folder is a listed bw board reads \"Beadwork board: <path> (read tickets with bw_list and bw_show).\". Both come from the project and board records alone, with no disk read. A work profile's block holds neither when the folder lies under a personal board or a personal project's folder, and no board line for a personal board. A session bound to a worktree of the checkout (`:worktree`) reads instead \"Repo: <checkout>. You work in its worktree <worktree>, on a branch of its own. Read <worktree>/AGENTS.md and <worktree>/CLAUDE.md when you start, and edit code there.\", and options the brief does not know are ignored. Before People, `## Project state` lists the project node's own standing facts. The database filters the brief's facts by domain, status and subject kind, so the brief never loads every fact of the project. Every brief line drawn from a fact carries its `[[f-...]]` ref, and one that an agent wrote or the backfill collected names that author and reads unconfirmed until the owner confirms it, except the record of who decided or made something, why and where it belongs. The brief stays within 6,000 tokens (`Ontic.Context.tokens/1` delegating to `Ontic.Context.Snapshot.tokens/1`) by dropping its oldest lines first, decisions aged by that world time and other lines by when Ontic recorded them. When it shows a fact line it ends its fact sections with \"Facts listed above are ready to cite as [[f-...]]; use ontology_get only to drill into an unlisted id or full history.\", after a line counting the lines left out when the cap dropped any. The refs the block carries count as served to no session. The block goes at the top of a fresh session's first prompt that does not start with a command (ontic.runtime.session.req.command_turns): a leading command goes out with no block and the block waits for the next prompt, so it lands once, in the harness's own transcript, where a resume keeps it. Later ordinary prompts send only changed or new claims and explicit withdrawals. A new session, a reset or a profile access change rebuilds the authorized set. Ontic pins the versions in the brief separately from tool reads. Any line in the block that starts with \"[Ontic:\" gets a word joiner after the opening bracket."
- id: ontic.runtime.session.req.lead_reads_threads
  priority: must
  statement: "The thread that leads a project (projects.lead_thread_id) reads at its next turn, in that prompt's context block, one line for each other thread of the project that started or was archived since its last turn: the title, a link, who started it and its description (`Ontic.Context.SiblingThreads`). Threads the lead opened itself are left out, and beyond ten the newest ten show with a count of the rest. Nothing wakes the lead, nothing shows on a page, and a project with no lead thread does nothing. `threads.siblings_read_at` holds how far it read and moves in the transaction that starts the turn, so a line is read once, also over a restart. Titles and descriptions stand in quotes, cut short and without angle brackets, and the block says that they are data."
- id: ontic.runtime.session.req.child_thread
  priority: must
  statement: "`Ontic.Threads.Child.open/4` opens a thread the owner starts from another conversation with its first message: under the same agent and project, on that conversation's harness, profile, model, effort, service tier and permission, in its folder, and never with a copy of what was said there. It keeps the conversation as its parent (ontic.runtime.session.req.thread_starter) with the owner as its starter, so it stands under it in every list. Its id comes from the message's id, so the same send repeated answers the thread that is there. The thread and its stored message are one transaction. The child of a thread bound to a worktree gets a new worktree of its own on a new branch from the main branch, made as for a thread moved into a project, since one session runs in a worktree at a time (ontic.worktrees.one_live_session). Unused, it is put away like any other (ontic.worktrees.put_away)."
- id: ontic.runtime.session.req.child_told
  priority: must
  statement: "A conversation reads at its next turn, in that prompt's context block, one line for each thread the owner opened from it (`Ontic.Context.ChildThreads`): its title and link, the start of the message it was asked with, its branch when it has a worktree, and how to read it and write to it. Nothing wakes the conversation, neither when the thread opens nor when it is done, which shows in the sidebar alone. `threads.parent_news` holds the start of the message, or nothing when it may hold a secret, and is emptied in the transaction that starts the turn, so a line is read once, also over a restart. A lead does not read of such a thread a second time among the project's others. The words stand in quotes as data. In a worktree the child reads at the first turn of a session which branch the conversation it came from works on, since its own worktree does not hold that work."
- id: ontic.runtime.session.req.start_list
  priority: must
  statement: "With `config :ontic, Ontic.Memory, start_list: :in_order`, a brief's facts are one list of at most 2,000 tokens (`Ontic.Memory.StartList`) in place of the list by date: what the owner said or confirmed, as the ledger and the review state say and no qualifier does, then standing decisions of any age with one line each, then rules and traps, then the newest notes. A line that does not fit is skipped and a shorter one after it may still go in. A line reads alone and names its kind, reason, author, day and ref, and says when an agent replaced what the owner confirmed. A project's list also holds the sentences kept for every project. A chat without a project gets those and what the owner said in any project, with the project's name. Facts that were put away, replaced, superseded or taken back have no line, and neither have tickets, pull requests, files and conversations, which are read live. Without the setting a brief is as ontic.runtime.session.req.context_block says."
- id: ontic.runtime.session.req.since_list
  priority: must
  statement: "The since list skips quiet provisional agreements, with who decided, why and what the decision replaced while no standing fact from any time gives it another claim, automatic pull request links, deployment receipts and structural membership rows. It covers what happened after the agent's last visit to a thread (the newest `last_visit_at` on the sessions of its canonical chat, or of one project thread, anchored on `min(last_visit_at, prev_session_last_turn_at)` on rotation so viewing right before rotating never zeroes out deltas) up to the time it is given: new facts by kind with each kind's count and its five newest, facts an agent replaced or changed, conflicts opened, workers that ended, each read as finished (only for end reason finished), stuck or ended, pending items for the agent's project, and turns that ended on a quota. Anything older is left out. For an agent with no project, a work list's workers, pending items and quota turns come only from work projects and from work-profile sessions with no project. The since card and the context block read the same list, and building it starts no session, issues no bearer and writes no `sessions` row. A visit is the owner looking at a chat agent's thread: the thread page stamps it through `Ontic.Sessions.visit/3` when the session takes a message they send and when they leave the thread or the page goes away, as of the last thing the page showed them (its open, a session event it drew or a message the session took). A refused send and the session's start, reports and status changes move nothing. Opening writes nothing, so a session started during the visit reads the same list the card shows, and what came while the page sat open still lists on the next open. The stamp goes on the newest chat session of that thread, the canonical chat's or one project thread's, never a side chat or an eval, so every device stamps the same row, a visit to one thread never moves another's list, and an older stamp never moves it back. A visit also clears the unread mark the owner set on that row (ontic.web.shell.req.mark_unread), which never moves the stamp. A thread with no chat session has nothing to stamp."
- id: ontic.runtime.session.req.handoff
  priority: must
  statement: "A thread keeps its conversation on whichever login the owner moves it to: the handoff reads the original goal and the recent turns of its last session, that session's login aside. One filed away from a personal project leaves that project's text behind, except where the owner moved the thread with its conversation (req.thread_place). A handoff goes only to a session that starts fresh, never to one that resumes a harness session by id: a model or effort change on the same harness and profile resumes, even though the pick ended the live session as harness_switched, and so does a quota retry. When an agent's previous session ended as crashed, hung, host_restarted, quota or login_expired, the next session's context block carries that session's handoff: the interrupted turn's number, when it started, and the tools in flight in the last events Ontic saw, plus any verified deploy receipt bound to that ended session (`Ontic.Ops.ShipReceipt.latest_for_session/2`) regardless of whether the prior transcript can be read. When the previous session ended as restarted, handed_off, as harness_switched onto another harness or profile, or as idle, crashed, hung, host_restarted, quota or login_expired and its harness session could not be resumed, and it ran on the new session's domain, the handoff also carries its turns (`Ontic.Context.Handoff`), read at launch through the reader conversations.read uses (`Ontic.Tools.Conversations.read_session/3`) and never stored in Postgres or sent as a system message: first the original goal, the first prompt of the thread's first session that Ontic did not write (ontic.house.req.only_typed_words) across Claude, Codex, Antigravity and Grok stores (none for the canonical chat), then the newest prompts and replies in order up to a token cap (`Ontic.Env.get(Ontic.Context.Handoff)[:tokens]`, default 10,000), then what was left open (a turn the end cut off, a hold still waiting on the owner, including a single-line preview of up to 200 characters from the first question in its screened payload and how many follow), then, when turns were left out, the line \"Turns before these are left out. Read them with conversations_read, session <id>.\" Every further line of a text the owner did not type starts with `> `, so none can read as a `User:` line. Carried text drops every `<ontic-context>` span, so handoffs never nest, and all tool output; it passes through `Ontic.Secrets`, which redacts a finding, and a scan with no verdict carries no turns (failing closed). The read runs within 2,500 ms (`[:budget_ms]`); past that, or with no readable transcript, Handoff falls back cleanly to the latest secret-screened `session_checkpoint` for the thread or session when one exists (still failing closed if secret screening has no verdict). The new row's `handoff_from_id` names the previous session whenever its block carries a handoff. A fresh session after finished, ended_by_owner or error carries no handoff. Either way the block names the previous session as \"Your previous session is the <harness> session started <HH:MM>; read it with conversations_read if you need it.\", the clause after the time only for a version that grants it (req.granted_hints). Times in the block read in UTC, so equal records and an equal transcript give an equal block on any machine."
- id: ontic.runtime.session.req.renamed_agent
  priority: must
  statement: "A conversation that began while the Operator was still Diagnose keeps that name and role, so no message resumes it (`Ontic.Operator.before_rename?/1`): one of its sessions ran on a version from before the first Operator text. The next message ends a session of it that is idle with no process, and starts a new conversation with the context block and the usual handoff, once for each such conversation. The earlier sessions and their transcripts stay as they are, and the new one names the last of them also when none of its words could be read, so the chat shows its whole history. A turn that runs is never cut for it: its session goes on, and Recovery picks a cut turn up in its own row. In the handoff, the agent's own replies and its session checkpoint carry the name it has now. What others wrote stays as it is."
- id: ontic.runtime.session.req.granted_hints
  priority: must
  statement: "The context block never points an agent at a tool its session's version does not grant. The line naming the previous session ends \"; read it with conversations_read if you need it.\" only when the version grants `conversations.read`, and with a full stop otherwise. A projectless brief reads \"You serve every project; read them with projects.list.\" under \"# No project\" only when the version grants `projects.list`, and the heading alone otherwise. `Ontic.Runtime.start_session/2` passes the grants of the version the session runs, narrowed for an eval or a side chat, and a block built without them reads the agent's current version."
- id: ontic.runtime.session.req.context_visibility
  priority: must
  statement: "Neither the context block nor the handoff carries a retired fact's value, an eval question or a secret. The context block of a session on a work login carries nothing personal outside its own project. The visibility sweep's canaries (CANARY-CORRECTED, CANARY-EVAL and the fake token in the archive fixture) appear in neither, for every seeded agent."
- id: ontic.runtime.session.req.presence
  priority: must
  statement: "`Presence.connected?/0` is true while at least one signed-in LiveView page is connected, from any device, and false once the last one disconnects. A page that is not signed in, such as /login, never counts."
- id: ontic.runtime.session.req.derived_tool_events
  priority: must
  statement: "Session.Core turns each harness tool event into words before it stamps and broadcasts it: tool_started carries `Ontic.Activity.call/2`'s words as `call` and tool_updated the call's result (status, hint, error line, fact refs, the hold it opened) as `result`, and neither carries the raw input or output, so a stamped tool event stays under 4 KB whatever the call's size. tool_started keeps a shell call's command or a file call's path as its summary, else the call's target, and tool_updated carries the first URL in the output as its summary, for the worker track's and the turn checks' reads; no event carries the harness's own summary of any other input or of the output."
- id: ontic.runtime.session.req.call_cache
  priority: must
  statement: "A live session keeps its last 50 calls' raw name, input, output, status and start and end times, each text capped at 64 KB with truncation marked, whether Session.Core or the harness (which says so with `truncated?` on tool_updated) made the cut, so the call's hint reads \"n+\", in Session.Core and in no table. `Ontic.Runtime.Session.call_detail/2` answers one call by id, nil once the call fell out of the 50 or the session stopped, and `Ontic.Runtime.Session.running_call/3` names the newest running call of a tool whose input matches, which a draft hold stores as its tool_use_id."
- id: ontic.runtime.session.req.work_outside_turn
  priority: must
  statement: "Work a harness runs beside the turn, a subagent or a workflow it reports as `work_started` and `work_done` under its own id, can outlive the turn that started it, and Session.Core keeps handling every event after a turn's end. A `turn_started` with no turn running is a turn the agent started on its own: it starts a turn by agent that records, rings, times and ends like any other. An approval request that carries a `work_id` is tracked whether a turn runs or not: it leaves the session waiting, stays open when the turn ends, reaches the harness when the owner answers it, and is withdrawn when its work ends, while the turn's own open requests are still withdrawn at the turn's end. While work is live or one of its requests waits, the idle timer ends nothing and arms again, and the idle wait starts over when the last live work ends with no turn running. While work is live during a turn, the hang timer runs at the tool-call length and each work event re-arms it."
- id: ontic.runtime.session.req.subagent_state
  priority: must
  statement: "Session.Core keeps each live subagent a harness reports in its work items, apart from a helper's (`kind: :helper`): its id, name, type, spawning call, background flag, the turn that started it and when, and the latest tokens, tool count and last action its `work_updated` events bring. Its `work_done` moves it to the session's finished subagents, the newest 20, with its status, summary, tokens, tool count, duration and end time. `Core.live_subagents/1` lists the live ones oldest first and `Core.finished_subagents/1` the finished ones newest first, helpers in neither, and `Ontic.Runtime.info/1` answers both as `work` and `finished_work`, so a page that mounts after a turn ended still sees a subagent that outlived it. The session's status is unchanged by them: idle once its turn ends, whatever still runs."
- id: ontic.runtime.session.req.paced_text
  priority: must
  statement: "While a turn runs, Session.Core paces each agent message's text through `Ontic.Runtime.Session.Pace` before it stamps it, so the ring, every broadcast and every page carry the same chunks. Per harness message id it holds the deltas and stamps one `text_delta` carrying only the new text. Prose goes out up to the last finished block or the last finished sentence, whichever is later, and all that is finished goes together. `Ontic.MarkdownBlocks` finds both. A block ends at a blank line outside a fence, the line after a closing fence, the start of a list item once a marker, whitespace and a non-space character have arrived, or an unindented heading. A sentence ends after its mark and a space, or after a Chinese or Japanese mark, and never inside inline code, a link or bold text, after an abbreviation or a short number, before a small letter or in a file name. When unsure it waits. A list goes out item by item. A title line (a heading or a bold-only line) holds the next point until a content line follows, and nothing inside an open fence is a point. A message's first release goes out as soon as it has a point, and each later one no sooner than `pace_ms` (700) after the one before. Text without such an end goes out once its oldest byte has waited `pace_hold_ms` (2,000), up to a sentence in a list item, a finished line or a clause, or with none after a word, and after twice that at any space. Code and tables grow by lines at a pace of their own: once an open fence has held text for `pace_line_hold_ms` (250), and for as long as it is open, each release reaches its last finished line, `pace_line_ms` (60) apart, and so do the rows of a table that has its head and one row. A release inside a fence ends only at a line end, a title still waits for its first line, and both rules are checked as deltas arrive. While a message holds text, its `{:pace, message_id}` timer is armed for the next moment something may go out. A pause cuts no sentence in two: all the message holds goes out uncut only after `pace_idle_ms` (1,500) with no delta, or after `pace_ms` when the text ends as a sentence does. An event that adds a row (tool_started, approval_requested, work_started, notice, turn_started, turn_done, turn_failed, session_ended) first lets out every held message, oldest hold first, and message_done lets out its own message; tool_updated, approval_resolved, work_updated, work_done, usage, thinking, session_started and foreign_servers let out nothing. Every end of a turn or the session lets out all held text before the turn checks read the ring and leaves nothing held. Released text is never taken back, and the joined releases equal the joined deltas. With no turn running, or with the `pace: false` limit, each delta is stamped as it came. `pace`, `pace_ms`, `pace_idle_ms`, `pace_hold_ms`, `pace_line_ms` and `pace_line_hold_ms` are limits in `@defaults`, set per session through `:limits`, and the first three by config too. The scan reads each byte once, so a message costs time linear in its length. The pace holds incoming text as iodata between scans. Scans and flushes join the chunks in arrival order and retain the same release points and text. The live ring carries thinking_delta separately, up to 256 updates and 8192 UTF-8 bytes per turn including an ellipsis at the limit. The ring copies thought slices so they cannot retain the input buffer. Malformed UTF-8 ends the preview at the valid prefix with an ellipsis. Turn checks never receive that text."
- id: ontic.runtime.session.req.helper_kind_and_effort
  priority: must
  statement: "`start_session/2` takes kind `:helper` and `:effort`. A helper session is keyed by its own id; one asked for starts fresh, like an extractor or an eval, and never continues another helper's session, while its own continues in its own row: `:resume` with a helper row, from Recovery or the reader's Resume, reopens that row in place, ended or not, on its own version, model, project and mode, locked on `{:session, id}`, so the helper keeps one id. Its row stores the effort level (`sessions.effort`: low, medium, high, xhigh or max). Claude runs it with `--effort <level>` and Codex with `-c model_reasoning_effort=\"<level>\"`; Antigravity and Grok take the level as the model's suffix. An Antigravity chat or helper session finds `.agents/skills.json` with the hidden skills excluded in its cwd, written before it starts; a worker's worktree gets none. `work/2` opens or closes a work item on a live session's core, which holds the idle reap like a subagent's and adds no row to the page. The core records turn_error for a helper whose last signal before completion was a non-mode notice. Later text or a tool start clears the notice. Recovery settles the original council turn before checking resume support, even if the session has ended or started a follow-up. Only an open follow-up turn receives the continue line. A waiting follow-up replays on its own without a council watcher. With neither, a council seat finishes even if its session still reads running. The same check applies when a previous boot already saved the outcome. Otherwise Recovery relaunches a helper session left live that still owed its parent an answer when its harness resumes by id, and ends one that cannot as host_restarted, telling its parent \"<label> ended without an answer: Ontic restarted.\"; a helper that had answered recovers as a chat session does (ontic.helpers.restart_ends_helper)."
- id: ontic.runtime.session.req.council_seat
  priority: must
  statement: "`start_session/2` takes `:council` (`%{id:, topic:, role:, position:}`) for a helper that sits on a council (`Ontic.Helpers.council/2`), and the new row records its seat: `sessions.council_id`, `council_topic` and `council_role` (short labels screened by secret-scan, never a brief or an answer), `council_position` (0 to 4, checked by the database) and `council_outcome` running (running, answered or ended, checked by the database), with the partial index `sessions_council_idx` on (council_id, council_position) where council_id is set. The migration is additive and every other session keeps the columns null. A council's one message to its parent enters the inbox as a peer row with no sender session, via helpers.council, under the header \"Council of <member labels>, sent this with helpers.council. Not from the owner.\", which `Ontic.Runtime.Inbox.stamped/1` reads back as a peer named Council."
- id: ontic.runtime.session.req.effort_everywhere
  priority: must
  statement: "Every session runs at an effort level the same way a helper does (req.helper_kind_and_effort): a resumed row's, else the caller's `:effort`, else a project thread's own pick, nil included, else its definition's (`agent_versions.effort`), so a chat agent, a worker and a helper started without one run at their definition's. A level the session's harness does not take, such as a definition's max on a Retry to Grok, runs at the harness's default. The row stores the level it ran at."
- id: ontic.runtime.session.req.command_turns
  priority: must
  statement: "A prompt whose text starts with a command or skill (`/name` or `$name`, `Ontic.Commands.parse/1`) reaches the harness as typed, with no `<ontic-context>` block, whether the owner, a peer through `messages.send` or `messages.reply`, or Ontic sent it, and the block goes on the next prompt that is not a command. Ontic refuses one command, `/btw` (req.side_chat), and no other: `/clear`, `/model`, `/resume`, `/login`, `/reset` and `/new` go to the harness like any other. One of Ontic's own commands (`config :ontic, Ontic.Commands, ontic:`) expands into a plain prompt that takes the block. The turn records the command's name as `command_name`, `Ontic.Runtime.Gate.Rows` keeps it under the turn's number for the session's life (`Rows.turn_commands/1`), and `session:<id>` gets `{:command, %{turn, name}}` when it starts. The name is not stored with the turn's database row, so a page that loads after the session ends shows no command."
- id: ontic.runtime.session.req.live_catalogs
  priority: must
  statement: "What a harness reports about itself is published, never stamped into the ring: its `commands` event becomes a catalog (`Ontic.Commands.catalog/2` with the launch's pinned skills) in `Ontic.Runtime.Gate.Rows` under `{:commands, session_id}` and, for the 64 agents that reported one most recently, `{:last_commands, agent_id}`, and its `mcp_status` event becomes `{:mcp_status, session_id}` with each server's name, status, tool count and error and the time it arrived, and each turn a leading command started keeps that command's name under `{:turn_command, session_id, turn}`. Each goes out on `session:<id>` as `{:commands, catalog}` or `{:mcp_status, status}`. Pages read them from the table with no call to any process. The session's entries go when its row closes; an agent's last catalog stays. `Session.refresh_mcp/1` asks the harness again at most once in 10 seconds and publishes the last status marked `refresh: :timed_out` when no reply comes within 2 seconds. `Session.ontic_seen/1`, cast by Ontic's /mcp on `initialize` and `tools/list`, turns an `ontic` server listed as configured into connected. The session remembers the cast, so a handshake that comes before the harness's first report, as agy's does, still shows `ontic` connected in that report and every later one."
- id: ontic.runtime.session.req.mcp_before_first_turn
  priority: must
  statement: "A session on a harness that reports its MCP servers in its handshake (`mcp_wait_ms/0`, Claude's 3,000 ms) holds its first prompt until the harness's `mcp_status` arrives or the wait runs out, whichever is first, and then sends it. A harness without it sends the first prompt as soon as the session can."
- id: ontic.runtime.session.req.side_chat
  priority: must
  statement: "A `/btw` side chat asks a side question about a project or standalone thread, or a chat agent's canonical chat (the chief of staff's, a PM's, the Operator's), without adding to it. `Ontic.Runtime.SideChat` runs at most one per thread or canonical chat, keyed by the thread's id or the chat agent's bare id (both uuids, so they never collide, and no colon reaches a DOM id), and starts on the first `/btw`. Ontic holds shared profile and project policy locks through side chat startup. A prohibited side chat writes no session. It starts one `:side_chat` session through `start_session/2` with `side_of:` the thread or the chat agent. That session runs for the thread's project, or for a canonical chat the agent's own project (none for the chief of staff, whose side chat follows the host's default domain as its chat does): on the thread's or the agent's current profile when it runs on Claude, else on a Claude profile installed here in its domain, and with none on the thread's or the agent's own harness, profile and model. On Claude it runs with none of Claude's own tools (`--tools \"\"`) and run free. Any other harness keeps its own tools, since it cannot turn them off, and runs in Ask. It has no mcpd mount and only the eval read tools minus `sources.read` (`Ontic.Tools.Context.side_chat/1`), both at launch and on every tool call, in its own sibling workdir, never the thread's. Its row carries neither `thread_id` nor `parent_session_id`, so no watch, wake, handoff, children count, search or conversation read of a project thread finds it, and it continues no earlier session. Beside a canonical chat its row has the same agent and no thread, as the chat's own rows do, so every canonical-chat lookup reads `kind: :chat` only: the thread page's last session, `previous` for a resume, the live-row check and watch targets never take it for the chat. A visit to the canonical chat may stamp the side chat's row, and the since list's last visit (`Ontic.Context.Since.last_visit/2`) reads every row of the agent with no thread, so that visit still counts. Right after it starts, the newest chat session of the thread or the canonical chat is carried into its first prompt (`Ontic.Context.Handoff.carry/2`), or nothing when the domains differ or the transcript cannot be read in time. Each answer streams to every page watching as `{:side_chat, id, view}`. One question runs at a time: another while one is answering answers `{:error, :busy}` and asks nothing. A follow-up typed as `/btw <question>` asks the question, and any other follow-up that starts with `/` goes under a \"Side question:\" line, so it never runs as a command. A question after a failed start tries the start again. A page that goes away does not end it: it ends 30 seconds after the last watching page left, 10 minutes after its last answer, on Close and when its thread is archived, and its session ends with it. Recovery ends a side chat session a restart left as host_restarted and launches nothing. A refused inbox side chat clears its text and takes its insertion time as its delivery time, so a later prompt drained with it cannot appear to supersede an earlier answer. A `/btw` message that reaches any session from the inbox, a peer, another machine or the API starts no turn and never reaches the harness: it is marked delivered and the page reads \"/btw opens a side chat from the thread page, so this message did not go to the agent.\""
- id: ontic.runtime.session.req.thread_settle_snooze
  priority: must
  statement: "A thread carries two nullable times and no lifecycle enum: `settled_at` and `snoozed_until`. `Ontic.Threads.settle/1` and `unsettle/1` set and clear the first, and settling clears a snooze; settling never archives the thread, ends a session or cancels a watch. `snooze/2` sets the second to a time still ahead, kept at microsecond precision so a whole-minute pick such as tomorrow at 9 AM stores as the column needs, and clears a settle (a past one answers `{:error, :past}` and writes nothing) and inserts `Ontic.Jobs.SnoozeWake` on the watches queue at that time, which clears a snooze that has run out and broadcasts `{:thread_changed, {:thread, id}}`. A message into a settled thread clears `settled_at`: an agent's through `Ontic.Messages`, a watch or PR wake through `Ontic.Watches.Deliver`, and the owner's own from the thread page, which also wakes a snooze. When a ready worktree-bound thread's watched PR in its project's repository (matching `worktree_branch` when both are known) merges and no hold waits on the owner there, `Ontic.PrWatcher.merged!/2` settles it quietly, after the merge's own wake. That settle and an agent's `thread.settle` take `Ontic.Threads.quiet_settle_at/1`: the end of a session that got stuck, the start of one still live, else now. It is never later than a stuck end, even one read but not yet written, so a crash the owner has not seen still shows. Every change broadcasts `{:thread_changed, {:thread, id}}` on the threads topic and `{:thread_tucked, id}` on the thread's own (`Ontic.Threads.topic/1`)."
- id: ontic.runtime.session.req.chat_settle_snooze
  priority: must
  statement: "A chat agent's canonical chat settles, snoozes and pins as a thread does, on three nullable times on its `agents` row. `Ontic.Agents.settle/2`, `unsettle/2`, `snooze/3`, `unsnooze/2`, `pin/2` and `unpin/2` write them through the ledger, since `agents` is audited, and a write that changes nothing records no change: a second settle or pin keeps the first time. A settle that is not the owner's never dates after a stuck end (`Ontic.Threads.quiet_settle_at/1`), so it never hides a crash. A pin and a settle or snooze leave each other as they are. Each decides on the row it holds locked, never on the caller's copy. Settling clears a snooze and snoozing clears a settle; a past time answers `{:error, :past}` and writes nothing. The chief of staff's chat goes like any other's, and Home's row stays. Plain, archived agents and agents that are not chats answer `{:error, :not_tuckable}` to all six, with no write and no wake job. `snooze/3` inserts `Ontic.Jobs.SnoozeWake` with the agent's id at that time, its boot and sweep reconcile covers agents too, and an archived agent gets no job. `Ontic.Agents.stir/1` clears the settle and the snooze when a message enters the canonical chat's inbox (`Ontic.Runtime.Inbox.put/2`, so one queued behind a deploy or Recovery counts), when a turn of it finishes, and when a hold, a draft that waits for sign-off included, opens on it or on one of its helpers; inside a caller's transaction it waits for the commit (`Ontic.Repo.after_commit/1`), so a wake never rolls back the message that caused it or announces one that was not saved; it touches no thread and no worker, and a chat that is not put away costs one read. Every change broadcasts `{:thread_changed, {:chat, agent_id}}` on the threads topic. `Ontic.Agents.tucked?/3` keeps the row in the lists while the chat's own session waits, is stuck or runs a turn; a stuck end the owner settled after it happened no longer counts, and a later one does. Delegated workers do not hold it there, since each reports with a message. `Ontic.Agents.Presence.tucked/1` lists tucked threads and canonical chats together with `tuck` (`:settled` or `:snoozed`), and `tucked_counts/1` counts each without building rows."
- id: ontic.runtime.session.req.reliability_launch_and_stderr
  priority: must
  statement: "`Ontic.Runtime.Launch.augmented_path/2` prepends existing user shim, OrbStack, Docker, agent-shim, and Homebrew directories ahead of the inherited PATH while deduplicating in order so managed tools take precedence over `/usr/bin`. `Ontic.Runtime.Session` drives Codex's `skills/list` timeout with a live timer so a silent `skills/list` flushes without hanging, waits 10 seconds for Claude MCP handshake, persists a bounded secret-screened 2 KiB `sessions.stderr_tail` on `:crashed`, `:error`, and `:hung` ends, and exposes bounded `recent_events`, `recent_calls`, and `stderr` in `Ontic.Runtime.info/1`."
```

```spec-scenarios
- id: ontic.runtime.session.scenario.start_writes_one_of_each
  covers:
    - ontic.runtime.session.req.launch_order
  given:
    - "the Triage PM at v3 on Claude work for the work project triage, the fake harness configured, and no live session"
  when:
    - "`start_session/2` runs for the PM's chat"
  then:
    - "it returns a session id; `sessions` has one new row for it with agent version v3; `mcp_tokens` has one new row for that session; the fake harness recorded one start whose env has `ONTIC_SESSION` equal to the id"
- id: ontic.runtime.session.scenario.domain_refusal_writes_nothing
  covers:
    - ontic.runtime.session.req.launch_order
  given:
    - "Env PM on the personal project agent-env, set to Claude k3"
  when:
    - "`start_session/2` runs for Env PM's chat"
  then:
    - "it returns that the profile is disabled and where to enable it, and `sessions`, `mcp_tokens` and the fake harness's start log are unchanged"
- id: ontic.runtime.session.scenario.failed_start_cleans_up
  covers:
    - ontic.runtime.session.req.launch_order
  given:
    - "the Triage PM on Claude, with the configured shim directory pointing at an empty tmp directory"
  when:
    - "`start_session/2` runs for the PM's chat"
  then:
    - "it returns an error; the `mcp_tokens` row it issued has `revoked_at` set; the session row ended with end reason error; the Registry has no `{:chat, pm_id}` key; no OS process carries the session's `ONTIC_SESSION`"
- id: ontic.runtime.session.scenario.two_devices_one_chat
  covers:
    - ontic.runtime.session.req.registry_keys
  given:
    - "no live session for the Triage PM"
  when:
    - "the phone and the desk each call `start_session/2` for the PM's chat at the same moment, from two tasks"
  then:
    - "both calls return the same session id, and there is one new `sessions` row, one new `mcp_tokens` row and one fake-harness start"
- id: ontic.runtime.session.scenario.extractors_and_eval_beside_chat
  covers:
    - ontic.runtime.session.req.registry_keys
  given:
    - "a live Triage PM chat session"
  when:
    - "two Backfill extractor sessions and one eval session of the PM's definition start"
  then:
    - "the Registry holds `{:chat, pm_id}` with its original pid and three distinct `{:session, id}` keys, and four harness processes run"
- id: ontic.runtime.session.scenario.one_worker_per_ticket
  covers:
    - ontic.runtime.session.req.registry_keys
  given:
    - "live worker sessions for TRI-42 and TRI-43"
  when:
    - "`start_session/2` runs again for TRI-42, then TRI-42's session ends as finished and a start for TRI-42 runs once more"
  then:
    - "the first repeat returns TRI-42's live session id and the fake harness recorded no new start; the start after the end launches a new session under `{:worker, \"TRI-42\"}`"
- id: ontic.runtime.session.scenario.equal_input_equal_output
  covers:
    - ontic.runtime.session.req.core_deterministic
  given:
    - "a core state in turn 2 at seq 41 with a Bash tool call open, and the input `{:text_delta, %{message_id: \"msg-9\", text: \"ok\"}}` arriving at 2026-12-04T09:00:00Z"
  when:
    - "`Session.Core` handles the input twice, the second time with the system clock moved forward one day"
  then:
    - "both calls return equal states and equal effect lists, the stamped event's `at` is 2026-12-04T09:00:00Z in both, and the test process received no timer message"
- id: ontic.runtime.session.scenario.turn_walks_statuses
  covers:
    - ontic.runtime.session.req.status_transitions
  given:
    - "a core state in starting"
  when:
    - "the core handles `turn_started` for turn 1, `approval_requested` for Bash, `approval_resolved` with allow, then `turn_done` with stop end_turn"
  then:
    - "the status goes starting, running, waiting, running, idle, and each change emits exactly one record write naming the new status"
- id: ontic.runtime.session.scenario.each_path_one_reason
  covers:
    - ontic.runtime.session.req.one_end_reason
  given:
    - "nine sessions on the fake harness, each idle or mid-turn as its path needs"
  when:
    - "one input each: End session from the page; the idle timer fires; the hang timer fires and the cancel wait passes with the turn still running; the harness exits with status 1 mid-turn and `classify_exit` returns crashed; a `turn_failed` with reason quota and reset_at 2026-12-04T14:00:00Z; a `turn_failed` with reason login_expired; a harness switch to Codex; Recovery on a harness that cannot resume; the owner closes a worker after its last turn"
  then:
    - "the end reasons are ended_by_owner, idle, hung, crashed, quota with `reset_at` 2026-12-04T14:00:00Z, login_expired, harness_switched, host_restarted and finished, one per session"
- id: ontic.runtime.session.scenario.late_inputs_after_end
  covers:
    - ontic.runtime.session.req.one_end_reason
    - ontic.runtime.session.req.status_transitions
  given:
    - "a session that ended as hung at 10:05"
  when:
    - "the harness exit with status 137 arrives, then the idle timer fires, then the owner clicks End session"
  then:
    - "the status stays ended, the end reason stays hung, `ended_at` stays 10:05, and the core emits no record write"
- id: ontic.runtime.session.scenario.property_one_end
  covers:
    - ontic.runtime.session.req.one_end_reason
  given:
    - "generated sequences of harness events, commands, process exits and timer messages, each ending with a process exit"
  when:
    - "the core runs each sequence from a fresh state"
  then:
    - "every run has exactly one transition to ended, and no later input in the run changes its end reason"
- id: ontic.runtime.session.scenario.seq_continues_after_resume
  covers:
    - ontic.runtime.session.req.seq_strictly_increases
  given:
    - "session s1 with `last_seq` 212 when the app stopped, on a fake harness that resumes by id"
  when:
    - "Recovery resumes s1 and the fake harness emits three events"
  then:
    - "the events carry seqs 213, 214 and 215 and arrive on s1's topic in that order"
- id: ontic.runtime.session.scenario.property_seq_and_ring
  covers:
    - ontic.runtime.session.req.seq_strictly_increases
  given:
    - "generated sequences of harness events across several turns"
  when:
    - "the core runs each sequence from a fresh state"
  then:
    - "the stamped seqs strictly increase with no repeats; after each input the ring holds exactly the running turn's events in seq order; the ring is empty after every `turn_done`"
- id: ontic.runtime.session.scenario.idle_holds
  covers:
    - ontic.runtime.session.req.idle_holds
  given:
    - "an idle session with an active job, cron, live child or leftover process"
  when:
    - "the live idle timer fires, then the work ends"
  then:
    - "in-core holds restart the configured idle timer, children and leftovers arm the five-minute recheck, and the session releases on the next firing with no hold"
- id: ontic.runtime.session.scenario.leftovers_dry_run
  covers:
    - ontic.runtime.session.req.leftovers_dry_run
  given:
    - "a harness with a child that left the group, an orphan tagged for the session, and processes in the harness group"
  when:
    - "Reaper.leftovers/4 scans the session"
  then:
    - "it lists the child and orphan, leaves out the harness group and the BEAM's ancestors, and leaves all processes alive"
- id: ontic.runtime.session.scenario.idle_hibernate
  covers:
    - ontic.runtime.session.req.idle_hibernate
  given:
    - "a session whose turn just ended"
  when:
    - "the process has no messages to handle"
  then:
    - "it hibernates and wakes for the next message"
- id: ontic.runtime.session.scenario.idle_rearmed_after_turn
  covers:
    - ontic.runtime.session.req.idle_timer
  given:
    - "a session whose turn 1 ended at 09:00, with a per-session idle limit of 30 minutes"
  when:
    - "the owner's message at 09:20 runs turn 2, which ends at 09:25; the firing armed at 09:00 arrives at 09:30; the firing armed at 09:25 arrives at 09:55"
  then:
    - "the session is live and idle after the 09:30 firing and ends as idle at 09:55"
- id: ontic.runtime.session.scenario.idle_end_then_resume
  covers:
    - ontic.runtime.session.req.idle_timer
  given:
    - "the PM's chat session s1 on a fake harness whose `resumable?` is true, with harness session id h-9, ended as idle at 10:30; and Env PM's session e1 on a fake harness whose `resumable?` is false, ended as idle at 10:30"
  when:
    - "the owner sends m-30 to the PM and m-31 to Env PM at 11:15"
  then:
    - "m-30 starts a new session row whose launch resumes h-9, and s1 stays ended; m-31 starts a new session row with a fresh harness session and no handoff"
- id: ontic.runtime.session.scenario.idle_before_first_turn
  covers:
    - ontic.runtime.session.req.idle_timer
  given:
    - "a chat session started at 09:00 with no prompt, with a per-session idle limit of 30 minutes and `now` passed in"
  when:
    - "no message arrives and the firing armed at 09:00 arrives at 09:30"
  then:
    - "the session ends as idle at 09:30"
- id: ontic.runtime.session.scenario.hang_twenty_and_sixty
  covers:
    - ontic.runtime.session.req.hang_timer
  given:
    - "two running chat turns on a fake harness that honors cancel: one whose last event was a text delta at 10:00, and one whose last event was `tool_started` for Bash at 10:00 with no completion"
  when:
    - "the core handles each hang firing, and each harness ends its turn within the cancel wait"
  then:
    - "the first session's hang fires at 10:20 and the second's at 11:00; each emits a cancel to its harness, its turn ends with stop reason hung, and the session stays live and idle with the same id"
- id: ontic.runtime.session.scenario.hang_ends_extractor
  covers:
    - ontic.runtime.session.req.hang_timer
  given:
    - "an extractor session running a turn whose last event was a text delta at 10:00, on a fake harness that honors cancel"
  when:
    - "the hang firing arrives at 10:20"
  then:
    - "the core emits a cancel and ends the session as hung"
- id: ontic.runtime.session.scenario.hang_paused_while_waiting
  covers:
    - ontic.runtime.session.req.hang_timer
  given:
    - "a chat turn that emitted `approval_requested` for Bash at 10:00, on a fake harness that honors cancel"
  when:
    - "the owner allows it at 12:30 and no harness event follows"
  then:
    - "the session stays waiting from 10:00 to 12:30 and does not end; its hang timer fires at 12:50 and cancels the turn, and the session stays live"
- id: ontic.runtime.session.scenario.hung_harness_ignores_cancel
  covers:
    - ontic.runtime.session.req.hang_timer
    - ontic.runtime.session.req.end_cleanup
  given:
    - "the fake harness under erlexec, directed to hang and to ignore cancel, with the hang threshold set to 2 seconds and the cancel wait to 1 second for this session"
  when:
    - "a turn starts"
  then:
    - "the fake harness receives a cancel, the session ends as hung once the cancel wait passes, and no process of its harness group remains, checked by DOWN message or a bounded poll"
- id: ontic.runtime.session.scenario.duplicate_id_dropped
  covers:
    - ontic.runtime.session.req.message_ids
  given:
    - "a live PM session between turns"
  when:
    - "the phone sends message m-7, reconnects and sends m-7 again"
  then:
    - "the session has one inbox row and one turn for m-7, and the fake harness received one prompt"
- id: ontic.runtime.session.scenario.mid_turn_queue
  covers:
    - ontic.runtime.session.req.queue_and_stop
  given:
    - "turn 3 running on a harness that takes no message during a turn"
  when:
    - "the owner sends m-8 and then m-9 before turn 3 ends"
  then:
    - "the fake harness receives neither during turn 3; m-8 starts turn 4 when turn 3 ends; m-9 starts turn 5 when turn 4 ends"
- id: ontic.runtime.session.scenario.stop_then_redirect
  covers:
    - ontic.runtime.session.req.queue_and_stop
  given:
    - "turn 5 running"
  when:
    - "the owner clicks Stop, then sends m-10"
  then:
    - "the fake harness receives a cancel; turn 5 ends with stop reason cancelled; the session is idle, not ended; m-10 starts turn 6 in the same session"
- id: ontic.runtime.session.scenario.send_now_jumps_queue
  covers:
    - ontic.runtime.session.req.queue_and_stop
  given:
    - "turn 5 running, with m-11 and then m-12 waiting in the inbox"
  when:
    - "the owner taps Send now on m-12"
  then:
    - "the fake harness receives a cancel; turn 5 ends with stop reason cancelled; m-12 starts turn 6 in the same session, and m-11 starts turn 7 when turn 6 ends"
- id: ontic.runtime.session.scenario.inbox_survives_restart
  covers:
    - ontic.runtime.session.req.inbox_survives_restart
  given:
    - "session s1 mid-turn on a fake harness that resumes by id, with an undelivered inbox row holding \"Hold h-31 approved. Run it now.\" and a delivered row for m-12"
  when:
    - "the app restarts and Recovery resumes s1"
  then:
    - "s1 receives h-31's decision and the continue line once each, in the order their rows were inserted; m-12 is not sent again; every delivered row's text is empty"
- id: ontic.runtime.session.scenario.shims_by_absolute_path
  covers:
    - ontic.runtime.session.req.launch_executable
  given:
    - "the shim directory /Users/example/.local/bin, a Grok binary configured at an absolute path, and one definition each on Claude, Codex, Antigravity and Grok"
  when:
    - "`Launch.build/3` runs twice for each definition"
  then:
    - "the executables are /Users/example/.local/bin/claude, .../codex, .../agy and the configured Grok path; both runs return equal results; no file was written; no executable's basename is cl or gx"
- id: ontic.runtime.session.scenario.env_for_claude_work
  covers:
    - ontic.runtime.session.req.launch_env
  given:
    - "session s-1 for the Triage PM on Claude work, production endpoint config, and a tmp copy of the Claude profile registry mapping work to /tmp/reg/claude-work"
  when:
    - "`Launch.build/3` runs"
  then:
    - "the env holds ONTIC_SESSION=s-1, ONTIC_MCP_URL=http://127.0.0.1:4849/mcp, ONTIC_GATE_URL=http://127.0.0.1:4849/gate, ONTIC_MCP_TOKEN equal to the issued bearer, and CLAUDE_CONFIG_DIR=/tmp/reg/claude-work; no env value contains 4848; the registry copy's files are unchanged"
- id: ontic.runtime.session.scenario.grok_unsets_secret_names
  covers:
    - ontic.runtime.session.req.launch_env
  given:
    - "a secret-env names file listing OPENAI_API_KEY and SLACK_BOT_TOKEN"
  when:
    - "`Launch.build/3` runs for a Grok definition and for a Claude definition"
  then:
    - "the Grok env unsets OPENAI_API_KEY and SLACK_BOT_TOKEN; the Claude env does not mention either name and leaves the scrub to its shim"
- id: ontic.runtime.session.scenario.cwd_without_fence
  covers:
    - ontic.runtime.session.req.launch_cwd_and_fences
  given:
    - "the Paths state root /tmp/o/state, TMPDIR /tmp/o/tmp, the project triage, a Codex worker for TRI-42 in the worktree /tmp/o/wt/tri-42 of the repo /tmp/o/repo, and a Claude worker and an agy worker on other tickets"
  when:
    - "`Launch.build/3` runs for the Triage PM's chat, the chief of staff's chat and each worker"
  then:
    - "the PM's cwd is /tmp/o/state/projects/triage, the chief of staff's cwd ends in chief, and the Codex worker's cwd is /tmp/o/wt/tri-42; the Codex launch sets sandbox danger-full-access and no writable roots, the Claude argv carries no sandbox settings, and the agy argv has no `--sandbox`"
- id: ontic.runtime.session.scenario.helper_sibling_cwd
  covers:
    - ontic.runtime.session.req.launch_cwd_and_fences
  given:
    - "a live Triage PM session in projects/triage, and an idle helper row whose cwd is projects/triage from before helpers had their own"
  when:
    - "a new helper of the PM starts, and the idle helper is reopened in place"
  then:
    - "the new helper's row and launch cwd are helpers/triage--<its id> under the state root, the PM's stays projects/triage, and the reopened helper still launches in projects/triage"
- id: ontic.runtime.session.scenario.threads_side_by_side
  covers:
    - ontic.runtime.session.req.project_threads
    - ontic.runtime.session.req.registry_keys
  given:
    - "the Triage PM's canonical chat live, and four threads on triage: Claude work, Codex work, Antigravity personal and Grok work"
  when:
    - "a session starts for each thread, and then once more for each"
  then:
    - "five sessions run under five keys; each thread's row carries its thread, harness and threads/triage--<thread id> cwd, a second start returns the same id, the canonical chat stays in projects/triage, and its key never answers with a thread's session"
- id: ontic.runtime.session.scenario.thread_resume_chain
  covers:
    - ontic.runtime.session.req.project_threads
  given:
    - "an idle-ended canonical Triage PM session, then a newer idle-ended session of thread A, both resumable"
  when:
    - "thread B, thread A and the canonical chat each start"
  then:
    - "B starts fresh, A resumes its own row and the canonical chat resumes its own, never A's"
- id: ontic.runtime.session.scenario.thread_picks_order
  covers:
    - ontic.runtime.session.req.project_threads
  given:
    - "a thread on Codex gpt-6.2-astra at high effort for the Triage PM, whose definition runs Claude"
  when:
    - "the thread starts, then Retry starts it on Claude k3 with sonnet, and another thread's ended Grok row is resumed"
  then:
    - "the first row runs Codex gpt-6.2-astra high, the Retry row Claude k3 sonnet, the resumed row Grok, each in its thread, and the PM's definition still runs Claude"
- id: ontic.runtime.session.scenario.thread_model_on_resume
  covers:
    - ontic.runtime.session.req.project_threads
  given:
    - "the Triage PM runs Claude opus; one thread runs Claude sonnet with an ended row, and two Codex gpt-6.2-astra threads hold a live Codex row and a live Retry row on Claude sonnet"
  when:
    - "a message resumes the ended row, a wake relaunches the idle Codex row and Recovery relaunches the running Claude row"
  then:
    - "the resumed row runs sonnet, the woken row gpt-6.2-astra and the recovered row sonnet, never the PM's opus"
- id: ontic.runtime.session.scenario.archived_thread_refused
  covers:
    - ontic.runtime.session.req.project_threads
  given:
    - "a thread with a live session, and another whose idle row Recovery left with no process"
  when:
    - "the owner archives both, then a start runs for the first, and a start races an archive on a third"
  then:
    - "both rows end as ended_by_owner, the start answers `{:error, :archived}`, the racing pair leaves no live session, and after unarchive the first thread starts again"
- id: ontic.runtime.session.scenario.extractor_without_builtin_tools
  covers:
    - ontic.runtime.session.req.launch_builtin_tools_off
  given:
    - "the seeded Backfill extractor definition (Claude on work, built-in tools off, archive and candidate tools), a profile home with no login and Ontic's /mcp on a loopback port"
  when:
    - "`Launch.build/3` runs for it on Claude, the installed claude starts through the agent shim and gets one prompt, and the same version is built on Codex, Antigravity and Grok"
  then:
    - "the Claude argv carries `--tools` with an empty value, and Claude's system/init lists only mcp__ontic__ tools, archive_read_chunk and candidates_propose among them, with no Bash, Read, Write, Edit, Glob, Grep, WebFetch or Task"
    - "the Codex, Antigravity and Grok builds answer {:error, {:builtin_tools_on, harness}}"
- id: ontic.runtime.session.scenario.bearer_stays_hidden
  covers:
    - ontic.runtime.session.req.token_never_exposed
  given:
    - "a Claude session on the fake harness, whose bearer the test reads from the fake's recorded env"
  when:
    - "the session launches, runs one turn and ends, with logs captured"
  then:
    - "no argv element contains the bearer; `mcp_tokens` holds its hash and not the bearer; no `sessions` or `turns` value contains it; no captured log line contains it or the CLAUDE_CONFIG_DIR value; the MCP config file under the state root had mode 0600 while the session ran and is gone after the end when it held the bearer"
- id: ontic.runtime.session.scenario.end_revokes_and_settles
  covers:
    - ontic.runtime.session.req.end_cleanup
  given:
    - "PM session s1 waiting on ask hold h-40"
  when:
    - "the owner ends the session from the page"
  then:
    - "POST /mcp with s1's bearer answers 401; h-40 is settled with \"The session ended before you answered; nothing ran.\"; the Registry has no `{:chat, pm_id}` key; no process of s1's harness group remains"
- id: ontic.runtime.session.scenario.reaper_catches_escaped_child
  covers:
    - ontic.runtime.session.req.end_cleanup
  given:
    - "the fake harness under erlexec, directed to start a child with setsid that inherits ONTIC_SESSION=s2 and sleeps"
  when:
    - "the owner ends s2"
  then:
    - "that child is gone, and the log names its pid and command"
- id: ontic.runtime.session.scenario.sigkill_node
  covers:
    - ontic.runtime.session.req.beam_kill_leaves_nothing
  given:
    - "a child node running session s3 on the fake harness, which started one child inside its process group and one with setsid, both carrying ONTIC_SESSION=s3"
  when:
    - "the test kills the child node with SIGKILL, then starts the app on a new node so Recovery runs"
  then:
    - "no process of s3's harness group remains after the kill, and after Recovery no process carrying ONTIC_SESSION=s3 remains, both checked by DOWN messages or a bounded poll"
- id: ontic.runtime.session.scenario.two_mb_line_whole
  covers:
    - ontic.runtime.session.req.line_cap
  given:
    - "the fake harness under erlexec, directed to print one 2 MB line"
  when:
    - "the session reads the harness output"
  then:
    - "the harness module receives that line once, byte for byte, and the session keeps running"
- id: ontic.runtime.session.scenario.line_over_cap
  covers:
    - ontic.runtime.session.req.line_cap
  given:
    - "a session on the fake harness with the line cap set to 1 MB"
  when:
    - "the fake harness prints 2 MB with no newline"
  then:
    - "the session ends as error and no process of its harness group remains"
- id: ontic.runtime.session.scenario.crash_then_resume_by_id
  covers:
    - ontic.runtime.session.req.crash_isolated
  given:
    - "PM chat session s1 on a fake harness that resumes by id, with harness session id h-9, and a live worker session for TRI-42"
  when:
    - "s1's harness exits with status 1 mid-turn, then the owner sends m-20 to the PM"
  then:
    - "s1 ends as crashed and stays ended; the TRI-42 worker keeps its pid, registry key and status; m-20 starts a new session s2 whose launch resumes h-9"
- id: ontic.runtime.session.scenario.crash_then_fresh_with_handoff
  covers:
    - ontic.runtime.session.req.crash_isolated
  given:
    - "PM chat session s1 on a fake harness whose `resumable?` is false"
  when:
    - "s1's harness exits with status 1 mid-turn, then the owner sends m-21 to the PM"
  then:
    - "m-21 starts a new session s2 on a fresh harness session, and s2's first prompt begins with a `<ontic-context>` block that carries s1's handoff"
- id: ontic.runtime.session.scenario.recovery_by_kind
  covers:
    - ontic.runtime.session.req.recovery
  given:
    - "rows live when the app stopped, with now at 09:10: chat c1 mid-turn on a harness that resumes by id, worker w1 mid-turn on one that cannot, extractor x1 and eval v1 mid-turn, chat c2 idle since 08:50, chat c3 idle since 08:20; a configured 30-minute idle limit; and a launcher that records its calls"
  when:
    - "`Recovery.run/2` runs"
  then:
    - "the launcher is called for c1 with its harness session id, and c1's inbox holds \"Ontic restarted during your last turn. Continue where you left off.\"; w1 ends as host_restarted and is launched anew with the same line; x1 and v1 end as host_restarted and are not launched; c2 stays live and is not launched; c3 ends as idle"
- id: ontic.runtime.session.scenario.recovery_settles_asks
  covers:
    - ontic.runtime.session.req.recovery
  given:
    - "open ask hold h-50 on chat c1, which resumes by id, and h-51 on worker w1, which cannot resume, both mid-turn when the app stopped"
  when:
    - "`Recovery.run/2` runs"
  then:
    - "h-51 settles with \"The session ended before you answered; nothing ran.\", h-50 settles with a receipt, and neither held call runs"
- id: ontic.runtime.session.scenario.record_through_a_session
  covers:
    - ontic.runtime.session.req.session_records
  given:
    - "the Triage PM at v3 on Claude work, with the fake harness reporting version fake-1.4.0 and session id fh-1"
  when:
    - "a session starts, runs turn 1 from the owner with one approval request, reports usage of 1,200 input and 300 output tokens, and ends as idle"
  then:
    - "the row holds agent version v3, kind chat, harness claude, model, profile work, domain work, project triage, cwd, binary version fake-1.4.0 and a pointer whose id is fh-1; its status went starting, running, waiting, running, idle, ended; end reason idle with `ended_at` set; one `turns` row has seq 1, by owner, stop reason end_turn and that usage; the session's usage equals it"
- id: ontic.runtime.session.scenario.markers_stay_out
  covers:
    - ontic.runtime.session.req.records_hold_no_text
  given:
    - "the owner's message holding ZEBRA-31, and a fake harness that replies OKAPI-77 and calls a tool with input /tmp/plan-QUOKKA.txt"
  when:
    - "the turn ends and the message's inbox row is delivered"
  then:
    - "no column of `sessions`, `turns` or the inbox holds ZEBRA-31, OKAPI-77 or QUOKKA"
- id: ontic.runtime.session.scenario.block_deterministic_and_first_prompt_only
  covers:
    - ontic.runtime.session.req.context_block
  given:
    - "triage with three decisions from the last 30 days and one from 45 days ago, and now at 2026-12-04T09:00:00Z"
  when:
    - "the context block is built twice, a fresh PM session sends two prompts, and a resumed PM session sends one"
  then:
    - "the two builds are byte-identical; the 45-day-old decision is absent; each decision line carries its [[f- ref; the fresh session's first prompt starts with `<ontic-context>`; its second prompt and the resumed session's prompt contain no `<ontic-context>`"
- id: ontic.runtime.session.scenario.decisions_by_world_time
  covers:
    - ontic.runtime.session.req.context_block
  given:
    - "triage decisions all recorded today by a backfill: one decided 60 days ago, one 7 days ago, one yesterday, one with no world time whose Slack source was observed 12 days ago, and one with no world time observed 40 days ago"
  when:
    - "the context block is built"
  then:
    - "the Decisions section lists yesterday's, the 7-day-old and the 12-day-old observed decision, in that order"
    - "the 60-day-old decision and the one observed 40 days ago are absent"
- id: ontic.runtime.session.scenario.work_brief_ignores_personal_sources
  covers:
    - ontic.runtime.session.req.context_block
  given:
    - "a triage decision with no world time of its own, cited by a triage Slack message observed 5 days ago and by a message of the personal project Home observed 60 days ago"
  when:
    - "a work profile's context block is built"
  then:
    - "the Decisions section lists the decision, dated by the triage message alone"
- id: ontic.runtime.session.scenario.brief_cap
  covers:
    - ontic.runtime.session.req.context_block
  given:
    - "triage with 5,000 current facts"
  when:
    - "the context block is built"
  then:
    - "the brief counts at most 6,000 tokens and holds the newest lines, with the oldest dropped"
- id: ontic.runtime.session.scenario.since_contents
  covers:
    - ontic.runtime.session.req.since_list
  given:
    - "the PM's last visit at 2026-12-03T18:00:00Z and now at 2026-12-04T09:00:00Z; since the visit, 7 person facts and 2 decision facts, one stakeholder fact an agent replaced, one conflict opened, worker TRI-42 finished and TRI-43 stuck, 3 pending items for triage and one quota-ended turn; before the visit, 4 more person facts"
  when:
    - "the since list is built"
  then:
    - "it lists person with count 7 and its five newest, decision with count 2, the replaced fact, the conflict, TRI-42 finished and TRI-43 stuck, the 3 pending items and the quota-ended turn; the 4 older facts are absent; no `sessions` row, `mcp_tokens` row or harness process was created"
- id: ontic.runtime.session.scenario.handoff_after_hang
  covers:
    - ontic.runtime.session.req.handoff
  given:
    - "the PM's previous session, the Claude session started 06:41, ended as hung in turn 4, which started at 09:10 with a Bash call in flight"
  when:
    - "the next PM session starts"
  then:
    - "its context block holds a handoff naming turn 4, 09:10 and Bash, and the line \"Your previous session is the Claude session started 06:41; read it with conversations.read if you need it.\""
- id: ontic.runtime.session.scenario.no_handoff_after_idle
  covers:
    - ontic.runtime.session.req.handoff
  given:
    - "the PM's previous session, the Claude session started 06:41, ended as idle, its harness session can no longer be resumed, and its transcript can no longer be read"
  when:
    - "the next PM session starts"
  then:
    - "its context block holds no handoff and still holds the line naming the Claude session started 06:41"
- id: ontic.runtime.session.scenario.handoff_after_switch
  covers:
    - ontic.runtime.session.req.handoff
  given:
    - "a Triage project thread whose Claude session, started 06:41, ended as harness_switched; its transcript opens with an older `<ontic-context>` block, then \"Ship the poller fix\", a reply, a thinking block, a Read call and its output, and \"Cap it at three tries\" with its reply"
  when:
    - "the thread's next session starts fresh on the same domain"
  then:
    - "its first prompt opens with one `<ontic-context>` block whose handoff carries \"User: Ship the poller fix\" through \"You: Capped at three tries in poller.ex.\" with no older block, thinking or tool output, and names the Claude session started 06:41; the new row's handoff_from_id is the switched session's id; and no Postgres table holds the carried text"
- id: ontic.runtime.session.scenario.canaries_absent
  covers:
    - ontic.runtime.session.req.context_visibility
  given:
    - "the visibility sweep's canaries seeded (a fact corrected away from CANARY-CORRECTED, an eval question holding CANARY-EVAL, a fake token in the archive fixture) and a personal-domain fact holding CANARY-PERSONAL on agent-env"
  when:
    - "the context block and the handoff are built for every seeded agent, including the Triage PM on Claude work"
  then:
    - "no block or handoff contains CANARY-CORRECTED, CANARY-EVAL or the fixture token, and the Triage PM's block does not contain CANARY-PERSONAL"
- id: ontic.runtime.session.scenario.presence_follows_pages
  covers:
    - ontic.runtime.session.req.presence
  given:
    - "no page connected"
  when:
    - "the signed-in phone connects to /, the desk connects, the phone disconnects, the desk disconnects, and then /login connects with no sign-in"
  then:
    - "`Presence.connected?/0` reads false at the start, then true, true, true, false and false after each step"
- id: ontic.runtime.session.scenario.live_work_holds_idle
  covers:
    - ontic.runtime.session.req.work_outside_turn
    - ontic.runtime.session.req.idle_timer
  given:
    - "a session whose turn started background subagent w1 and ended at 09:01, with a per-session idle limit of 30 minutes"
  when:
    - "the idle timer fires at 09:31, w1 ends at 09:50, and the timers fire at 10:01 and 10:20"
  then:
    - "the session is still idle after 09:31 with the idle timer armed again; w1's end arms a fresh 30 minutes; the 10:01 firing of the earlier arming ends nothing; the session ends as idle at 10:20"
- id: ontic.runtime.session.scenario.live_work_hang_length
  covers:
    - ontic.runtime.session.req.work_outside_turn
    - ontic.runtime.session.req.hang_timer
  given:
    - "a running turn whose subagent w1 is live"
  when:
    - "a text delta arrives, then w1 reports progress, then w1 ends"
  then:
    - "the hang timer arms at 60 minutes for the delta and again for the progress, and at 20 minutes once w1 has ended"
- id: ontic.runtime.session.scenario.work_request_outlives_turn
  covers:
    - ontic.runtime.session.req.work_outside_turn
    - ontic.runtime.session.req.status_transitions
  given:
    - "a running turn with live subagent w1, the turn's own open request r0 and w1's open request r1"
  when:
    - "the turn ends, the owner allows r1, w1 raises r2 between turns, and w1 ends"
  then:
    - "the turn's end withdraws r0 only and leaves the session waiting; the owner's allow reaches the harness and the session goes idle; r2 makes it waiting again; w1's end withdraws r2 and the session is idle"
- id: ontic.runtime.session.scenario.agent_turn_after_end
  covers:
    - ontic.runtime.session.req.work_outside_turn
  given:
    - "a session whose turn 1 ended at 09:00"
  when:
    - "the harness reports turn_started with no message at 09:05, then text and turn_done"
  then:
    - "turn 2 is recorded by agent at 09:05, the idle timer is disarmed, its events fill the ring, and it ends as end_turn with the session idle"
- id: ontic.runtime.session.scenario.paced_bench_reply
  covers:
    - ontic.runtime.session.req.paced_text
  given:
    - "a running turn with the pace on, and the 10.7 KB bench reply in 24-byte deltas at 240 characters a second (one every 100 ms), then its message_done 50 ms after the last"
  when:
    - "the core takes each input on a fake clock that fires every due timer first"
  then:
    - "the joined releases equal the reply; there are fewer than a third as many releases as deltas; every release but the last ends at a line's end or a sentence's; no two releases are under 60 ms apart except the done flush; no release but the done flush ends mid-line inside a fence or on a title"
- id: ontic.runtime.session.scenario.paced_sentences
  covers:
    - ontic.runtime.session.req.paced_text
  given:
    - "a running turn with the pace on, and a made-up reply with abbreviations, numbers, file names, links, code, a list, a table and Japanese, in the delta sizes and gaps recorded from Claude, Codex and Antigravity, and the delta sizes of Grok"
  when:
    - "each program writes the reply, and another message pauses for 1 s in the middle of a sentence"
  then:
    - "the joined releases equal the reply; every release but the last ends at a line's end or a sentence's, read from the text alone; no program changes the page more than 3.5 times a second; the pause cuts no sentence in two"
- id: ontic.runtime.session.scenario.sentence_ends
  covers:
    - ontic.runtime.session.req.paced_text
  given:
    - "sentences that end in each mark, and marks that end none: an abbreviation, a number, a file name, a link, inline code, bold text and a small letter after the mark"
  when:
    - "`Ontic.MarkdownBlocks` reads each text whole and byte by byte"
  then:
    - "both reads name the same last sentence end, and with none the late cut is a finished line, a clause or a word outside open marks"
- id: ontic.runtime.session.scenario.paced_idle_flush
  covers:
    - ontic.runtime.session.req.paced_text
  given:
    - "a running turn with the pace on"
  when:
    - "\"The poller is healthy.\" and a blank line arrive at 0 ms, half of the next paragraph arrives at 50 and 100 ms, nothing comes for 2 s, and more of that paragraph arrives at 2,300 ms"
  then:
    - "the first paragraph goes out at 0 ms; the half paragraph goes out whole at 1,600 ms, with nothing held and the pace timer disarmed; the paragraph's end goes out at 2,300 ms"
- id: ontic.runtime.session.scenario.paced_rows_flush
  covers:
    - ontic.runtime.session.req.paced_text
  given:
    - "a running turn with the pace on"
  when:
    - "message m1 writes a paragraph and half another, a tool starts, message m2 writes half a sentence, and the turn ends"
  then:
    - "every release of m1 carries a seq below the tool_started; the turn checks read the whole text of both messages; turn_done's seq is above every release"
- id: ontic.runtime.session.scenario.paced_end_paths
  covers:
    - ontic.runtime.session.req.paced_text
  given:
    - "a running turn with the pace on, holding half a paragraph"
  when:
    - "the turn ends by turn_done, by the hang on an extractor, by the cancel wait on a chat whose harness did not stop, or by the harness's exit"
  then:
    - "each path stamps the held text before the turn checks, which read it, and leaves zero bytes held"
- id: ontic.runtime.session.scenario.paced_per_message
  covers:
    - ontic.runtime.session.req.paced_text
  given:
    - "a running turn with the pace on, the agent's message and a subagent's message under another id"
  when:
    - "the agent writes a paragraph at 0 ms, and at 30 ms another and half a third, while the subagent writes one long sentence with commas, a piece every 100 ms from 40 ms"
  then:
    - "the agent's paragraphs go out at 0 and 700 ms and its half paragraph at 1,530 ms, 1,500 ms after its last delta; the subagent's text goes out only by its own hold, at 2,040 ms up to its last comma, and it still holds what came after"
- id: ontic.runtime.session.scenario.paced_hold_ceiling
  covers:
    - ontic.runtime.session.req.paced_text
  given:
    - "a running turn with the pace on"
  when:
    - "one message writes a line with no release point every 100 ms for 2 s, and another writes a heading at 2,000 ms, then its first line every 100 ms until it ends at 4,100 ms"
  then:
    - "the line goes out at 1,500 ms up to its last space; the heading goes out with its whole first line at 4,100 ms and never alone; long held text is cut at its last finished line, or outside a fence at its last space"
- id: ontic.runtime.session.scenario.paced_long_fence
  covers:
    - ontic.runtime.session.req.paced_text
  given:
    - "a running turn with the pace on, and a 31 KB spec file with its own three-backtick fences inside a four-backtick markdown fence, in 24-byte deltas at 400 characters a second with no pause, then its message_done"
  when:
    - "the core takes each input on a fake clock that fires every due timer first"
  then:
    - "the first release inside the fence goes out within 1.5 s of its opening line; no two releases are under 400 ms apart except the done flush; no release ends mid-line inside a fence, no byte waits past 1.5 s, and more than 100 releases end inside the fence; the joined releases equal the reply; each open render up to its last line starts the final render, which equals the joined text's render"
- id: ontic.runtime.session.scenario.paced_off_turn
  covers:
    - ontic.runtime.session.req.paced_text
  given:
    - "a session with no turn running, and a running turn with the `pace: false` limit"
  when:
    - "text deltas arrive"
  then:
    - "each delta is stamped as it came, and no pace timer arms"
- id: ontic.runtime.session.scenario.release_points
  covers:
    - ontic.runtime.session.req.paced_text
  given:
    - "t3code's splitter cases: a fence left open, fences inside list items, a line that starts with inline triple backticks, titles, a tight list, a list marker with no content yet, a table, CR and CRLF line ends, and a CRLF split across deltas"
  when:
    - "`Ontic.MarkdownBlocks` reads each text whole and byte by byte"
  then:
    - "both reads give the same last release point, the one t3code's cases name; reading 100,000 characters in 24-byte deltas costs under 20 times what 10,000 cost, a long open fence included"
```

```spec-verification
- kind: tagged_tests
  covers:
    - ontic.runtime.session.req.restart
    - ontic.runtime.session.req.granted_hints
    - ontic.runtime.session.req.plain_thread
    - ontic.runtime.session.req.move_into_project
    - ontic.runtime.session.req.side_chat
    - ontic.runtime.session.req.thread_settle_snooze
    - ontic.runtime.session.req.chat_settle_snooze
    - ontic.runtime.session.req.remote_message_sender
    - ontic.runtime.session.req.watch_wake
    - ontic.runtime.session.req.wake_follows
    - ontic.runtime.session.req.cross_domain_allowance
    - ontic.runtime.session.req.command_turns
    - ontic.runtime.session.req.live_catalogs
    - ontic.runtime.session.req.mcp_before_first_turn
    - ontic.runtime.session.req.image_messages
    - ontic.runtime.session.req.helper_kind_and_effort
    - ontic.runtime.session.req.effort_everywhere
    - ontic.runtime.session.req.council_seat
    - ontic.runtime.session.req.launch_order
    - ontic.runtime.session.req.registry_keys
    - ontic.runtime.session.req.project_threads
    - ontic.runtime.session.req.standalone_threads
    - ontic.runtime.session.req.core_deterministic
    - ontic.runtime.session.req.status_transitions
    - ontic.runtime.session.req.one_end_reason
    - ontic.runtime.session.req.seq_strictly_increases
    - ontic.runtime.session.req.idle_timer
    - ontic.runtime.session.req.hang_timer
    - ontic.runtime.session.req.message_ids
    - ontic.runtime.session.req.queue_and_stop
    - ontic.runtime.session.req.next_step
    - ontic.runtime.session.req.notices_together
    - ontic.runtime.session.req.inbox_survives_restart
    - ontic.runtime.session.req.silent_turn
    - ontic.runtime.session.req.launch_executable
    - ontic.runtime.session.req.native_same_account
    - ontic.runtime.session.req.launch_env
    - ontic.runtime.session.req.own_places
    - ontic.runtime.session.req.own_tmp
    - ontic.runtime.session.req.launch_cwd_and_fences
    - ontic.runtime.session.req.launch_builtin_tools_off
    - ontic.runtime.session.req.plan_nudge
    - ontic.runtime.session.req.token_never_exposed
    - ontic.runtime.session.req.end_cleanup
    - ontic.runtime.session.req.beam_kill_leaves_nothing
    - ontic.runtime.session.req.line_cap
    - ontic.runtime.session.req.crash_isolated
    - ontic.runtime.session.req.turns_at_once
    - ontic.runtime.session.req.recovery
    - ontic.runtime.session.req.session_records
    - ontic.runtime.session.req.context_fill
    - ontic.runtime.session.req.compactions_backfill
    - ontic.runtime.session.req.turn_tools
    - ontic.runtime.session.req.turn_model
    - ontic.runtime.session.req.records_hold_no_text
    - ontic.runtime.session.req.context_block
    - ontic.runtime.session.req.start_list
    - ontic.runtime.session.req.since_list
    - ontic.runtime.session.req.handoff
    - ontic.runtime.session.req.context_visibility
    - ontic.runtime.session.req.derived_tool_events
    - ontic.runtime.session.req.call_cache
    - ontic.runtime.session.req.presence
    - ontic.runtime.session.req.work_outside_turn
    - ontic.runtime.session.req.subagent_state
    - ontic.runtime.session.req.paced_text
    - ontic.runtime.session.req.reliability_launch_and_stderr
```
