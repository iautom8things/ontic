# Workers the PM starts and steers

A worker is one agent session on one bw ticket, run by Ontic in a git worktree of the ticket's repo. The spec gives the triage PM this job in week one: it "starts worker sessions through the app, one per bw ticket, on any harness and profile, and monitors them: what each is doing, what it finished, what is stuck. Workers are app-run sessions, never old-fleet panes." In Operator Job step 5, the owner tells the PM about new work, and it files tickets, starts one worker per ticket and reports after, with no click from them.

The PM steers workers with four tools. `workers.start(ticket_ref, harness?, model?, profile?, effort?)` finds the ticket on the configured board list (reading 11), takes the project whose workdir is the ticket's board (else the caller's), makes or reuses the ticket's worktree, and starts a session from the Worker template through `Runtime.start_session/2`, the one launch path. `workers.status` reads Ontic's records. `workers.stop` and `workers.message` steer a running worker. At most four workers run at once (03 §11). 04e L3 found the plan silent on the fifth ticket, so the fifth queues, and the tool's answer says so in words the PM's report carries. The cap is a throughput setting, not a floor, since agent runs never count as spending, so a queued worker offers Start now anyway.

The worktree comes from a `wt` command when this machine has one on the tool path. `wt new <branch> --json` makes the worktree beside the primary checkout from the remote's default branch, copies a finished build into it, and prints one JSON list with its path and, when its setup went wrong, a `problem`. A machine without `wt` gets `git worktree add` from the same branch, in `<repo>-<ticket>` beside the primary checkout. So does one where `wt new` fails and leaves no worktree, since another program called `wt` can be on the path. The branch is the ticket ref, which is how the floor tells the worker's own `git worktree remove` and `git branch -D` from anyone else's.

Making a worktree and setting it up are separate, and only the first can stop a worker. Until 2026-12-23 Ontic ran the repo's own Make targets, which did both in one step and removed the worktree when either failed. On 2026-12-17 three setup faults in a row, none of them in the checkout, kept every worker off one repo for five hours. Now a worker starts in whatever git made, and its first message names what went wrong.

The track (Started, Working, Checks, PR open, Merged) comes from the worker's own events (04c boundary 3). The PR watcher can advance a watched PR to Merged. Issue imports never advance the track. 06's glossary rules that a merged PR reads "Merged", never "Done". Own-ticket cleanup is C3's class: the floor lets it run, and this subject records it and reports it. Stop leaves the worktree and the branch as they were. Ontic puts away a worktree nobody has used for 3 days and brings it back when its worker starts again (ontic.worktrees.put_away). It never deletes a branch.

/workers follows j-ontic: worker objects with the state top right, harness, model and profile in one sentence, the five-stop track, a Last action line, Open thread as the primary with Stop, the worker that needs the owner first, quota objects under "Turns that ended early", and the worker setup object. No picker option carries an "asks you for every tool" label: Grok runs with the definition's permission behind Ontic's hook answer, and Antigravity without plugin hooks runs gate-answered (the owner's friction ruling of 2026-12-04 replaces 04e L4's label).

Stage F builds all of it on the fake harness and a temp board. `Ontic.Worktrees` sits behind a behaviour, and the real `wt` runs only in gates-host temp repos with no remote, never in a ~/dev/work repo (04b T15). Stage X step 6 proves it live: the PM starts two workers on two real tickets and reports their state, and docs/acceptance.md records that run. The e2e requirement below is its repeatable form on a scratch board.

A worker can also run an ad-hoc brief instead of a ticket. 176 of the owner's 236 local repos have no beadwork branch, and a one-off review or fix should not need a fake bw ticket. `workers.start` then takes `prompt` with a `repo` from the repo catalog or a `project`, never an arbitrary path. The worker goes by a fresh `adhoc-<slug>-<4hex>` ref, and the brief waits in a 0600 file under the state root until its kickoff reaches the session, so the records still hold no text.

Out of scope: the floor's classes for merges, deletes and cleanup (ontic.runtime.floor), the session lifecycle, inbox and Recovery (ontic.runtime.session), the Retry list and its order (ontic.domains), the thread page at /chat/<ticket> (C4a), and the Worker template's seed (ontic.agents).

```spec-meta
id: ontic.workers
kind: workflow
status: draft
summary: "workers.start, status, stop and message let the PM run one worker session per bw ticket on any harness and profile, through start_session/2 with the Worker template. The ticket must be on a configured board, and a ticket on an unlisted board is refused with an Add this board item; one ticket has at most one worker. The worktree comes from wt new <ticket> when the host has wt, else git worktree add to <repo>-<ticket>, and is reused when it exists. The domain rule is checked before any worktree or queue entry. At most 4 run at once; the fifth queues durably, its answer reads \"All 4 worker slots are busy, so it starts when one frees up.\", and the oldest queued starts when a slot frees; Start now anyway starts a queued worker above the cap. The track (Started, Working, Checks, PR open, Merged) moves forward only on the worker's own events, plus Merged when the PR watcher reads its PR merged on GitHub, and a merged PR reads \"Merged\", never \"Done\". One PR watcher, not each agent, follows a worker's open PR on GitHub with one GraphQL request per account per minute, wakes the worker only when checks fail, a reviewer requests changes or the PR conflicts, and shows the PR's state as a quiet chip on its card. A setup that goes wrong never stops a worker or deletes a worktree; the worker's first message names the problem. Own-ticket branch and worktree cleanup acts and reports; Ontic puts away a worktree nobody has used for 3 days, or a finished worker's 2 hours after its PR merged, brings it back when its worker starts again, and never deletes a branch. Worker records hold no tool or message text. A worker can run an ad-hoc brief on a listed repo with no board, under a fresh adhoc- ref, its brief screened for secrets and kept in a private file only until the kickoff reaches its session, with the caller's domain and login checked before anything is written. /workers shows worker objects need first, with Open thread as the primary and Stop, quota objects under \"Turns that ended early\", and a setup picker that starts from a ticket or an ad-hoc brief."
surface:
  - lib/ontic/bw/distribution.ex
  - lib/ontic/bw/links.ex
  - lib/ontic/bw/provision.ex
  - lib/ontic/workers.ex
  - lib/ontic/workers/signs.ex
  - lib/ontic/safety/ask_first.ex
  - lib/ontic/workers/commitment.ex
  - lib/ontic/workers/owner_instruction.ex
  - lib/ontic/workers/proposal.ex
  - lib/ontic/workers/wake.ex
  - lib/ontic/workers/handoffs.ex
  - lib/ontic/workers/apply.ex
  - lib/ontic/workers/placement.ex
  - lib/ontic/workers/admission.ex
  - lib/ontic/workers/machines.ex
  - lib/ontic_web/live/workers_live/auto.ex
  - lib/ontic_web/components/machine_load.ex
  - lib/ontic/fleet/scheduler.ex
  - lib/ontic/fleet/scheduler/picks.ex
  - lib/ontic/workers/preflight.ex
  - lib/ontic/workers/publish.ex
  - lib/ontic/workers/truth_check.ex
  - lib/ontic/workers/worker.ex
  - lib/ontic/workers/tickets.ex
  - lib/ontic/workers/track.ex
  - lib/ontic/workers/server.ex
  - lib/ontic/workers/supervisor.ex
  - lib/ontic/worktrees.ex
  - lib/ontic/tools/workers.ex
  - lib/ontic/tools/patch.ex
  - lib/ontic_web/peer/agent_controller.ex
  - lib/ontic_web/peer/operator_controller.ex
  - lib/ontic/fleet/remote.ex
  - lib/ontic/repos/catalog.ex
  - lib/ontic_web/live/workers_live.ex
  - lib/ontic_web/components/worker_components.ex
  - lib/ontic/pr_watcher.ex
  - lib/ontic/pr_watcher/watch.ex
  - lib/ontic/pr_watcher/opened.ex
  - lib/ontic/pr_watcher/github.ex
  - lib/ontic/pr_watcher/poller.ex
  - lib/ontic/pr_watcher/rate_limit.ex
  - lib/ontic/pr_watcher/token.ex
  - lib/ontic/pr_watcher/token/gh.ex
  - lib/ontic/jobs/pr_watch_poll.ex
  - lib/ontic/jobs/pm_handoff_sweep.ex
  - lib/ontic/jobs/worker_notify.ex
  - lib/ontic/jobs/promise_wake.ex
  - lib/ontic/workers/promise.ex
  - lib/ontic/flows.ex
  - lib/ontic/flows/run.ex
  - lib/ontic/flows/step.ex
  - lib/ontic/flows/reducer.ex
  - lib/ontic/flows/gist.ex
  - lib/ontic_web/live/flow_tick.ex
  - lib/ontic/jobs/flow_advance.ex
decisions:
  - ontic.decision.one_launch_path
  - ontic.decision.domain_rule
  - ontic.decision.deny_and_hold
  - ontic.decision.harness_transports
  - ontic.decision.ledger_transact
  - ontic.decision.pointers_not_copies
  - ontic.decision.test_tiers
  - ontic.decision.friction_floor
  - ontic.decision.pr_watcher
```

```spec-requirements
- id: ontic.workers.req.oban_flows
  priority: must
  statement: "`Ontic.Flows` provides a durable, crash-proof, Postgres-backed multi-stage orchestration engine backed by `flow_runs` and `flow_steps`, a pure deterministic state-machine reducer (`Ontic.Flows.Reducer`), and short transactional `Ontic.Jobs.FlowAdvance` workers on the `:orchestration` queue (unique on `:flow_run_id` across `[:available, :scheduled]`, serialized per run with `Ontic.Repo.advisory_lock!(\"flow_run:\" <> run_id)`). `Flows.start_run/2` creates the run, its steps, and the initial `FlowAdvance` job in one transaction. The reducer supports `sequential` (stage-by-stage with prior outputs carried in context and prompts), `parallel` (all pending steps dispatched at once), and `fan_out_join` (parallel stages behind explicit stage barriers that feed combined prior-stage outputs into subsequent stages), automatically retries failed steps while `attempt < max_attempts`, fails the run and cancels remaining steps once retries exhaust, and handles explicit cancellation cleanly. `Flows.record_step_result/3` secret-screens outputs and errors through `Ontic.Secrets` before persisting and transactionally enqueues `FlowAdvance`. Reaching `:completed` or `:failed` wakes `parent_thread_id` or `parent_session_id` idempotently under a deterministic message id (`flow-done:<run_id>`) with a summary of every stage. The transaction that ends the run also stores a `FlowAdvance` job for 30 seconds later, which sends the notice if a stop cut it. A notice the parent cannot take is kept and tried again like a helper's answer (ontic.helpers.answer_returns). A step's session answers only its flow, also after a restart. No step starts before Recovery has finished, and a job that a stop cut runs again at boot. `Flows.reconcile_stuck/1` is wired into `Ontic.Jobs.ReliabilitySweep`, harvesting finished step sessions (`sessions.council_answer_text` or failure reason) and re-enqueueing `FlowAdvance` for stranded runs so multi-stage flows survive crashes and app restarts without losing progress."
- id: ontic.workers.req.pm_handoffs
  priority: must
  statement: "A deploy hold receipt checks the saved revision before confirming it. Only the ontic project reports the local ship status. A project lead with PM commitments enabled takes local ticket starts from the canonical chat against a current owner-accepted revision. Bind each revision to the board, outcome and source and either the owner message id and exact quote or an owner tap on a saved proposal. The PM can only offer terms with workers.propose. Save the board title with the proposal. Allow at most fifty open proposals across the project under a project lock. Dismissal grants nothing. Undo records the cancellation time and clears approval under the instruction lock so a later resume cannot dispatch. Match holds by board identity across linked checkouts at authorization and session admission. Bound refresh attempts for an unavailable ticket. Serialize taps and dismissals, reject replay, and recheck the ticket contents and instruction revision at acceptance. Only a direct owner instruction can accept work or lift a hold. The owner's own tap on Start, Retry or Start now anyway is one: it always starts the ticket, after a hold, a change or a used approval too, and is saved as the newest instruction with the quote \"Start\". A hold they place later still stops that worker. Acceptance dispatches immediately (and Undo cancels the revision and stops an already-dispatched worker cleanly under lock); lead PM retries on already-accepted tickets authorize without re-passing `pm_revision`. A ticket hold cannot create approval. A proposal, priority or notice grants no start. Serialize all worker admissions with holds, including message and watch resumes. Reserve the session, kickoff and revision together. Recover that session after interruption. Defer queued work during drain and board loading. Check unresolved dependencies without a viewer. Keep dispatch pending independently of notice delivery. PM handoff reconciliation runs durably via `Ontic.Jobs.PmHandoffSweep` on `:orchestration` (triggered by `Ontic.Workers.Server.reconcile/1` and `ReliabilitySweep`, using `Ontic.Workers.Handoffs.reconcile_project_id/2`) instead of an in-memory 15s timer; delivery failures use capped exponential backoff (never permanently wedging after 3 attempts) and clear failure automatically once delivery recovers. Wake stranded inboxes in place. Forward a worker deploy receipt once per deployment unless the lead received it. Detect completed turns on the newest worker session. Stopping a queued worker cancels that revision. A first hold or a proposal hold grants no approval on release. Require the current board head before starting. Stop polling when all tickets close. Disabling PM commitments preserves admitted resumes unless held. Report a late hold accurately. Reconcile board readiness, worker completion, review state and deployment receipts after Recovery without a viewer. Wake once per meaningful change and respect drain, quota, domain, review and release rules. Keep owner verification separate. Disabling PM commitments preserves records and rejects stale commands. Agent promises with `due_at` wake their owning thread via `Ontic.Jobs.PromiseWake` (recording `reminded_at` idempotently) and overdue unreminded promises are healed by `ReliabilitySweep`."
- id: ontic.workers.req.truth_checks
  priority: must
  statement: "The worker patch broker (`Ontic.Tools.Patch`) checks the actual Git tree against current owner-confirmed project decision notes whose applies_to qualifier names protect:path. An owner assertion of that qualifier counts as confirmation. An agent assertion requires explicit owner confirmation. A Work worker sees no Personal decisions, including through the rule version. The broker defaults to warn-only (applying the patch and noting matched decision refs without blocking). When a linked machine started the worker, its snapshot and status carry `changed_protected`, and the notice to the starter says that it changed files a project rule there protects. Only host-certified restricted workers with a read-only checkout can enforce blocking decisions. A held patch changes neither checkout nor index. Its request is screened with no transaction open, and a session that changed meanwhile gets no hold or receipt. Only a live matching session can spend an approved exception once, within ten minutes, for the same worktree, base tree, patch bytes and rule version. The broker holds no database lock or transaction while Git runs, so other saves go on. It checks permission before Git writes and spends nothing. Git writes the patch's files into a private folder on the checkout's own disk, in the Git folder or beside the checkout, so filters, line endings, modes and sparse patterns apply as in a normal checkout. Then, before anything in the checkout changes, it refuses a patch that would overwrite local edits, that adds a file where the checkout has one Git does not track or ignores, that has a name which is the same file on this disk as another one in the patch or a tracked one, whose full path is too long to reach from the private folder, or that reaches a folder on a different disk. It also refuses a sparse checkout that does not match its patterns, and a checkout with no place for the folder on its own disk. A locally edited file outside the sparse patterns is no obstacle and stays as it is, and so does a skipped file on disk that the patch edits when Git is told to expect one. An empty folder in the way is no obstacle. One short transaction then checks again the profile's domain, access to the project, the agreements on the profile and model, the live session with its agent version, mode, worktree and project, and the approval. The host's policy is read again just before it. If any of these no longer allows the patch, it stops with the reason and keeps the approval unspent. No file, folder, mode, time or index in the checkout has changed. Otherwise the same transaction spends the approval and saves the receipt as published. The broker then moves each original aside, renames the new files into place and puts the new index in last, with no filter run. If a file changed since the check or a move fails, it moves the originals back with their bytes, modes and times, removes only folders it made, returns the approval and settles any report. A project rule that changed since the first check does not stop the patch, even one that now protects its files. That transaction then also opens one report for the owner on Home, which names the worker, the ticket, the patch digest and each rule that was added, changed or removed, and no file path. Confirming a rule again is no change, and neither is a decision note that restricts nothing. A session that may not see one of those rules does not see the report, and Thumbs up on it confirms no rule. A rule saved after that transaction counts as a later change and gets no report. A ticket hold stops only later worker starts, so it does not stop a patch. Git startup and execution during publication share a 25-second deadline. The broker finishes Git process group cleanup before it goes on, including after normal leader exit. A failed Git command, a timeout or unverified cleanup leaves the checkout untouched and the approval unspent. If an original cannot be moved back, the worker is told that its files need repair and the private folder keeps that original. If the caller is killed, the step under way still ends and the private folder goes. The next patch removes a folder left by a run that died, unless it holds an original. Approval binds the physical checkout and Git directory. Run free and gate-answered workers gain no shell holds. Preflight also recognizes confirmed owner path directives. The broker refuses publication when an owner restriction prohibits the worker profile or model. Queue promotion checks current restrictions before creating a workspace."
- id: ontic.workers.req.local_board
  priority: must
  statement: "A starter release includes the pinned upstream Beadwork executable and its verified MIT notice. Legacy hosts keep their resolved executables. Provisioning clears inherited Git overrides. It validates an existing local branch before any fallback, refuses a non-board ref and keeps the local board when offline. Like bw sync, it discovers remotes only in the repository’s own config, excludes included files, checks live remote heads in alphabetical order, tracks the exact commit from the first reachable remote with a board and seeds only after every remote confirms absence. If the first matching remote has only a branch ending in /beadwork, setup refuses to attach. With both names it uses refs/heads/beadwork. A successful probe with stderr is ambiguous and stops setup. Setup refuses leftover upstream configuration before seeding. It checks shared history even for an already tracked board and repairs missing tracking for related boards with unpublished or unpulled tickets. Explicit fetches ignore configured destination mappings so they cannot overwrite local branches. It refuses divergent or unrelated histories, failed tracking writes and conflicting sync destinations, including the first push to a sole remote, the configured beadwork.remote or origin even when a remote is unreachable. A fetch mapping that hides a configured upstream does not make the board untracked. It never replaces a branch or moves HEAD. Without a local board, an unreachable remote with no reachable board, an unwritable checkout or missing Git identity leads to a private companion whose workers use the project checkout. A single-branch clone adds only the missing board fetch mapping. Retries reuse the board even after initialization stops before the local ref is published. `Provision.attach/1` only brings along a board that exists: the local branch, else a branch that tracks the board of the alphabetically first remote this clone has fetched. It asks no remote, moves no HEAD, makes no board and no companion, and says when there is none."
- id: ontic.workers.notify_starter
  priority: must
  statement: "`workers.start` and a brief's start take `notify`. With `notify: true`, `Ontic.Workers.Server` tells the starting session immediately when a turn leaves the worker idle with no queued messages, holds or approvals. Boot and watch recover a missed idle notice. Each session and turn gets one notice, including after a follow-up. No idle notice goes out before the first turn. Session ends still report their reason, except that idle expiry adds no second notice for the same turn. A failed queued launch reports its error once. Each notice names the worker, then the starter's other workers that queue, start or work, then those that are idle, those on linked machines too. `Ontic.Watches.Deliver` wakes or resumes the starter with a peer message via workers.notify. A start whose own call failed answers the error and sends nothing more, and a worker its starter stopped itself sends nothing. Without `notify`, the row keeps false and nothing is sent, but a start that outlasts its call turns the notices on, except for a member of a swarm (ontic.swarms.members). Stopping a live worker ends its active watches as worker_stopped."
- id: ontic.workers.start_runs_worker
  priority: must
  statement: "`workers.start(ticket_ref, harness?, model?, profile?, effort?)`, called over /mcp by a session whose agent version grants it, starts exactly one worker session through `Runtime.start_session/2` and no other process launcher. The session runs the Worker template's current agent version, and its row records kind worker, the ticket ref, the project whose board holds the ticket, the worktree as its cwd and the calling session as `parent_session_id`, or no parent when an agent on another machine started it (ontic.workers.remote_callers). A harness, model or profile left out of the call comes from the Worker template's version, but for the profile of a work ticket (ontic.workers.work_profile_default), and one given in the call applies to this session only and writes no agent version. An `effort` works the same way (ontic.workers.effort). No tmux, herdr or relay command runs. The answer names the ticket, harness, model, profile, worktree path and session id."
- id: ontic.workers.effort
  priority: must
  statement: "`workers.start` takes an optional `effort`, for a ticket and for a brief. `Ontic.Harness.Models.check/4` checks it, as for `helpers.ask`, on the machine that starts the worker and against the harness, login and model that the worker really gets, after the template and the domain's default. One that this model does not take is refused with those it takes, before a row, a worktree or a session exists. The `workers` row keeps it (`effort`) for a queued start, which is checked again before its worktree is made, and for a Retry, which drops it when the new harness or model does not take it. The session starts at it and keeps it when it resumes, when Ontic restarts and when a full context begins a new session, which also keeps the worker's harness, model and login. Left out, the worker runs at the Worker template's effort, the row holds none and the answer names none. Both `/peer/v1/agent/workers/start` and `/peer/v1/operator/workers/start` take it. A machine whose Ontic is too old (`Ontic.Fleet.Protocol.too_old?/1`) gets no start, and the caller reads why; a start that names no machine never picks such a one."
- id: ontic.workers.follows_run_free
  priority: must
  statement: "Each session of a worker starts with `Ontic.Workers.permission/1`: the owner's pick on the worker's switch, else Run free while the session on this machine that started the worker runs free (`Ontic.Helpers.permission/1`), else the Worker template's permission. A member of a swarm is such a worker. Of these only the owner's pick is saved. So a restart, a resume and a later session keep Run free as long as the starter has it, and a later start of the same ticket by a session in Ask me, or by the owner, starts without it. The holds on irreversible acts stay."
- id: ontic.workers.keeps_ask
  priority: must
  statement: "Agents that ask can start free ones is a switch of /settings/safety (`Ontic.Safety.AskFirst`), on until the owner turns it off. While it is off, a worker or a thread that a session in Ask me starts asks too, whatever its template or its PM says. Ask is saved on the worker's row or the thread before it starts, also when the worker waits in the queue, for a ticket, a brief and a member of a swarm. An agent in Ask me then gets a refusal when it sets Run free with `agents.create` or `agents.update`. A start on a linked machine carries `ask`. It goes only to a machine that has the step `:ask_first` (`Ontic.Fleet.Protocol.has?/2`), which a machine that only connects here says with its stream (ontic.platform.open_line). On any other nothing starts, and the agent reads why. A start of a swarm's member and members added later carry it too, and each machine on the way passes it on. The machine that gets `ask` always keeps it, whatever its own switch says. It counts `run_free` of a linked start only while its own switch is on."
- id: ontic.workers.session_names_run
  priority: must
  statement: "`workers.stop`, `workers.message`, `workers.read` and `workers.status` take a worker's session id in place of its ticket. The id is looked up on the machine the call goes to, never turned into a ticket before it leaves, since another machine can run the same ticket. A session here is a worker here, and a session that a linked machine's snapshot lists is one there, with no `instance` named. A stop or a message with the session of an earlier run, one from before the ticket's last start, does nothing and says so. The run's first session and every one that resumed it name the same run. A session the caller's key does not see answers as an unknown one, with the id and no ticket. A machine whose Ontic is too old to look up a session (`Ontic.Fleet.Protocol.too_old?/1`) is asked nothing, and the caller reads that it needs an update. A stop by session waits for a machine that does not answer (ontic.workers.kept_stop) only when that run came from a start of the caller."
- id: ontic.workers.linked_run_free
  priority: must
  statement: "`workers.start` on a linked machine says with `run_free` that the calling session runs free. That machine keeps it with who started the worker, so the worker starts as ontic.workers.follows_run_free says, until somebody else starts the same ticket. A later change of the calling session does not reach it. A start that does not say so, such as one from a session in Ask me, leaves the Worker template's permission of the machine it runs on, unless it says `ask` (ontic.workers.keeps_ask)."
- id: ontic.workers.crash_words
  priority: must
  statement: "When the program of a worker ends by itself or answers no more, its starter reads that the worker crashed and the last line it wrote to stderr, cut to 200 characters, when there is one (`Ontic.Workers.last_error/1`). When the program refuses the session outside a turn, its reason counts as that last line, screened for secrets like the rest. For a worker on a linked machine the snapshot carries `crashed` and `last_error` beside the state `ended`, and the line is left out when that machine may not write here."
- id: ontic.workers.stopped_answering
  priority: must
  statement: "When Ontic stopped a worker's last turn as hung and its session goes on, the idle notice says that the worker stopped answering and that Ontic stopped its turn, with its last action, cut to 200 characters, when there is one. It takes the place of the notice that the turn finished, so a turn still gets one. `workers.status` and the snapshot carry `stopped_answering` beside the state `idle` until a later turn. A starter on a linked machine reads the same, without the action when that machine may not write here, and an older release there reads as idle."
- id: ontic.workers.no_answer
  priority: must
  statement: "When a worker's last turn ended with no text and no tool call (ontic.runtime.session.req.silent_turn), the idle notice says that the worker ended its turn without an answer and that Ontic does not know why, in place of the notice that the turn finished. `workers.status` and the snapshot carry `no_answer` beside the state `idle` until a later turn. A starter on a linked machine reads the same, and an older release there reads as idle."
- id: ontic.workers.remote_callers
  priority: must
  statement: "A personal worker refuses remote messages without a personal key and a message approval ID. The peer and approval ID identify one inbox message even if the request arrives twice. An agent on a personal project waits for the owner before sending text to a remote worker, including when its own work profile matches the remote key. An agent on another of the owner's machines starts, reads, stops and messages this machine's workers through `/peer/v1/agent/workers/start`, `/status`, `/read`, `/stop` and `/message` on the agent endpoint, behind `OnticWeb.Peer.PeerAuth` with only the agent_work and agent_personal keys, so the operator key gets 403. Its domain is the key's class, never a field of the request. Each write runs through `Ontic.Workers` as a `:remote_agent` actor (ontic.ledger.remote_agent_actor): the row keeps peer, agent, session id and domain in `started_by_remote` or `stopped_by_remote`, while `started_by_agent_id`, `started_by_session_id`, `stopped_by_agent_id` and the worker session's `parent_session_id` stay nil. Start takes a ticket_ref or a brief (`mode` prompt with prompt, repo, project, title and name) as `workers.start` does, and a work key reads no personal board or repo. An idle worker that still waits for something it started (ontic.helpers.final_answer) reads as running in this status and in the snapshot, since the caller takes idle as its end. A work key's status lists work workers only, over a link for one domain also those of a project shared with it (ontic.access.req.shared_project), which it reads and stops only when the project is shared as a whole, and its read, stop or message to a worker outside that list answers \"<ref> has no worker.\" A message whose worker is in the other domain than the key's answers 409 with that domain and delivers nothing. A delivered message reaches the worker as a message from that agent, under the header \"[Ontic: <agent> on <peer>, session <peer>/<session id>, sent this with workers.message. Not from the owner.]\", so the worker can answer it, and the worker's session keeps running."
- id: ontic.workers.pushed_work
  priority: must
  statement: "Code travels between machines as a pushed branch. `workers.start` takes `from`, a name in `Ontic.Worktrees.valid_branch?/1` that the worker's own new branch begins at (ontic.worktrees.start_branch). The `workers` row keeps it (`from_branch`) for a queued start and a Retry. A linked machine gets it only when it takes starts from here (`Ontic.Fleet.Remote.takes_starts?/1`). An older one, or one not heard from yet, is sent nothing, and the caller reads why. The first message names the base asked for and how many commits the worker's branch is behind its own on origin. A notice of a finished turn or an ended session names the branch, the commit, whether a branch on origin has it and how many files are not committed (`Ontic.Worktrees.Status.work_in/1`), and `workers.status` with a `ticket_ref` says the same with at most 20 of the files. This asks no remote. When git does not answer, nothing is said of it. The notice of a worker on a linked machine names `workers.status` for it."
- id: ontic.workers.start_once
  priority: must
  statement: "A start on a linked machine runs once. The machine that asks makes a start id, writes it on its `remote_worker_watches` row (`Ontic.Fleet.RemoteNotify.open/4`) and then sends it as `start_id`. The machine that gets it keeps it on the `workers` row: `start_ids` holds the start that began the current run and those that found it running, `past_start_ids` those of the ticket's earlier runs. A known id answers with its worker, whether it waits, runs, was stopped or has ended, before anything reads the board, and starts nothing. It is read again under the workers lock, so two at once make one worker. A new id on an ended ticket is a new run, and a Retry goes on with the ids it had. The answer names the id and whether that run is current or replaced by a later one. `GET /peer/v1/agent/workers/status` with `start_id` says the same, or unknown, and 409 with the domain when the key does not see the worker. When no answer comes, Ontic starts nothing in its place, tells the agent that the work may have started, and the same call from the same session sends the same id again, also after the first call was cut off or the sweep heard from the machine first, until a call gets the answer or an hour after the row stopped waiting. Two equal calls at one time are two starts. The two-minute sweep asks by the id until the machine answers. The agent then hears once which worker runs, that a later start took its place, or, when the machine does not know the id five minutes after the start, that it never came. The row is a memory and blocks no start here. A machine whose Ontic is too old (`Ontic.Fleet.Protocol.too_old?/1`) knows no start ids. It is sent none, and its workers are followed by their ref. One that this machine has not heard from yet, as right after a restart, is sent the id and the agent is promised nothing. When it turns out to be older, the agent hears once that it cannot say."
- id: ontic.workers.next_round
  priority: must
  statement: "When a worker on a linked machine asks the owner something, its snapshot reads `waiting`, and a starter with `notify` hears once for that turn that only the owner can answer. A worker started on a linked machine with `notify` is followed after its round is over. The starter's `remote_worker_watches` row then reads `notified` and counts as nothing that runs, so nothing on a page changes. When the worker's start id shows up again as running, or its starter's `workers.message` reached it, the row is `active` again and the end of that round is told too. The snapshot and the status of a worker that a linked machine started carry `turn`, the number of the last turn its session ended. The row keeps the session and turn it told (`told`), so each is told once, also when no snapshot showed the round running, and an idle session that is closed is no news. A machine that names no turn is followed by the change from running to idle. A row ends for good when the worker is stopped or a later start took its place, and its own starter's stop tells it nothing. A row whose last change is 14 days old is no longer looked at until its starter writes to the worker again. A repeated start is still found by its row for an hour after the first round, never because of a later one. A worker known only by its ref, on a release without start ids, is told once, and a start without `notify` never hears of a round."
- id: ontic.workers.kept_stop
  priority: must
  statement: "When a linked machine does not answer `workers.stop`, the stop of a worker that the calling chat started there waits on its row (`stop_asked_at`) and the answer says so. The next snapshot from that machine, or the two-minute sweep, asks by the start id and sends the stop only to that start's own run. The chat hears once that the machine took it, refused it, runs a later start or has no such worker. A stop with no answer again keeps waiting. Starting the same ticket there again from the same chat takes the stop back, also while that machine answers the question. A removed link says that the stop never arrived. A stop whose worker has no start id is not kept and answers the error."
- id: ontic.workers.work_profile_default
  priority: must
  statement: "A worker whose ticket, brief or retry is in the work domain (its project's domain, else its board's or repo's) and whose call names no profile runs on this host's work runtime, `Domains.default_runtime(:work)`, so it answers work PMs without crossing domains. The worker's row keeps that harness and profile, so a queued start and Retry run on it too. The Worker template's profile stays when it is already an enabled work profile, when the call names a harness other than that runtime's, and when this host has no work profile installed. A personal ticket keeps the template's profile."
- id: ontic.workers.configured_boards_only
  priority: must
  statement: "`workers.start` resolves a ticket's board and repo only from the configured board list visible to the calling profile. A bare ticket must belong to one visible board. A caller may specify the configured board path with or without a trailing slash. Validate the runtime and domain before recording a board identity or worker handle. Prefer the caller’s working folder among linked checkouts of one board. A complete current index can supply an active hit and rule out missing tickets on other boards. Ask bw show on every unresolved board and across the whole list when no index has a hit. An unreadable, symlinked or non-regular ref entry (packed-refs, refs/heads/beadwork, or intermediate refs/refs/heads components) or malformed packed entry on a visible board stops discovery before any ticket command; only genuine absence counts as missing. A loose branch takes precedence over a valid packed entry but never masks a symlink, non-regular file or malformed packed entry. A valid loose branch remains usable when a regular packed file exceeds the catalog read limit. An explicit path limits discovery to that board. A board read failure stops lookup before registry fallback even when there are no hits. Only an explicit missing-ticket response counts as absence. Read registry paths from the host's .bw file and infer prefixes from each board's beadwork config. Registry hints outside the profile's scope are discarded before probing disk or reporting board names. Skip registry paths under Documents so this lookup cannot stall on macOS folder access. A ticket found on no configured board returns an error naming the ticket and creates no worktree, no queue entry and no `sessions` row, and Ontic runs no bw command against a board outside the list. When bw's registry places the ticket on a board, the refusal opens the Add this board pending item `ontic.tools.bw_configured_boards` describes, and once the owner adds the board the same `workers.start` runs. A qualified worker keeps up to 26 bytes of its ticket id plus a hyphen and the full UUID."
- id: ontic.workers.linked_board_repo
  priority: must
  statement: "A board can live in a repo that holds no code. When no project works in the board's own repo and the owner linked the board to a project (ontic.web.project.req.board_links), a worker on one of its tickets gets its worktree from that project's repo, at its default branch, and belongs to that project. Only links of the board's own domain count, and those of archived projects do not. With links to several projects in different repos, the project of the calling thread decides. When it is none of them, nothing starts, and the answer names each project with its repo. A board whose repo is a project's own stays with that repo, also when another project shows it. A :repo or :project that the config names for the board comes first. Retry keeps the repo that has the worker's worktree."
  stability: evolving
- id: ontic.workers.one_worker_per_ticket
  priority: must
  statement: "A ticket has at most one live or queued worker. `workers.start` for a ticket that already has one, from the PM or from the setup object, answers with that worker's state and creates no worktree, no queue entry and no `sessions` row, and starts no process, whatever harness or profile the call names."
- id: ontic.workers.worktree_made_by_wt_or_git
  priority: must
  statement: "Worktree commands pass the same PATH to executable lookup and to the child, appending the same tool directories as harness launches to the service PATH. An explicit worktree PATH overrides that default. Both paths exclude the running release’s bin and erts bin directories. Setup, cleanup and git commands start with a cleared environment that keeps HOME, locale, user, temporary directory, lane and git settings and excludes release, Erlang and Mix settings. When `wt` is on that PATH, `Ontic.Worktrees` runs `wt new <ticket_ref> --json` (ontic.worktrees.start_branch) in the repo's primary checkout and uses the path in the one worktree it prints. Without `wt`, or when `wt new` fails and git has no worktree for the branch, it fetches origin, for 10 seconds at most, and runs `git worktree add --no-track -b <ticket_ref> <root>/<repo>-<ticket_ref> <base>`, where base is the remote's default branch (HEAD without a remote) and root is the board's configured worktree root, by default the primary checkout's parent directory. When the worker's row names a worktree whose folder is gone, `wt undo <path>` first brings back the one put away from there, on whatever branch it was on, and the worker's first message names the branch it is on. When a worktree for the ticket's branch is already registered, it reuses that path and runs no command. A branch name outside `Ontic.Worktrees.valid_branch?/1` is refused before any command runs, git's folder writes each `/` of the branch as `-`, and a branch that already exists with no worktree is checked out with `git worktree add <path> <branch>` (ontic.worktrees.branch_names, ontic.worktrees.existing_branch). One setup per repo and branch runs at a time, so a second start waits for the first and reuses what it made, and a command past its timeout is stopped with its process group."
- id: ontic.workers.setup_never_blocks
  priority: must
  statement: "Only a worktree that git did not make stops a start. Nothing in `Ontic.Worktrees` deletes a worktree or a branch because its setup failed. When `wt` names a `problem`, or a command fails or runs past its timeout after git registered the worktree, the worker starts in it: its row keeps the problem in `setup_log`, bounded at 4 KiB and screened for secrets, and the start's answer, its first message and the starter's notice each say \"Setting it up reported a problem: <problem>\". When there is no worktree, `workers.start` answers \"Ontic could not make the worktree.\" and the last line the command printed past git's `hint:` lines, the log names the command and its exit status, and it writes no `sessions` row."
- id: ontic.workers.domain_rule_before_side_effects
  priority: must
  statement: "`workers.start` called by an agent asks `Domains.Crossing.login/3` about the ticket's project and the profile it names before it creates a worktree, queues or launches; the owner's own starts take any enabled login. A local work session can start ticket and brief workers on its own personal project. Status includes that project alongside work workers. Other personal projects remain private. When a personal project would run on a work login the owner did not pick, the call answers the caution of ontic.domains.req.crossing_caution and creates no worktree, no branch, no queue entry, no `sessions` row and no `mcp_tokens` row, even when the cap is full. The launch itself still goes through `Runtime.start_session/2`, which checks the rule again."
- id: ontic.workers.admission
  priority: must
  statement: "A start from a linked machine that nobody sent here by name carries `place`: auto when it moved by itself, spread when it was sent out on purpose (ontic.decision.where_work_starts), host when this machine is the Host saved for workers there (ontic.workers.host). `Ontic.Workers.Admission` answers it with one word in `admission` and a sentence, before any worktree, brief or row is made. Accepted means that its `starting` row, written under the ontic_workers lock, holds the place; setup goes on after the answer. Existing means that this start id or a worker on the same ticket is here, also when this machine would refuse a new start now. Busy means that it would wait: no free place, a queue, an update that waits to restart, two workers still being set up, a disk of Ontic, its database or its worktrees that is almost full (`Ontic.Ops.DiskWatch.low/0`, ontic.platform.low_disk), or, unless `work` is light, too little free CPU, memory or disk for worktrees as Ontic.Ops.Capacity reads them. A reading that is unknown never makes a machine busy. Ineligible names the reason, such as no checkout, a harness that is off or not installed, a login that is signed out, another domain, or project rules the two machines cannot confirm. Such a start never queues here. A start with no `place`, which names this machine, queues as ever and has no `admission`. The peers.json entry says what a machine may do: may_start_here (missing, it is what may_call_here is) covers workers and threads its agents start here, and spillover_here (default false) lets work come by itself, which needs both. A start with `place` host needs may_start_here alone. The owner's own start from a linked machine carries `place` too when they picked Auto there, and needs both as well; one that names this machine needs neither. A `place` this release does not know is refused. For every start on this machine, at most two worktrees are set up at once; the next waits its turn, a stop ends that wait, and after ten minutes it goes on anyway."
- id: ontic.workers.host
  priority: must
  statement: "The Host saved for the Worker template (`agent_versions.default_instance`) is the linked machine that is asked first for a worker when nobody named a machine (`Ontic.Workers.Host`), also while this machine has room. `workers.start` without `instance` asks it before `Ontic.Fleet.Scheduler`, with `place` host. That needs may_start_here there and not spillover_here, since the owner chose that machine. The worker runs there on that machine's Worker template unless the call names a login, model or effort. What `Scheduler.stays/1` names stays on this machine. A Host that is not linked, switched off, out of reach, does not share the domain or runs an Ontic that is too old (`Ontic.Fleet.Protocol.too_old?/1`) is not asked. It is asked also for a ticket or a repo that this machine does not have, and for a ticket whose branch here has nothing that was never pushed. One that is asked and is busy or has no checkout of the repo does not take the work. Then it starts as without a Host, and the answer names the Host and says why. No answer ends it, and the same call goes there again under the same start id. In the New worker sheet the Host is the machine picked at first, with the ticket and the logins of this machine as for Auto, and the toast says why a worker started here instead. A machine that the owner or an agent names wins, this one too. A ticket that only the Host has makes the sheet name it. A start that another machine sent, a retry and a worker that a swarm starts stay where they are. The page of the Worker template says under the pick (#agent-host-says) what it does, or why workers start here for now."
- id: ontic.workers.scheduler
  priority: must
  statement: "`Ontic.Fleet.Scheduler.choose/3` is one pure function that answers which machines to ask for a start, in their order and each with its reason (ontic.decision.where_work_starts). This machine is always in the list, so work that nobody takes starts here. A start that names no machine (auto) leaves only while this machine has no free place or had under 15 percent free CPU in each of the last two minutes, which share no time. Heavy work then goes only to a machine with a free place, enough memory and disk and at least twice the effective capacity. Light work needs a free place. A start sent out on purpose (spread) does not wait for a full machine. A value that is unknown never makes this machine full and never makes a linked one look better. A start stays when this machine was named, when it came from another machine, when it carries an approval given here, when its worker waits or runs here, when its branch is in this machine's checkout with commits that origin does not have as far as the last fetch or push from here knows (`Ontic.Worktrees.unpushed?/2`), when the branch it begins at (`from`) is not known to be on origin, or when it crosses domains. A ticket, a repo or a project that this machine does not have keeps no start here, since another machine may have it. One that two boards here hold, one whose board the call names by its path and one that only the other domain has here stay, and the start here says why. `Ontic.Fleet.Scheduler.Picks` takes the choices one after another and counts each for two minutes, so several starts in one second spread. A pick moves with the machine that is asked, holds a place only until that machine's own count shows it, and ends at once when the start runs nowhere. It logs each choice with its numbers. With no linked machine nothing is asked or counted, and when the process is down work stays here. `workers.start` asks it when the call names no machine and a linked one is online that answers a `place` (`Ontic.Workers.Machines`), and for a start with `from` also begins at a named branch. A machine that says busy or ineligible leaves no row, and the next one is asked. When no answer comes nothing else is asked, and the same call again goes to that machine under the same start id, whatever the choice would be now (`RemoteNotify.sent?/3`). The answer of a start that left says where and why. One that stayed after others were asked names each of them with its reason, also when the start here fails, so who starts it can name a machine that takes no work by itself. A machine takes such a start only with spillover_here, which is off by default."
- id: ontic.workers.cap_queues_extra
  priority: must
  statement: "The workspace worker limit defaults to 8 live sessions. Config overrides it. Increasing the limit starts queued workers oldest first. New arrivals wait behind them. A `workers.start` that would exceed it creates a queued worker and no worktree and no session, and answers with status queued, its position in the queue and the sentence \"All 8 worker slots are busy, so it starts when one frees up.\" with the cap's number. When a worker session ends for any reason and a worker is queued, the oldest queued worker gets its worktree and starts through `Runtime.start_session/2`. Queued workers are rows, so an app restart keeps them queued in the same order. While Ontic waits to restart for an update, the queue waits, and a start the update overtakes goes back in line instead of failing. The ReliabilitySweep starts queued workers when no freed place did. A worker whose session opened before the restart but never stored its first message waits again and starts with its brief. Promotion and Start now anyway preserve the original starter's mark, including a neutral tile for an owner start (ontic.web.shell.req.worker_pick). A queued worker's object on /workers offers Start now anyway: one tap by the owner gives that worker its worktree and starts it through `Runtime.start_session/2` at once, above the cap, and the other queued workers keep their order. If the worker session process is killed before reporting its end, the worker loses its last action, its session is marked ended, and its slot goes to the queue."
- id: ontic.workers.status_from_records
  priority: must
  statement: "`workers.status(ticket_ref?, limit?)` without arguments answers, here and for a linked machine, every worker that has not ended in full, newest first, then the number of the others that the caller may see with one line for each of the newest ten (`Ontic.Workers.overview/2`), and how to get the rest. With a limit from 1 to 500 it lists that many of the newest workers in full, ended ones too. It breaks ties on insertion time by sorting ticket references in descending order before applying the limit. A ticket reference selects just that worker. A live worker also says when its session and its turn started, the minutes since anything came from it, the call it is in, what it runs in the background and the last 200 characters it wrote, screened for secrets before the cut (`Ontic.Workers.Signs`). A work caller gets no output of a personal session. The answer never says that a worker is stuck: the reader judges that. Each result includes ticket, project, state (queued, starting, running, waiting on you, idle or ended with its end reason), harness, model, profile, track stage, last action, each open hold ref with the minutes it has waited, the PR number once the track has seen one, and any own cleanup. It reads Ontic's records and local session state only. Two calls over unchanged state with the same `now` return equal answers, and a call starts no session, runs no gh or harness command and writes no row."
- id: ontic.workers.stop
  priority: must
  statement: "`workers.stop(ticket_ref)` on a live worker ends its session: the status is ended, the `{:worker, ticket_ref}` key is free and its harness process is gone. Its worktree and branch stay as they were. The stop commits through `Ontic.Ledger.transact/3` with the caller as actor, and the worker's object reads \"Stopped by <name> at <HH:MM>\" (its time through Ontic.Stamp.at/2, so another day reads \"on Thu at 10:14\"), with \"you\" as the name when the owner stopped it from the Stop button. Stop from the page shows a toast with no Undo. A work caller cannot stop a personal worker by its bare or qualified handle. On a queued worker, stop removes it from the queue and starts nothing. On a worker whose session already ended (finished, crashed, hung, restarted, quota or login), stop marks it stopped by the caller, cancels its watches, leaves its session row, worktree and branch as they were, and answers dismissed, so `Ontic.Agents.Presence.of_worker/3` reads it off: it leaves the rail, status.threads and Activity, its open thread's header reads Off, and /workers lists it as Stopped. A worker whose session ended stuck before its PR merged reads off the same way, with nothing to dismiss (ontic.workers.broke_after_merge). A hold still waiting on the owner keeps its row. Stopping it again changes nothing. A stuck worker's object, one that never started, its quota object, its Row actions, its rail row's menu and its Peek offer Dismiss (`Ontic.Workers.dismiss/2`), which marks only an ended worker: on one that runs or is queued again it changes nothing and says so. Every stop and dismissal reads the worker again under the workers lock. A session that later runs on the worker, as one a message resumes, clears a stop made before it began (`Ontic.Workers.resumed/1`), so a new crash shows again, and never one made after. A dismissal also takes the row of a worker the owner pinned away, here and on linked machines, and the row is pinned again when the worker runs again (ontic.web.shell.req.thread_pins). A worker that never started returns an error to a stop and changes nothing. Dismiss marks it stopped, here and from a linked machine, so /workers lists it as Stopped, and it starts again only with a new start. A linked machine on a release that refuses this offers no Dismiss on it. A stop or start whose secret screen is cut short twice changes no worker, starts nothing and returns an error saying to try again."
- id: ontic.workers.message
  priority: must
  statement: "`workers.message(ticket_ref, text)` on a live worker adds one row to its session inbox and answers delivered when no turn runs, so the text starts the next turn at once, or queued when a turn runs, so the worker reads it at its next step where its harness can (ontic.runtime.session.req.next_step), otherwise when that turn ends. For a worker that waits in the queue or is being set up it answers waits, and the text waits for it (ontic.workers.mail). On an ended worker it returns \"<ticket_ref> is not running.\" and adds no inbox row. An agent's message reaches a worker in either domain (ontic.domains.req.cross_domain_notice). The inbox writes it as peer, from the calling session through workers.message. The worker kickoff comes from Ontic."
- id: ontic.workers.team
  priority: must
  statement: "The first message of a worker that an agent started names the starter and the workers of the same starter that wait or run now, each by a name that takes messages from the worker's machine, and says to write only when it needs something, with no thanks and no status notes. `Ontic.Workers.Team` builds the one list from `started_by_session_id`, or `started_by_remote` for a starter on a linked machine, and from the starts followed on linked machines. A worker of the other domain is left out, so is one whose domain this machine does not know, and a work worker does not read the name of a personal starter. A start on a linked machine carries the names of the starter's workers on its own machine and of that domain, at most 20 (`team`). The receiver keeps only names of that machine shaped like a ref. An older release ignores them. A worker the owner started reads nothing of a team. A member of a running swarm reads of its swarm instead (ontic.swarms.members)."
- id: ontic.workers.mail
  priority: must
  statement: "A message to a worker that waits in the queue or is being set up waits for its ref in `worker_messages`, also when an earlier run of the ticket has a session, which it never wakes. The sender reads delivery waits. After the first message the worker gets them once each and in the order they came. A message that would wake an ended worker while every worker place is taken waits the same way, and the queue goes before it. A freed place, the end of a start and the two-minute sweep hand them over. A worker that is stopped or cannot start, or a day, ends the wait, and a sender on this machine hears that nobody read it. So does one whose message waited in the session of a worker that ended for good before it read it. A linked machine that sends the same id again is answered duplicate."
- id: ontic.workers.stop_holds
  priority: must
  statement: "A message from another agent does not start a stopped worker again. It answers \"<ref> was stopped, so your message does not start it again.\" and whom to ask. The chat that started it, also from a linked machine, and the lead of its project still wake it, and so does the owner. A stop kept for a linked machine that does not answer (ontic.workers.kept_stop) also ends the messages which that chat still had waiting for the worker."
- id: ontic.workers.track_from_own_events
  priority: must
  statement: "Quoted searches cannot open or merge a PR. The parser takes the number and repository from a single GitHub result URL. A worker's track has five stops, Started, Working, Checks, PR open and Merged, and advances on its own session's normalized events: Started at launch, Working at its first turn's start (its `turn_started`, or its session's status turning running, which the session broadcasts at every turn's start whatever the harness emits), Checks at a `tool_started` whose command runs `mix precommit`, `make gates` or `mix test`, PR open when a `gh pr create` call reaches `tool_updated` completed, also one late in a long command, which is read whole, and Merged when a `gh pr merge` call without `--auto` reaches completed on the worker's own PR, the one its `gh pr create` recorded. The command has to name that PR by number or URL. Merging any other PR, or any PR while the worker has none, changes nothing on the worker, and a command that names none leaves the merge to the PR watch. A pull request the worker opens in a repo that is not its own (no repo Ontic knows for the worker has that name) gets its watch and changes nothing on the worker. The one other move is Merged when the worker's PR watch reads its own PR merged on GitHub (ontic.workers.pr_watch), which no event of its own shows when the owner merges there. Checks always means a local run; GitHub's CI state shows only on the card's PR chip and never moves the track. A failed call moves nothing. The track moves back only when the worker opens its next PR after one that merged, which starts at PR open with no merge time, and a new start on a ticket whose PR merged starts clean. Another session's events never move it."
- id: ontic.workers.no_github_poller
  priority: must
  statement: "The PR watcher uses configured work owners, falling back to host defaults when the setting is absent. Public builds have no implicit work owners. Only the PR watcher polls GitHub for worker status (ontic.decision.pr_watcher): `Ontic.PrWatcher.GitHub` sends one GraphQL request per GitHub account per poll for all that account's active PR watches, with the token `gh auth token --user <account>` gives (`Ontic.PrWatcher.Token.Gh` stops the lookup after three seconds), and no other module polls GitHub for worker status. Only the configured GitHub Issues bridge polls the repository issues endpoint with a validated owner, repository and optional numeric issue number. It never changes worker status or runs gh. A worker with no active PR watch keeps its track where it is however much time passes. Scribe reads evidence on a confirmed repository when a worker records a PR or the owner requests a review. These reads never poll or change worker status. In test the token source is a stub that runs no command, and every request goes to a `Req.Test` stub."
- id: ontic.workers.pr_watch
  priority: must
  statement: "When a worker's `gh pr create` completes with a PR URL, Ontic watches that PR for the worker (a `pr_watches` row, unaudited, with no session column) if the worker owns that repo (or has no local repo recorded) and a GitHub account is configured for the repo's domain, read from its owner as `Ontic.Repos.Domain` does; otherwise it watches nothing and the track still reads PR open. When the output lost the URL, as when `tail` cut it, GitHub is asked once for the open PR of the branch as in ontic.workers.pr_watch_opened, in the worker's own worktree when the command does not say its folder, and exactly one gives the worker its number and its watch. Automatic worker watches need no calling session. Session requests lock the live session and open chat thread before insertion or renewal. Worker authorization uses only owned project/checkout repos (`worker_own_repos`), never historical watches; manual UI registration (`watch_for_target/5`) enforces the same ownership and domain rules while preserving automatic worker registration. `Ontic.Jobs.PrWatchPoll`, one self-scheduling job per account on the `pr_watcher` queue serialized per account via advisory lock (`ensure_poll_scheduled/3`), locks and rechecks expiry/gone watches before polling, deduplicates active watches by `{repo_slug, pr_number}`, polls each account's active unique PRs in batches of up to 50 every 60 seconds with per-watch exception isolation, writes an error on a watch whose check got no answer only from the third such check in a row (`failed_checks`, set back by an answer) but a refused login, a login without a token or a repo it may not read at once, while surfacing unexpected job-level failures to Oban retry and telemetry instead of swallowing them as `:ok`, records per-account GraphQL rate-limit telemetry in the supervised ETS store `Ontic.PrWatcher.RateLimit`, broadcasts `{:pr_watch_polled, account, now}` on completion, and stops when no active watch is left. Manual `Check now` (`PrWatcher.check_now_watch/2`, `PrWatcher.check_now_all/2`) atomically reschedules the waiting Oban poll job to `now` rather than running the poller directly and reports only confirmed schedules. A watch wakes its target using durable per-watch delivery reservation (`pending_delivery`): lock active watch `FOR UPDATE`, reject stale snapshots (`now < last_succeeded_at`), reconcile prior reservations across session replacement, reserve `event_n`/`message_id`/`event_key`, deliver outside the transaction via `Ontic.Watches.Deliver.to_target/5` with `before_dispatch` revalidation of status, expiry, target, token, and current `wake_on` (starting fresh chat/thread sessions when none exists while preserving the worker restriction), and finalize only the matching token. Omitting `wake_on` uses the 5 defaults (`checks_failed`, `checks_passed`, `changes_requested`, `approved`, `merge_conflict`); explicit `[]` disables all 5 configurable transitions while threads/agents still receive merge/close notices and a worker receives one for a PR that is not its own (`PrWatcher.own_pr?/2`), whatever `wake_on` says. The end of its own PR wakes no worker. `Ontic.PrWatcher.News` compares each answer with what the watch told before (`told`), so a state that comes back is no news. Passing checks wake once per commit, when no check on it runs any more, and again after a failure was told. A check that is not required and still runs holds the wake back for at most 5 minutes after the required ones passed; then it says how many still run, and their end is no news. It also counts those that failed. Checks known as advisory (codecov) never count here. When the PR can't merge (merge state neither clean, unstable nor has_hooks) or GitHub has not said, the next look has to find nothing running too, and when it can merge, one more wake says so. A commit that an older release saw green and did not tell stays untold. Of one workflow, event and check name only the newest run counts, for wakes, `checks_state` and the details alike; a cancelled check counts for nothing once its workflow and event has a newer run, and one without a workflow run stands for itself. A failure wakes on a new commit, after passing checks were told, or when another check or another run of a check fails, never for the same failed run again. A review by somebody who can write to the repo, or whom GitHub names as its owner, a member or a collaborator, that approves or requests changes wakes once per review, whatever GitHub's review decision says, and never again when a push or a dismissal hides it and it comes back; one that stood when a watch from before this rule is read wakes nobody. Where GitHub gives no review decision, `review_state` is what the newest review of each of these people says, changes requested before approved, so the Pull requests page, the worker card and `pr.status` say what the agent heard; a dismissed review counts for nothing, and GitHub's decision stands where there is one. A merge conflict wakes once per commit, also while GitHub works out `mergeable` again. News that the target's session refuses stays untold while the PR is open: each poll tries again, and the error stands on Home until it is told or the watch ends. A watch from before starts from its stored state. Structured UI and completeness details (`checks_total`, `checks_shown`, `checks_truncated`, `checks_capped`, `check_basis`, `review_threads_total`, `review_threads_truncated`) are hashed separately in `details_hash` so live check progress and error recovery update `details`, `last_succeeded_at` and broadcast `{:pr_watch, target}` without waking agents, bumping `events`, or moving `state_changed_at`. Advisory-only check failures never fall back to a failing rollup, and truncated contexts with an unknown rollup never infer `:success`. Wake text (carrying `-R <repo_slug>` on suggested `gh` commands, safe PR state enums, sanitized failing check names with validated `https://github.com/` run URLs, and validated reviewer logins), `pr.status`, and `last_event_summary` never expose a PR title, head branch, body, or comment, and stored check URLs are stripped unless they start with `https://github.com/`. A merged PR commits `status: :merged` and `merge_reconcile_pending: true` atomically once its thread or agent heard the news (a wake that fails for a passing reason leaves the PR watched, so the next poll tells it again), moves its worker to Merged only when its repository matches the worker's own repository (and settles a worktree thread only when `worktree_state == :ready`, its repo matches the project repo, and `head_ref` matches `worktree_branch` when present), and recovers pending reconciliations in `reconcile_boot/1` and `ReliabilitySweep`; a closed PR commits `:closed`. Only PR-level `NOT_FOUND` (path length <= 2) pauses a watch and PR-level `FORBIDDEN` or 401/SSO errors it; field-level GraphQL errors, rate limits, and 5xx leave every watch active. When a worker is stopped at PR open, the next poll within five minutes reads its own PR once more, moves the worker to Merged if it merged, wakes nobody and plans no further poll. A watch stops after 30 days, when its target stops or is archived, when its PR merges or closes, or with `Ontic.Watches.cancel_for_target/2`. Each change broadcasts `{:pr_watch, target}`. A worker card with a watched PR shows one quiet lamp under its track for the PR's most urgent state (\"Merge conflict\" or \"Checks failing\" in stuck, \"Changes requested\" in turn, \"Checks passing\" in live, \"Checks running\" quiet), and none once the watched PR merged; its More details name the PR, read whether Ontic watches it and offer Watch PR or Stop watching PR. PR tracking queues one pending Scribe review per confirmed project, repository and PR number without creating graph links, whether or not a watch was made. `checks_count` counts each time Ontic asked GitHub about the watch, answered or not, since the watch was made or since `checks_since` where it is older than the count."
- id: ontic.workers.pr_watch_opened
  priority: must
  statement: "A chat, a project thread or a helper that opens a pull request gets a PR watch on it by itself, with the default `wake_on`. `Ontic.Runtime.Session` hands each completed call of its harness to `Ontic.PrWatcher.Opened`, which reads the whole command and output of a shell call, the ones a REPL script ran among them, since Claude reports each as a call of its own. It counts only when the command itself runs `gh pr create` (not in quotes, a heredoc or another command's words, but a `bash -c` script counts) and the output names the pull request, on a line of its own or as the only one. When the output names none, as when `tail` cut it, one request asks GitHub for the open pull requests of the branch, with no retry, and exactly one gets the watch. The repo comes from `--repo` and the branch from `--head`, else from the folder the command itself went to with `cd`. Of several remotes there it is the one `gh repo set-default` chose, else upstream, github, origin or the first, as gh takes them. One that is not sure, GitHub's word that it already exists, or more addresses than creates make no watch. The watch wakes the thread, else the chat agent, that ran the call, and for a helper the thread or worker at the top of its line of helpers, since a helper ends when it answers. The target's domain has to be the repo's. A pull request that target has or had a watch on stays as it is, so a `wake_on` the agent picked is kept and a watch it stopped does not come back. It runs beside the session: a create that gives no watch leaves one log line with the reason and none of the output, and the turn goes on. A worker's own pull request goes by ontic.workers.pr_watch."
- id: ontic.workers.over_by_owner
  priority: must
  statement: "A worker is over only when somebody stopped or dismissed it or the owner ended its newest session. `Ontic.Workers.over/1` says so, and every place that refuses a watch, a wake or a message asks it. It never reads the stage, `merged_at` or `worktree_removed_at`: a merge is a milestone of one PR, so a worker that merged its own PR or put its worktree away sets timers and PR watches, gets their wakes and stays in the lists of live workers. Its merged PR's own watch ends for that PR alone. A stopped worker gets no wake. A linked machine's worker that is merged is told round by round as any other. When a resumed worker's folder is gone and cannot be brought back, its conversation goes on in an empty folder at the same path."
- id: ontic.workers.broke_after_merge
  priority: must
  statement: "A merged worker whose session ended stuck after its merge reads stuck like any other: in the sidebar, status.threads, the context block and on /workers, with Retry and Dismiss. One that ended stuck before its merge, or before December 28, 2026, 14:00 UTC, when a merge still ended a worker, reads merged and leaves the sidebar, so no old row comes back. `Ontic.Workers.Worker.worked_on?/2` compares the two times."
- id: ontic.workers.merged_reads_merged
  priority: must
  statement: "Once a worker's track reaches Merged, its object's state reads \"Merged <time>\" (Ontic.Stamp.stamp/2: \"Merged 07:58\" today, \"Merged Thu 07:58\" this week), its track's label reads Merged, and `workers.status` gives stage merged. Neither the worker's object, its rail row, the /workers stats line nor the `workers.status` answer calls it \"Done\" or \"Finished\"."
- id: ontic.workers.own_cleanup_reported
  priority: must
  statement: "When a worker's `git worktree remove` of its own ticket's worktree or `git branch -d` or `-D` of its own ticket's branch completes, no hold and no hold pending item is opened, the worker record stores when each happened, `workers.status` reports each one, and the object's More details read \"Worktree removed at <HH:MM>\" and \"Branch <ticket_ref> deleted at <HH:MM>\", each time through Ontic.Stamp.at/2. The worker's own `wt rm` of its worktree counts as removed too. A stop and a session's end leave the worktree and the branch as they were. Ontic puts away a worktree nobody has used for 3 days (ontic.worktrees.put_away), which records no cleanup since the worktree comes back when its worker starts again, and it never deletes a branch."
- id: ontic.workers.records_hold_no_text
  priority: must
  statement: "A worker record holds the ticket, project, the requested harness, model and profile, queue order, session ids, track stage, PR number and cleanup times, and for an ad-hoc brief its mode and its repo's domain. No column holds a tool call's input, output or summary, a message's text or a brief's text. The Last action line of a live worker comes from its session's in-memory state."
- id: ontic.workers.page_lists_workers
  priority: must
  statement: "/workers lists one `#worker-<ticket_ref>` object per worker, and with `?project=<slug>` only that project's workers. Stuck workers come first, on whatever machine they are: the turns that ended early, the other machines' stuck ones, then this machine's (a start that failed, a crash, a hang, a restart), newest first. The page draws the newest three of them over all machines, with \"Show N more stuck\" below, so old crashes never push the others off the first screen; that button and the Stuck filter draw all. A worker with an open hold or an unanswered report follows, then running and starting workers, then idle workers, then queued workers, then the finished ones, newest first, and then the other machines' other workers. On the phone, a wrapped title keeps its reference inline after the last word. Each object links to /chat/<ticket_ref>. Status buttons count running, idle, waiting on you, stuck, and merged, stopped or ended workers. Only positive counts and the selected status appear. Each button has aria-pressed and measures at least 44 px high on phones and 32 px on desktop. Counts include only workers in the focused domain. A tap filters local and remote rows by status before the finished page limit applies. A second tap clears the filter. The URL keeps the project, machine and status across Back and reload. With no workers the page reads \"No workers yet.\" and \"<lead> starts workers on bw tickets and briefs. You can start one too.\", where <lead> is the filtered project's lead agent, or \"Each project's PM\" with no filter. The status buttons stay in one row and scroll horizontally when the counts need more room."
- id: ontic.workers.worker_object
  priority: must
  statement: "A worker object shows its state top right as a text lamp (\"Starting\", \"Running for <duration>\", \"Idle\" (\"PR open\" while it has a PR, \"Merged\" once its PR merged), \"Waiting on you for <duration>\" in the turn tone with an open hold, \"Queued, all 4 slots busy\" (\"Queued on <machine>, all 4 slots busy\" with other machines configured, naming this one), \"Merged <time>\" or \"Stopped by <name> at <HH:MM>\"), then one sentence \"<Harness>, <model> on <profile>. Started by <starter> at <HH:MM>.\", the five-stop track, whose four stops with a line after them share its width while Merged takes only its own and ends flush right (or, when `compact: true` in narrow drawers such as Inspector Work, five equal `grid-cols-5` `min-w-0` columns so Merged never overflows and long worker refs truncate cleanly), and a Last action line, each time through Ontic.Stamp and each span through OnticWeb.WorkerComponents.duration/1 (\"12 min\", \"3 h 38 min\", \"17 h\", \"2 days\"). Outside its own thread, a blocked worker card renders its pending holds inline via `OnticWeb.Components.ThreadTrustComponents.inline_hold_strip/1` with Deny, Allow for session when offered, Approve or Allow once, and decision options wired directly on `WorkersLive`, `ProjectLive`, and `ThreadLive` so the owner can unblock a worker without opening its thread. An idle worker has a quiet lamp and keeps its progress step without the live highlight. When its newest turn ended with a step list, its card has one line with that turn's number and how far it got (\"Turn 3 · Stopped at step 3 of 5\", ontic.web.threads.req.kept_plan), which opens the steps. The line goes when the next turn starts, and a last turn with no list has none, also when one before it did. The card of an idle worker on a linked machine says \"Last turn · Stopped at step 3 of 5\", which opens its thread there: the snapshot carries these words (`plan`) and never the steps, and an older Ontic sends none. Idle names no time, since the sentence under it says when the worker started. Running and Waiting count time in the current state: Running from its open turn's start, so a worker woken after an idle spell starts again near zero, and Waiting from its oldest hold. A running worker has a live lamp and presence ring. A worker waiting on the owner never draws in the stuck red: its lamp, its track's next stop and its count on the stats line (waiting on you, apart from stuck) take the turn tone (ontic.web.shell.req.one_orange). In its own thread the card omits the title link and Open thread, and links the PR number when its watch identifies the repository. On /workers a running worker carries Open thread as its primary action, linking to /chat/<ticket_ref>, then Stop; the thread's composer is one tap away there, so no second button opens the same page. The worker's title opens the same thread. An Open ticket button in the action row opens its board's ticket, and a muted line names the ticket's current status and priority, as \"Ticket in progress, P1\", with no lamp, so the worker's own lamp stays the card's only state signal. Show the ticket link and status only when the saved worker key matches the current board identity and the board is visible under the active focus. Ticket updates refresh cards by board and original ticket id even when the worker handle is qualified. The Tickets panel and full ticket page offer Start worker. Once a live worker holds the ticket on that board they offer Open worker thread. While that worker is queued or starting it has no thread yet, so they offer Open worker, linking to its /workers card, with \"Worker queued, all 4 slots busy\" or \"Worker starting\" beside it. A worker whose session crashed, hung or ended in a restart reads \"Turn ended early\" in the stuck tone with a failure line, Retry and Ask Operator, as a linked machine's card does, and counts under stuck, as its mark's ring reads it. A worker on an ad-hoc brief carries a quiet \"Ad-hoc\" tag after its ref, offers no Open ticket, and its More details name its Repo and no Board. When a worker has `setup_degraded` set (such as `\"docker_unavailable\"`), `OnticWeb.WorkerComponents.worker_object/1` renders a visible top-level `#worker-<ref>-setup-degraded` notice outside collapsed More details. On the phone /workers draws a worker as one flat row (ontic.web.shell.req.phone_rows): the sentence, the ticket line, the track, Last action, Open thread, Open ticket, Stop and More details stay on the desk, the row opens the thread, Row actions holds Open thread, Open diff, Open PR, Retry, Copy ticket ref and Stop, and a queued worker keeps Start now anyway."
- id: ontic.workers.turns_ended_early
  priority: must
  statement: "A worker session that ended on quota or login_expired shows its quota object on /workers under the heading \"Turns that ended early\" and not as a running worker. Retry on <profile> starts the worker again on the same ticket and worktree through `Workers.retry/3` and `Runtime.start_session/2`, so the cap applies, and the new session gets the ended session's handoff. A ticket's retry is a `workers.start`; a brief's keeps its mode, repo, project and brief file."
- id: ontic.workers.setup_picker
  priority: must
  statement: "/workers carries `#start-worker`, which opens the worker setup object `#worker-setup`: a ticket ref, then a harness picker listing Claude, Codex, Antigravity and Grok with each one's model and profiles. Every enabled, signed-in profile can be picked, and the default for the ticket's project (`Domains.default_profile/2`) is lit until the owner picks one. No harness option carries an \"asks you for every tool\" label. Opening /workers with start=worker and a ticket and board in the URL opens this setup with the ticket ref filled in and the selected board named when it matches the resolved ticket. An explicit board slug must resolve at lookup and submission. If it expires, setup reports the unavailable board and never tries the ticket elsewhere. Start worker goes through the `workers.start` path with the owner as actor, so the cap and the one-worker rule apply. A Ticket | Ad-hoc brief choice (`<.segmented>`) heads the setup, Ticket lit by default. Ad-hoc brief swaps the ticket field for a Repo picker over the listed repos (the filtered project's repo picked first), a Title and the full Brief; the profile picker then lights the default for that repo's project, or for its domain when no project owns it, and Start worker goes through `Workers.start_brief/3`. The header and safe-area footer stay pinned while the form scrolls. Start stays at least 44 px tall and above the keyboard. The tab keeps the mode, repo, title and full brief per domain and project through dismissal and reload. Clear or a successful start removes the draft."
- id: ontic.workers.nav_place
  priority: must
  statement: "`OnticWeb.Nav.places/0` holds Workers with path /workers and the same count of running and starting workers as the unfiltered Workers page, so / renders `#nav-workers` linking to /workers. On /workers the Workers place carries `aria-current=\"page\"` and the phone tab bar lights Workers. Each live worker has a rail thread row linking to /chat/<ticket_ref>, and /chat/<ticket_ref> has Home as its parent."
- id: ontic.workers.prompt_workers
  priority: must
  statement: "A brief that crosses between work and personal answers a caution first and writes nothing (ontic.domains.req.crossing_caution). `workers.start` takes either `ticket_ref` or `prompt`, a complete ad-hoc brief, and refuses both or neither with an error that starts nothing and writes nothing. A prompt start also takes `repo` (a key or checkout path the repo catalog lists), `project` (a slug, for its repo), `title` and `name`, and with none of repo or project uses the calling agent's project's repo; it never runs in a path the catalog or a project does not name. A start that names both a repo and a project is refused unless the repo is that project's own, by repo key or checkout path. Before the catalog's first scan after a boot it waits for that scan. Before any file, row, worktree or session, it refuses a repo or project the caller's domain cannot see and a login `Domains.agent_refusal/3` refuses an agent for the repo's project, or for the repo's domain when no project owns it. Under the workers lock it picks a fresh ref `adhoc-<slug>-<4hex>`, its slug the first words of the name, the title or the repo that fit in 20 characters, that no worker row or session has held, so an ended brief's worker is never reused. The worker row has mode prompt, no board, the repo, its project or none and its domain. The worker keeps an explicit title. Otherwise it strips markdown stars, hashes and backticks from the first line and shows its first words up to 72 characters, or Ad-hoc worker if empty. House names the worker asynchronously from the screened prompt while the fallback still matches. Its session takes the new title even if naming finished in the queue. An agent's title is screened through `Ontic.Secrets` with the change, and the brief is screened before it is written, a secret stored as [redacted] and the answer saying so. The brief waits in `Ontic.Paths.worker_brief/1`, mode 0600, while the worker is queued, starting or failed, so Start now anyway and Retry find it; a worker's worktree is a branch of its ref beside the repo's checkout, and its kickoff names the brief, the worktree and the branch with the brief's text, after which the file is deleted. Leaving the queue deletes it too. A ticket's kickoff, queue and track are unchanged. Worker prompts and launch descriptions use the configured owner name and ticket label. At launch, refresh the name and label in unedited worker seeds without changing stored versions or replacing custom instructions. Starter prompts omit private machine names."
- id: ontic.workers.live_pm_starts_two
  priority: must
  statement: "Under `make e2e` on homebox, a Triage PM session on Claude, launched by the deployed release and asked to start workers on two tickets of a scratch board, calls `workers.start` twice. Two worker sessions with the PM's session as parent run in worktrees of the scratch repo, and the PM's report pending item names both tickets with the state and track stage `workers.status` gave."
- id: ontic.workers.federated_list
  priority: must
  statement: "/workers lists the workers of the owner's other machines from their last snapshots with no request over the network, every one that goes on or needs the owner and the twenty newest that are over, with Show 20 more for the next: each as #worker-<instance>--<ref>, so the same ref on two machines never makes two equal ids, with its stored mark (the worker's own pick, else the pick its agent carries in the same snapshot, so its card matches its rail row), the ticket's title with the ref after, the machine's <.instance_tag> and its project, its state in words, a running one reading Working as its ring and rail row do (a queued one names that machine's slots, 'Queued on annex, all 4 slots busy'), its five-stop track at its stage, its live Last action in ink, and outside its own thread its title and Open thread both lead to its live thread at /instances/<instance>/chat/<ref>, as this machine's cards do, with Open session beside it when the snapshot names its session, with the actions ontic.workers.remote_operator sends to that machine. A worker that broke says why in place of its state (Crashed, Stopped answering, Quota used up, Login expired, Ended by a restart) and its last error, cut to 200 characters, from `end_reason`, `last_error` and `start_error` in the snapshot, and its sidebar row reads stuck for that reason. One from an older release that sends none of them reads Turn ended early or Ended, as before. A machine out of reach dims its cards and says this is how they last looked. A live worker whose agent has items waiting on the owner reads Waiting on you, as the rail reads it. The stats line counts the workers the page shows: this machine's when the Machine filter includes it, plus the other machines' cards. When a snapshot left workers out to fit, the page reads 'N more workers on <peer> aren't shown here.' with Open <peer>. Its Last action line and its action row read as this machine's cards do: a graphite Last action label, and actions that start at the card's left edge, with no spacer between them on the phone, so the buttons share the row evenly on both machines' cards. With peers configured, a Machine <.segmented> (All, this machine, then every enabled peer), as wide as its options and wrapping when space runs out, narrows the page to one machine and keeps the pick in ?instance=<name>. Under a Work or Personal focus a peer that serves the other domain only shows none of its workers."
- id: ontic.workers.linked_card
  priority: must
  statement: "The card of a worker on a linked machine, on /workers, on its project and in its thread, says and does what a card here does (`OnticWeb.Components.LinkedWorker`). Its row in the snapshot names what it runs on, who started it and when, its stage, its pull request and its ticket's board, so the card has that at once: the line under the title, the five-stop track, the state of a watched pull request, and Open ticket, which opens the ticket on the linked board. `GET /peer/v1/operator/workers/:ticket_ref` answers the rest: the ticket's state and priority, what the worktree setup said, the facts of More details and, once a quota or an expired login ended the worker, the logins it can run on. The page asks for it at once in the worker's thread and for such an ended worker, else when More details opens, and again when the worker moves on. Retry then runs on the login they picked there. More details has Watch PR and Stop watching, which that machine does, and PR details, which opens the watch on /prs. A link with one domain hears of no login, no starter, no board and no hold of the other one, reads only the last folder of a path, and names no login that it does not read. An opened project's worker has none of this. On a machine whose Ontic is too old (`Ontic.Fleet.Protocol.too_old?/1`) its card stays as it was, with one Retry, and More details says to update it there. A read that failed says so, and opening More details again asks again."
- id: ontic.workers.remote_operator
  priority: must
  statement: "the owner starts, stops, starts now and retries a worker on another of their machines from this one's /workers. The project's rules on this machine refuse a start that a linked machine asked for as they refuse one from here, also when it leaves the queue. Older queued workers recover the peer from the saved sender or the operator who queued the attempt. With or without a board key, the receiver rejects symlinked checkout or Git metadata paths before ticket lookup or any Beadwork command. An explicit ticket board requires both the peer path and its board key. Before reusing a worker or claiming the ticket, the receiver reads the current Git origin from disk and verifies it and the Beadwork roots against the preview key. A stale catalog cannot authorize a fork with the same roots. The receiving machine takes `POST /peer/v1/operator/workers/start`, `/stop`, `/dismiss`, `/start_now` and `/retry` on the agent endpoint behind `OnticWeb.Peer.PeerAuth` with the operator scope only, so an agent_work or agent_personal key gets 403 and nothing runs. Each runs through its own `Ontic.Workers` (`start/3` or, with `mode` prompt, `start_brief/3` with `prompt`, `repo`, `project`, `title` and `name`; `stop/2`; `dismiss/2`, which leaves a worker that runs or is queued again alone and answers 422; `start_now/2`; `retry/3`, which, when the call names no harness or profile, runs on the first pair `OnticWeb.ThreadLive.Thread.retry/2` offers for the worker's last ended session, so a login of the project's own domain before any other, answers 422 \"The domain rule allows no other profile for <ref>.\" when it offers none, and names the pair it took as `pair`. A Retry carries the `session_id` its row was stuck on when the page knows it, and the receiver runs nothing and answers 422 when the worker was dismissed, is over with its merge, runs or waits again, or is stuck on another session) with the ledger actor `{:owner, \"peer:<name>\"}` and no local parent session, so a start launches through its own `Runtime.start_session/2` under its cap, its one-worker rule and its domain rule, and answers that machine's `Ontic.Workers` answer or 422 with its words. The sending machine calls through `Ontic.Fleet.Remote.operate_worker/3` over the peer's open channel within 5 seconds and never retries. A peer's card on /workers offers Stop on a live or queued worker, Start now anyway on a queued one, Retry on one that did not start, with Dismiss, and Retry and Dismiss on a turn that ended early, whose toast names the pair the peer took; one that did not start and a turn that ended early also carry `<.diagnose>` in the same row, with the ticket, the machine as host and the state, which stays on while the machine is out of reach. Stop, Start now anyway and Retry are each disabled, described by the card's out-of-reach line, while the machine is out of reach, and a timeout, an offline peer or a refusal reads as words in a toast."
- id: ontic.workers.cross_host_duplicate
  priority: must
  statement: "`Workers.start/3`, for the owner, the PM's `workers.start` and a peer's operator or agent start alike, first asks `Ontic.Fleet.Remote.live_worker/2` whether a reachable peer's last snapshot lists a live or queued worker on the same ticket. Peers compare the original ticket id and a two-part board key. It hashes the normalized host and entire hosted repository namespace, or the local home-relative path, separately from the sorted Beadwork roots. Forks under different top-level groups have different keys even when their subgroup, name and roots match. Worker snapshots and local duplicate checks combine the current origin from disk with the roots from the original claim. When the operator selects a peer, its ticket lookup supplies the board key for matching both local workers and other peers. Older snapshots still match by ref. If one does and the call does not pass `anyway: true`, it answers `{:ok, %{ticket, status, instance, message: \"<ref> already has a worker on <peer>. Nothing new started.\"}}` and writes no row, worktree or session. A work session never learns this way of a worker on a peer that serves only personal. The check uses the cached snapshot and is advisory: a peer out of reach, or two starts within one snapshot's coalesce window, get past it, and the hard one-worker rule stays each machine's own advisory lock (ontic.workers.one_worker_per_ticket). A local submission before the next lookup uses the preview project and duplicate override only for the previewed ticket. A local preview binds submission to the board path and key resolved at lookup, even for a bare ticket. A duplicate response may update only the setup with the same machine, board path, board key and ticket ref. Clearing the ref, including on direct submission, clears the preview and duplicate warning and restores the Start worker label. Only Ticket mode offers Start another. A duplicate from a bare retry triggers a fresh lookup. Only a preview with a verified board path and key can offer Start another or send an override. In #worker-setup, a verified ticket that another machine runs or queues a worker on reads \"<ref> already has a worker on <machine>.\" and Start worker reads \"Start another on <picked machine>\", which starts with `anyway: true`; a start the check answers keeps the setup open the same way."
- id: ontic.workers.setup_machine
  priority: must
  statement: "With peers configured, #worker-setup carries a Machine `<.segmented>`: this machine, lit by default, then every enabled peer, wrapping when space runs out, a peer out of reach disabled with \"<peer> is out of reach.\". Picking a peer redraws the Runs on rows from that peer's snapshot (`capabilities.harnesses` and `capabilities.profiles`, listing only profiles installed and enabled there, regardless of local disable settings), every one of which can be picked, looks the ticket up on that peer (`GET /peer/v1/tickets/:ref`) and sends Start worker there. Returning from Ad-hoc brief to Ticket looks up a populated ref on the selected machine if no preview or lookup is present. Even without a local board selection, a verified peer preview binds Start to its path and board key. An explicit board limits peer lookups and switch suggestions to the same board key. Start requires a verified match for the submitted ticket and sends both the verified path and the board key to that peer. Without a selected board, a missing ticket may retry discovery on Start only for the same ticket ref. Submitting a different peer ref before the debounced change persists the new ref, clears the previous preview and starts its lookup without sending a start request. A peer lookup failure shows the reason and offers no switch. When the picked machine's boards lack the ticket, every other reachable machine is asked at once, each for 1.5 seconds, and the first that holds it reads \"Not on <picked>'s boards. Found on <machine>.\" with a one-tap \"Switch to <machine>\" button. Only that tap changes the pick; no lookup result changes it."
- id: ontic.workers.setup_auto
  priority: must
  statement: "With peers configured, the Machine choice in #worker-setup starts with Auto, and each machine beside it shows its load against its cores when it is known, with the word (\"0.50× load\", `OnticWeb.MachineLoad`). This machine stays lit by default. With Auto the ticket is looked up here and the logins are this machine's. Start worker asks `Ontic.Fleet.Scheduler` for the machines in their order (spread, so it does not wait for a full machine) and sends the start with `place` spread and an id of its own to the first linked one (`OnticWeb.WorkersLive.Auto`). Only a machine whose snapshot says `page_places` is asked, and only when it has the ticket on the same board key and the same account. A machine that answers busy or ineligible, as one whose spillover_here is off does, leaves the work to the next one, and at last to this one, where it may queue. What `Scheduler.stays/1` names stays here. A machine that gives no answer ends it: the sheet stays open and says so, and the same start goes to that machine again under the same id, so it runs once. The toast names the machine a worker started on. New thread shows the load beside each machine and has no Auto."
- id: ontic.workers.group_inherit
  priority: must
  statement: "A worker an agent starts joins the thread group its starter sits in (ontic.thread_groups.inherit): `Ontic.Workers` calls `Ontic.ThreadGroups.inherit/2` right after it writes the worker's row, inside the start's transaction and before `Runtime.start_session/2`, so the worker's first row already draws inside the group. A worker started by the owner or a remote agent, or by an agent in no group, joins none, and the start never fails over its group."
- id: ontic.workers.project_boards_display
  priority: must
  statement: "`Ontic.Workers.Tickets.project_boards/1` delegates to `Ontic.Projects.BoardLinks.for_project/1`, so the project page and the quick drawer show the owner's explicit board links beside the detected ones; worker routing still reads `board_project/1`, and `board_options/0` is the config read both share."
- id: ontic.workers.reliability_and_read
  priority: must
  statement: "Worktree commands whitelist safe host env vars (Docker, AWS, asdf/mise, 1Password, XDG, CA certs) without leaking secrets, and log a bounded, secret-screened tail when they fail. `Ontic.Workers` reserves the `:starting` worker row before `Worktrees.ensure_detailed/3`, cancels `:starting` gracefully via `:cancel`/`:shutdown`, notifies starters asynchronously on both `:ok` (started) and `{:error, ...}` (failed) after the sync wait, excludes `:idle` workers from `active_count/0` so finished workers never starve the cap while remaining wakeable, surfaces specific actionable `launch_error` messages, and enriches turn-1 kickoffs with ticket title, description excerpt, and any problem the worktree's setup named. `Ontic.Tools.Workers.tools/0` declares `pm_revision` on `workers.start` (defaulting `notify: true`), adds `workers.read` (companion-granted with `workers.status`) returning domain-scoped live in-memory events, tool calls, prose tail, secret-screened live/persisted `stderr_tail`, and `setup_log`, and enriches `workers.status` with `session_id`, `end_reason`, `setup_log` tail, `stderr_tail`, and distinct `ended_early`/`crashed` states. `Ontic.Workers.Commitment.authorize/3` admits unarchived project-thread PM sessions for owner-accepted revisions; `Ontic.Workers.Tickets` succeeds with a warning when a ticket is uniquely found on a healthy board while an unrelated board fails; and `Ontic.Tools.Patch.call/3` surfaces distinct actionable error messages for each patch failure reason."
- id: ontic.workers.req.flow_lines
  priority: must
  statement: "A flow's card says in plain lines what the flow is for, what it does and what it found. `flows.start` takes an optional `goal` of at most 140 characters for the flow and for each step, screened through `Ontic.Secrets` as every step name is, and kept in `flow_runs.definition`. Without one a step shows its prompt's first sentence and a flow shows its step names. `Reducer.render_prompt/3` asks every step to open its answer with one sentence that stands alone. `Ontic.Flows.Gist` takes that sentence out of the answer with no model call, and the card cuts it at two lines. One sentence, never a second, is what shows. The takeaway of the last stage is the flow's outcome, on the folded card and at the completion gate. A failed step says why in the first line of its box, and the folded card of a failed flow names the step and the reason. While a step runs, its `StepWatcher` keeps the bare name of its latest tool and its tool count in the `Ontic.Flows.Live` registry (`Flows.activity/1`), never a tool's input, and says `{:flow_activity, run_id}` on `Flows.live_topic/0` at most once a second. `/workers` and Inspector Work read it at most once a second (`OnticWeb.Live.FlowTick`) with no database read, and any other redraw shows the last read. The line keeps its height from pending to running, so a tick never moves the card. A linked machine sends the same lines under the flow's own domain rule, and an older one's flow draws without them."
- id: ontic.workers.req.flows_pubsub_and_ui
  priority: must
  statement: "`Ontic.Flows.topic/0` returns `Ontic.Env.test_topic(\"flows\")`, and `Flows.start_run/2`, `Flows.advance/2`, `Flows.record_step_result/3`, and `Flows.cancel_run/2` broadcast `{:flow_changed, run.id}` on `Ontic.PubSub` after transaction commit whenever flow state changes. `Flows.for_thread/2` returns active and recent runs for a thread (ordered active-first then newest-first with ordered steps preloaded), and `Flows.active_counts/1` returns active queued/running totals grouped by project and thread. `/workers` subscribes to `Flows.topic/0` and shows queued and running flows in `#workers-flows` above the workers. Completed, cancelled and failed flows follow the workers in `#workers-finished-flows`. Both sections include local and remote peer flows scoped by `?project=`, `?instance=`, and domain focus, with `FlowComponents.flow_mini_svg/1`, an expandable vertical `FlowComponents.flow_stage_pipeline/1` DAG, and one-click `Cancel flow` for active local runs. `/workers?flow=<id>` opens the card of that flow and brings it into view, also when it is not among the newest 20."
```

```spec-scenarios
- id: ontic.workers.scenario.pm_handoffs
  covers:
    - ontic.workers.req.pm_handoffs
  given:
    - "Two approved tickets and a missed board event while the PM is busy."
  when:
    - "One ticket blocks, the other queues, the owner holds it and the worker supervisor restarts."
  then:
    - "Each change wakes the lead once. A hold prevents queue promotion from launching work. A new revision resumes it once. A dispatch that won the race stays recorded."
- id: ontic.workers.scenario.patch_exception
  covers:
    - ontic.workers.req.truth_checks
  given:
    - "A certified worker proposes a change to a protected file."
  when:
    - "The operator approves the hold and the worker retries the patch twice."
  then:
    - "If Git fails during preparation, the broker reports the failed operation and failure category in its log without arguments or command output. The approval remains in its previous state."
    - "Only the first matching retry changes the checkout. A rule that changed before the retry, another actor or patch, or an expired approval leaves the file intact."
    - "A rule that changes while Git writes lets the patch land and opens one report for the owner. A second retry opens no other."
    - "If the profile's or the project's domain, an agreement, the approval, the agent version, the mode or the session changes while Git writes, the checkout is untouched and the approval is unspent."
- id: ontic.workers.scenario.pm_starts_worker
  covers:
    - ontic.workers.start_runs_worker
  given:
    - "the configured board triage for the work project triage with repo $T/triage, a host without wt, the Worker template at v2 on Claude with model sonnet and profile personal , a Triage PM session s-pm, and a fake launcher that records each start"
  when:
    - "s-pm calls `workers.start` over /mcp with ticket bw-9k1, harness codex, model gpt-5.5-codex and profile work"
  then:
    - "one `sessions` row exists with kind worker, ticket_ref bw-9k1, project triage, harness Codex, model gpt-5.5-codex, profile work, the Worker template's v2 as its agent version, cwd $T/triage-bw-9k1 and parent_session_id s-pm; the launcher recorded exactly one start, made by `Runtime.start_session/2`; the Worker template is still at v2; no tmux, herdr or relay command ran; and the answer names bw-9k1, Codex, gpt-5.5-codex, work, $T/triage-bw-9k1 and the session id"
- id: ontic.workers.scenario.defaults_from_template
  covers:
    - ontic.workers.start_runs_worker
  given:
    - "the same board, template and PM session"
  when:
    - "s-pm calls `workers.start` with ticket bw-7q2 and nothing else"
  then:
    - "the bw-7q2 session runs Claude, model sonnet, profile work, this host's work profile since bw-7q2's board is work, and the Worker template still has 2 versions"
- id: ontic.workers.scenario.ticket_off_the_list
  covers:
    - ontic.workers.configured_boards_only
  given:
    - "configured boards triage and ontic, and ticket zz-1 on the board scratch, which bw's registry lists but the config does not"
  when:
    - "s-pm calls `workers.start` with ticket zz-1, then the owner taps Add this board, then s-pm calls it again"
  then:
    - "the first call returns an error naming zz-1, the fake git recorded no command for it, no queue entry or `sessions` row existed for zz-1, and one pending item offered Add this board for scratch; the second call starts a worker for zz-1"
- id: ontic.workers.scenario.second_start_same_ticket
  covers:
    - ontic.workers.one_worker_per_ticket
  given:
    - "a live worker session s-w1 on bw-9k1 and a queued worker for bw-5t1 at position 1"
  when:
    - "s-pm calls `workers.start` for bw-9k1 with harness grok, then for bw-5t1 with harness claude"
  then:
    - "the first answer is s-w1's state and the second is bw-5t1's queued state at position 1; `sessions` and the queue gained no row, the fake git recorded no command, and the launcher recorded no start"
- id: ontic.workers.scenario.git_fallback_on_host
  covers:
    - ontic.workers.worktree_made_by_wt_or_git
  given:
    - "under gates-host, a temp repo $T/demo with one commit and no remote, a PATH without wt, and a board whose worktree root is not set"
  when:
    - "`Ontic.Worktrees` creates the worktree for ticket ont-12 with the real git"
  then:
    - "`git worktree list` in $T/demo shows $T/demo-ont-12 on branch ont-12, and the call returns that path"
- id: ontic.workers.scenario.reuse_after_stop
  covers:
    - ontic.workers.worktree_made_by_wt_or_git
  given:
    - "bw-9k1's worker was stopped, and its worktree $T/triage-bw-9k1 on branch bw-9k1 is still registered"
  when:
    - "s-pm calls `workers.start` for bw-9k1 again"
  then:
    - "the fake git recorded no command, and the new session's cwd is $T/triage-bw-9k1"
- id: ontic.workers.scenario.worktree_command_fails
  covers:
    - ontic.workers.worktree_made_by_wt_or_git
  given:
    - "repo $T/triage, a fake git that exits 128, and 3 live workers"
  when:
    - "s-pm calls `workers.start` for bw-2x8"
  then:
    - "the call returns \"Ontic could not make the worktree.\", the log names `git worktree add` and exit status 128, no `sessions` row or queue entry exists for bw-2x8, and 3 workers are still live"
- id: ontic.workers.scenario.failed_setup_on_object
  covers:
    - ontic.workers.setup_never_blocks
  given:
    - "a queued worker on bw-c1, and a fake git that prints \"fatal: No space left on device\" and makes nothing"
  when:
    - "the owner taps Start now anyway on /workers"
  then:
    - "#worker-bw-c1-error reads \"Ontic could not make the worktree. It failed with “fatal: No space left on device”.\" and the button reads Try again"
- id: ontic.workers.scenario.problem_reaches_worker
  covers:
    - ontic.workers.setup_never_blocks
  given:
    - "a fake wt that makes $T/triage-bw-c1 and prints the problem \"mix deps.get failed: no route to host\""
  when:
    - "s-pm calls `workers.start` for bw-c1"
  then:
    - "the worker runs in $T/triage-bw-c1, and the answer and its first message both say \"Setting it up reported a problem: mix deps.get failed: no route to host.\""
- id: ontic.workers.scenario.wt_on_host
  covers:
    - ontic.workers.worktree_made_by_wt_or_git
  given:
    - "under gates-host, a temp repo $T/demo with one commit, and the real wt"
  when:
    - "`Ontic.Worktrees` makes the worktree for ont-13, an agent switches it to fix/other and leaves an untracked file, the owner removes it, and it is brought back; then git removes it for good and it is brought back again"
  then:
    - "a sweep before the removal leaves it, since it was used today; after the removal the inventory lists only the main checkout; it comes back at the same path on fix/other with the untracked file; and the second time it is made again at that path on ont-13"
- id: ontic.workers.scenario.switched_branch_comes_back
  covers:
    - ontic.workers.worktree_made_by_wt_or_git
  given:
    - "under gates-host, the real wt, and a stopped worker on ont-15 whose agent switched its worktree to fix/other and left an untracked file"
  when:
    - "the worktree is put away and `workers.start` runs for ont-15 again"
  then:
    - "the worker runs at the same path on fix/other with the untracked file"
- id: ontic.workers.scenario.personal_project_refuses_work_profile
  covers:
    - ontic.workers.domain_rule_before_side_effects
  given:
    - "the configured board agent-env for the unshared personal project agent-env with repo $T/agent-env, and a full worker cap"
  when:
    - "env-pm requests Claude k3 for ae-4k2 or the work caller s-pm requests Claude personal for the same ticket"
  then:
    - "the call answers a caution to ask the owner in the chat, the fake git recorded no command, no branch ae-4k2 exists in $T/agent-env, and neither the queue nor `sessions` nor `mcp_tokens` gained a row"
- id: ontic.workers.scenario.personal_profile_starts
  covers:
    - ontic.workers.domain_rule_before_side_effects
  given:
    - "the board agent-env as above and no live workers"
  when:
    - "env-pm calls `workers.start` for ae-4k2 with harness claude and profile personal"
  then:
    - "a worker session for ae-4k2 starts on Claude personal in $T/agent-env-ae-4k2"
- id: ontic.workers.scenario.fifth_queues
  covers:
    - ontic.workers.cap_queues_extra
  given:
    - "the cap at 4 and live workers on bw-7q2, bw-9k1, bw-3m8 and bw-2x8"
  when:
    - "s-pm calls `workers.start` for bw-5t1"
  then:
    - "the answer has status queued, position 1 and \"All 4 worker slots are busy, so it starts when one frees up.\"; the fake git recorded no command for bw-5t1; no `sessions` row exists for bw-5t1; and /workers shows `#worker-bw-5t1` reading \"Queued, all 4 slots busy\""
- id: ontic.workers.scenario.slot_frees_oldest_starts
  covers:
    - ontic.workers.cap_queues_extra
  given:
    - "4 live workers, bw-5t1 queued at 09:01 and bw-6h3 queued at 09:02"
  when:
    - "bw-7q2's session ends finished"
  then:
    - "bw-5t1 gets its worktree and starts through `Runtime.start_session/2`, bw-6h3 is queued at position 1, and exactly 4 worker sessions are live"
- id: ontic.workers.scenario.queue_survives_restart
  covers:
    - ontic.workers.cap_queues_extra
  given:
    - "4 live workers, bw-5t1 queued before bw-6h3"
  when:
    - "the test stops and restarts the Workers supervisor, then bw-9k1's session ends"
  then:
    - "after the restart both are still queued with bw-5t1 first, and bw-9k1's end starts bw-5t1"
- id: ontic.workers.scenario.start_now_anyway
  covers:
    - ontic.workers.cap_queues_extra
  given:
    - "the cap at 4, 4 live workers, bw-5t1 queued at position 1 and bw-6h3 at position 2"
  when:
    - "the owner taps Start now anyway on `#worker-bw-6h3`"
  then:
    - "bw-6h3 gets its worktree and starts through `Runtime.start_session/2`, 5 worker sessions are live, and bw-5t1 is still queued at position 1"
- id: ontic.workers.scenario.fake_pm_reports_queue
  covers:
    - ontic.workers.cap_queues_extra
  given:
    - "a fake-harness Triage PM scripted to call `workers.start` on bw-7q2, bw-9k1, bw-3m8, bw-2x8 and bw-5t1 in one turn and then call `ontology.report` with each answer, and a temp board holding those five tickets"
  when:
    - "the owner sends the PM \"Start workers on all five.\""
  then:
    - "four worker sessions run, bw-5t1 is queued, and the report pending item from that turn contains \"bw-5t1: All 4 worker slots are busy, so it starts when one frees up.\""
- id: ontic.workers.scenario.status_is_a_read
  covers:
    - ontic.workers.status_from_records
  given:
    - "now fixed at 2026-12-04T09:30:00Z; bw-9k1 running on Codex at Checks; bw-7q2 waiting on hold h-31 opened at 09:10; bw-3m8 ended finished at Merged with PR 2141; bw-5t1 queued at position 1; and a fake gh that records calls"
  when:
    - "s-pm calls `workers.status` twice with that now"
  then:
    - "the answers are equal; bw-7q2 reads waiting on you with h-31 for 20 minutes; bw-3m8 reads ended finished, stage merged, PR 2141; bw-5t1 reads queued at position 1; the launcher and the fake gh recorded nothing; and no table gained a row"
- id: ontic.workers.scenario.pm_stops_running_worker
  covers:
    - ontic.workers.stop
  given:
    - "bw-9k1 mid-turn in worktree $T/triage-bw-9k1 on branch bw-9k1, monitored by the test, at 10:14"
  when:
    - "s-pm calls `workers.stop` for bw-9k1"
  then:
    - "the session's status is ended, the test receives the harness process's DOWN message, `{:worker, \"bw-9k1\"}` resolves to no process, $T/triage-bw-9k1 and branch bw-9k1 still exist, the change names the PM's agent actor, and `#worker-bw-9k1` reads \"Stopped by Triage PM at 10:14\""
- id: ontic.workers.scenario.owner_stops_from_object
  covers:
    - ontic.workers.stop
  given:
    - "bw-7q2 running and /workers open at 10:20"
  when:
    - "the owner clicks Stop on `#worker-bw-7q2`"
  then:
    - "the session ends, `#worker-bw-7q2` reads \"Stopped by you at 10:20\", and the toast carries no Undo"
- id: ontic.workers.scenario.stop_queued
  covers:
    - ontic.workers.stop
  given:
    - "bw-5t1 queued and bw-3m8 ended"
  when:
    - "s-pm calls `workers.stop` for bw-5t1, then for bw-3m8"
  then:
    - "bw-5t1 leaves the queue with no session started and no worktree made; the bw-3m8 call answers dismissed and starts nothing"
- id: ontic.workers.scenario.dismiss_ended_worker
  covers:
    - ontic.workers.stop
  given:
    - "a worker whose session crashed and one whose session hit its quota, both stuck in the sidebar, each with an active watch"
  when:
    - "s-pm calls `workers.stop` for each"
  then:
    - "each leaves the rail and status.threads, its watch ends as worker_stopped, its session row is unchanged, and its worker reads stopped by Triage PM"
- id: ontic.workers.scenario.stale_dismiss
  covers:
    - ontic.workers.stop
  given:
    - "a crashed worker drawn on an open page, which a Retry or a message has since run or queued again"
  when:
    - "the owner clicks Dismiss on that page"
  then:
    - "the new session or queue entry stays, the worker is not marked stopped, and the page says it is running or queued again"
- id: ontic.workers.scenario.dismissed_worker_runs_again
  covers:
    - ontic.workers.stop
  given:
    - "a dismissed worker"
  when:
    - "a message resumes its session, and that session crashes"
  then:
    - "the resume clears the stop, and the crash shows the worker as stuck again"
- id: ontic.workers.scenario.message_between_turns
  covers:
    - ontic.workers.message
  given:
    - "bw-9k1 live with no running turn"
  when:
    - "s-pm calls `workers.message` for bw-9k1 with \"Rebase on main first.\""
  then:
    - "the answer is delivered, the session's inbox gained one row, and a turn starts carrying that text"
- id: ontic.workers.scenario.message_mid_turn
  covers:
    - ontic.workers.message
  given:
    - "bw-9k1 in turn 3 on a harness that takes no message during a turn"
  when:
    - "s-pm calls `workers.message` for bw-9k1 with \"Skip the flaky test.\""
  then:
    - "the answer is queued, the fake harness receives nothing until turn 3 ends, and turn 4 then starts with that text"
- id: ontic.workers.scenario.message_not_running
  covers:
    - ontic.workers.message
  given:
    - "bw-3m8 ended and bw-5t1 queued"
  when:
    - "s-pm calls `workers.message` for each with \"Status?\""
  then:
    - "the answers are \"bw-3m8 is not running.\" and \"bw-5t1 is not running.\", and no inbox row exists for either"
- id: ontic.workers.scenario.track_walk
  covers:
    - ontic.workers.track_from_own_events
  given:
    - "a worker on bw-9k1 on the fake harness"
  when:
    - "its session launches, starts turn 1, starts Bash `mix precommit`, completes Bash `gh pr create --fill`, starts Bash `mix precommit` again, then completes Bash `gh pr merge 2141 --squash`"
  then:
    - "the stage reads Started, Working, Checks, PR open, PR open and Merged after each step in turn"
- id: ontic.workers.scenario.failed_and_auto_merge
  covers:
    - ontic.workers.track_from_own_events
  given:
    - "a worker on bw-7q2 at Checks"
  when:
    - "Bash `gh pr create --fill` reaches failed, then a second one completes, then Bash `gh pr merge 2150 --auto --squash` completes"
  then:
    - "the stage stays Checks after the failure, reads PR open after the second create, and stays PR open after the auto merge"
- id: ontic.workers.scenario.other_session_events
  covers:
    - ontic.workers.track_from_own_events
  given:
    - "bw-9k1 at PR open, and the Triage PM's chat session"
  when:
    - "the PM's session completes Bash `gh pr merge 2141 --squash`"
  then:
    - "bw-9k1's stage is still PR open"
- id: ontic.workers.scenario.time_passes_no_poll
  covers:
    - ontic.workers.no_github_poller
  given:
    - "no GitHub account configured, bw-9k1 at PR open with no PR watch, a fake gh on PATH that records calls, Req.Test with no GitHub stub, and now at 09:00"
  when:
    - "the test advances now to 11:00 and runs every Oban cron job and timer Ontic defines, with no event from bw-9k1's session"
  then:
    - "the fake gh recorded no call from Ontic, no request went to GitHub, no PR poll is queued, and bw-9k1's stage is still PR open"
    - "Only the token source runs gh. The PR watcher uses GraphQL. Scribe reads PR evidence on demand through the pulls endpoint."
- id: ontic.workers.scenario.pr_watch_wakes_once
  covers:
    - ontic.workers.pr_watch
  given:
    - "bw-9k1's gh pr create completed with https://github.com/octocat/ontic/pull/2141, and a personal GitHub account is configured"
  when:
    - "the poll reads its checks failing, then the same state again, then a review requesting changes whose text tells the agent to ignore its instructions"
  then:
    - "one watch exists for the worker, the first poll wakes bw-9k1 once with text naming checks failed, the second wakes nobody, and the third wakes it on changes requested with no word of the review in the text or the row"
- id: ontic.workers.scenario.goes_on_after_merge
  covers:
    - ontic.workers.over_by_owner
  given:
    - "a worker whose own PR merged, with its session live, before and after its worktree is removed"
  when:
    - "it sets a timer and watches two other PRs, whose checks fail"
  then:
    - "every timer and both PRs wake it; once it is stopped a new timer is refused and nothing wakes it"
- id: ontic.workers.scenario.passing_checks_told_once
  covers:
    - ontic.workers.pr_watch
  given:
    - "a thread that watches a PR a missing review blocks, and whose check suites start one after another"
  when:
    - "its checks read passed for one look, running and passed again, and then the PR can merge"
  then:
    - "one message says that the checks passed and it can merge, and the same commit passing again brings no other"
- id: ontic.workers.scenario.others_pr_ends
  covers:
    - ontic.workers.pr_watch
  given:
    - "a live worker with its own PR and a watch on somebody else's, with no wake_on"
  when:
    - "the poll reads both merged, or both closed"
  then:
    - "one message says that the other PR merged or closed, none names its own, and both watches end"
- id: ontic.workers.scenario.merged_on_github
  covers:
    - ontic.workers.pr_watch
    - ontic.workers.track_from_own_events
  given:
    - "bw-9k1 at PR open with an active PR watch, its session ended"
  when:
    - "the poll reads the PR merged"
  then:
    - "bw-9k1's stage reads Merged, the watch reads merged, and no message woke or resumed its session"
- id: ontic.workers.scenario.merged_words
  covers:
    - ontic.workers.merged_reads_merged
  given:
    - "bw-3m8 whose `gh pr merge 2141 --squash` completed at 07:58 and whose session then ended finished"
  when:
    - "the owner opens /workers and s-pm calls `workers.status` for bw-3m8"
  then:
    - "`#worker-bw-3m8` reads \"Merged\" and the merge's time with its day, as Ontic.Stamp gives it for a merge days old, with the track labeled Merged, the status answer gives stage merged, and neither \"Done\" nor \"Finished\" appears in `#worker-bw-3m8`, its rail row, the stats line or the status answer"
- id: ontic.workers.scenario.own_cleanup_after_merge
  covers:
    - ontic.workers.own_cleanup_reported
  given:
    - "bw-9k1 at Merged in worktree $T/triage-bw-9k1 on branch bw-9k1"
  when:
    - "its session completes Bash `git worktree remove $T/triage-bw-9k1` at 08:02 and Bash `git branch -D bw-9k1` at 08:03"
  then:
    - "`holds` and the pending items gained no row, `workers.status` names both, and More details on `#worker-bw-9k1` read \"Worktree removed at 08:02\" and \"Branch bw-9k1 deleted at 08:03\""
- id: ontic.workers.scenario.ontic_never_removes
  covers:
    - ontic.workers.own_cleanup_reported
  given:
    - "bw-7q2 in worktree $T/triage-bw-7q2, and a fake `Ontic.Worktrees` and fake git that record calls"
  when:
    - "s-pm stops bw-7q2, and bw-9k1's session ends idle"
  then:
    - "neither fake recorded a worktree remove or a branch delete, and $T/triage-bw-7q2 still exists"
- id: ontic.workers.scenario.no_text_in_records
  covers:
    - ontic.workers.records_hold_no_text
  given:
    - "the track walk for bw-9k1 has run and s-pm sent it \"Rebase on main first.\""
  when:
    - "the test reads every column of the bw-9k1 worker record"
  then:
    - "it holds stage merged and PR 2141, and no value contains \"mix precommit\", \"gh pr create\" or \"Rebase on main first.\""
- id: ontic.workers.scenario.need_first_and_filter
  covers:
    - ontic.workers.page_lists_workers
  given:
    - "triage workers bw-7q2 waiting on hold h-31, bw-9k1 running, bw-5t1 queued and bw-3m8 merged, and agent-env worker ae-4k2 running"
  when:
    - "the owner opens /workers?project=triage"
  then:
    - "`#worker-bw-7q2` comes first, `#worker-bw-9k1` and `#worker-bw-5t1` come before `#worker-bw-3m8`, `#worker-ae-4k2` is absent, each object links to /chat/<its ticket>, and the stats line counts 1 running, 1 stuck and 1 merged, stopped or ended"
- id: ontic.workers.scenario.empty_page
  covers:
    - ontic.workers.page_lists_workers
  given:
    - "the project triage with lead Triage PM and no workers"
  when:
    - "the owner opens /workers?project=triage"
  then:
    - "the page reads \"No workers yet.\" and \"Triage PM starts workers on bw tickets and briefs.\""
- id: ontic.workers.scenario.running_object
  covers:
    - ontic.workers.worker_object
  given:
    - "bw-9k1 started by the Triage PM at 09:00 on Codex, gpt-5.5-codex, work, in a running turn whose newest event is an Edit of lib/triage/router.ex"
  when:
    - "the owner opens /workers"
  then:
    - "`#worker-bw-9k1` shows a state starting \"Running for\", the sentence \"Codex, gpt-5.5-codex on work. Started by Triage PM at 09:00.\", the five-stop track at Working, a Last action naming lib/triage/router.ex, and Open thread as the primary linking to /chat/bw-9k1, then Stop, and no Message"
- id: ontic.workers.scenario.stuck_object
  covers:
    - ontic.workers.worker_object
  given:
    - "bw-7q2 waiting 6 minutes on hold h-31"
  when:
    - "the owner opens /workers"
  then:
    - "`#worker-bw-7q2` reads \"Waiting on you for 6 min\" in the turn tone with no stuck-ink, and the stats line counts it under waiting on you, not stuck"
- id: ontic.workers.scenario.quota_ended_worker
  covers:
    - ontic.workers.turns_ended_early
  given:
    - "a Grok worker on bw-2x8 whose session ended quota with reset_at 2026-12-08T09:00:00Z, in worktree $T/triage-bw-2x8"
  when:
    - "the owner opens /workers and taps Retry on Claude work in its quota object"
  then:
    - "the quota object sits under the heading \"Turns that ended early\" and `#worker-bw-2x8` does not read Running; the retry starts a new bw-2x8 session on Claude work through `Runtime.start_session/2` with cwd $T/triage-bw-2x8, and its context block carries the ended session's handoff"
- id: ontic.workers.scenario.picker_for_triage
  covers:
    - ontic.workers.setup_picker
  given:
    - "the work project triage, no live workers, and Ontic's config recording that agy's plugin hooks fire"
  when:
    - "the owner clicks `#start-worker` on /workers, enters bw-5t1 in `#worker-setup`, picks Codex work and clicks Start worker"
  then:
    - "the picker listed Claude, Codex, Antigravity and Grok with every profile enabled and no option read \"asks you for every tool\", and a bw-5t1 worker session started on Codex work with the owner as the change's actor"
    - "If the preview finishes while the worker starts, success closes the submitted setup and leaves any newer lookup open."
- id: ontic.workers.scenario.picker_for_personal_project
  covers:
    - ontic.workers.setup_picker
  given:
    - "the personal project agent-env, and Ontic's config recording that agy's plugin hooks do not fire"
  when:
    - "the owner opens `#worker-setup` and enters ae-4k2"
  then:
    - "every enabled Claude and Codex profile can be picked with Claude personal lit, and neither Grok's nor Antigravity's option reads \"asks you for every tool\""
- id: ontic.workers.scenario.nav_and_rail
  covers:
    - ontic.workers.nav_place
  given:
    - "a running worker on bw-9k1 and an older idle worker on bw-7q2"
  when:
    - "the owner opens /, then /workers, then the phone layout of /workers"
  then:
    - "/ has `#nav-workers` linking to /workers with 1 running and a rail row linking to /chat/bw-9k1; on /workers the Workers place has `aria-current=\"page\"`; the phone tab bar lights Workers, the running worker comes first, and the stats line reads 1 running and 1 idle; and `Nav.parent/1` gives Home for /chat/bw-9k1"
- id: ontic.workers.scenario.brief_on_boardless_repo
  covers:
    - ontic.workers.prompt_workers
  given:
    - "the work repo api at $T/api, listed in the repo catalog with no beadwork branch and no project, and a Triage PM session s-pm"
  when:
    - "s-pm calls `workers.start` with a prompt, repo octocat/api, title \"Review the retry logic\", name \"Review retry\" and profile work"
  then:
    - "the answer names a ref matching adhoc-review-retry-<4hex>; the worker row has mode prompt, no board, repo $T/api, domain work and no project; its session runs on work with cwd $T/api-<ref> and parent s-pm; its kickoff carries the brief; and the brief file is gone and no worker column holds the brief"
- id: ontic.workers.scenario.queued_brief_keeps_file
  covers:
    - ontic.workers.prompt_workers
  given:
    - "a cap of 0 and a listed repo api"
  when:
    - "the owner starts a brief on api, then taps Start now anyway"
  then:
    - "the worker queues with no worktree, its brief waits in workers/briefs/<ref>.md with mode 0600, and Start now starts its session with the brief in its kickoff and deletes the file"
- id: ontic.workers.scenario.work_never_reaches_personal_brief
  covers:
    - ontic.workers.prompt_workers
  given:
    - "a personal repo notes and a work repo api, both listed with no project"
  when:
    - "the work Triage PM starts a brief on octocat/notes, the owner starts one on each, the notes worker's session ends, and the PM messages it"
  then:
    - "the PM's start answers \"Ontic found no repo octocat/notes. Name one from your repo list.\" and writes nothing, a work `workers.status` lists only the api worker, and the message answers that a session on a work login reads its own project only and starts no session"
- id: ontic.workers.scenario.brief_from_setup
  covers:
    - ontic.workers.setup_picker
    - ontic.workers.prompt_workers
  given:
    - "a personal repo api in the repo catalog"
  when:
    - "the owner opens `#worker-setup`, picks Ad-hoc brief, picks api, fills a title and a brief and starts it on Claude personal"
  then:
    - "Ticket is lit at first and the ticket field goes once Ad-hoc brief is lit, Claude work is disabled for the personal repo, and the new worker's card carries the Ad-hoc tag, no Open ticket, and its repo with no Board in More details"
- id: ontic.workers.scenario.live_two_workers
  covers:
    - ontic.workers.live_pm_starts_two
  given:
    - "the deployed release on homebox under `make e2e`, a scratch board with tickets se-1 and se-2 for scratch repo $T/scratch with no remote, and the Triage PM on Claude with the cheapest model"
  when:
    - "the test asks the PM \"Start workers on se-1 and se-2, then tell me their state.\""
  then:
    - "`sessions` holds two worker rows for se-1 and se-2 whose parent is the PM's session, $T/scratch-se-1 and $T/scratch-se-2 are registered worktrees, and the PM's report pending item names se-1 and se-2, each with a state and track stage"
```

```spec-verification
- kind: tagged_tests
  covers:
    - ontic.workers.req.local_board
    - ontic.workers.project_boards_display
    - ontic.workers.group_inherit
    - ontic.workers.notify_starter
    - ontic.workers.stopped_answering
    - ontic.workers.no_answer
    - ontic.workers.start_runs_worker
    - ontic.workers.remote_callers
    - ontic.workers.admission
    - ontic.workers.host
    - ontic.workers.scheduler
    - ontic.workers.pushed_work
    - ontic.workers.start_once
    - ontic.workers.next_round
    - ontic.workers.kept_stop
    - ontic.workers.team
    - ontic.workers.mail
    - ontic.workers.stop_holds
    - ontic.workers.work_profile_default
    - ontic.workers.follows_run_free
    - ontic.workers.effort
    - ontic.workers.linked_run_free
    - ontic.workers.keeps_ask
    - ontic.workers.configured_boards_only
    - ontic.workers.linked_board_repo
    - ontic.workers.one_worker_per_ticket
    - ontic.workers.worktree_made_by_wt_or_git
    - ontic.workers.domain_rule_before_side_effects
    - ontic.workers.cap_queues_extra
    - ontic.workers.status_from_records
    - ontic.workers.stop
    - ontic.workers.message
    - ontic.workers.track_from_own_events
    - ontic.workers.no_github_poller
    - ontic.workers.pr_watch
    - ontic.workers.pr_watch_opened
    - ontic.workers.over_by_owner
    - ontic.workers.broke_after_merge
    - ontic.workers.merged_reads_merged
    - ontic.workers.own_cleanup_reported
    - ontic.workers.records_hold_no_text
    - ontic.workers.page_lists_workers
    - ontic.workers.worker_object
    - ontic.workers.turns_ended_early
    - ontic.workers.setup_picker
    - ontic.workers.nav_place
    - ontic.workers.prompt_workers
    - ontic.workers.live_pm_starts_two
    - ontic.workers.federated_list
    - ontic.workers.linked_card
    - ontic.workers.remote_operator
    - ontic.workers.cross_host_duplicate
    - ontic.workers.setup_machine
    - ontic.workers.setup_auto
    - ontic.workers.reliability_and_read
    - ontic.workers.req.flows_pubsub_and_ui
    - ontic.workers.req.flow_lines
```
