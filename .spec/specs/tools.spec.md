# Agent tools over MCP and citation capture

Agents reach Ontic through one MCP server: `POST /mcp` on the agent endpoint,
127.0.0.1:4849. `SessionBearer` turns each request's bearer into a session, and
`Ontic.Tools` lists and runs only the tools that session's agent version
grants. Stage B2 brings the ontology, status, projects and agents, look and bw
families. Outbox, workers, sources and archive join in their own stages. Every
write a tool makes to Ontic's tables goes through the ledger as the calling
agent's turn. Every fact ref a
tool hands back is recorded against the session and the turn, and
`Ontic.Turns` checks each finished turn's answer for `[[f-...]]` markers.
`Ontic.Bw` and `Ontic.Mcpd.Client` sit behind behaviours with fakes, so no
test reaches a live board or the live mcpd on 7425, and `conversations.read`
reads transcript files a test writes under a tmp profile home.

The spec says that whatever the harness, an agent gets the same instructions
and the same ontology and status tools, so a swap changes only the harness and
the model. Skills are pinned and warned, not promised: each harness loads the
skills its own profile holds, the agent version's `skills` put those first in
the session's command catalog, and a pin the harness did not report is named
as missing (ontic.tools.skill_pins). This subject makes the tool list a function of the
definition alone, ties every agent write to the turn that made it, and gives
tripwire 2 ("an answer without a source") a detector in daily chat as well as
in eval runs. Reading 3 lets ask-me sessions run Ontic's own tools without
asking. That reading holds only while reads are deterministic, writes are
reported and no tool here sends a message outside Ontic, so those three are requirements.
Reading 11 limits bw to a configured board list, and a refusal for an unlisted
board offers Add this board. Stage B2 builds the route, the
bearer, the registry, attribution, served refs, `Ontic.Bw` and the read side of
`Ontic.Mcpd.Client`. Stage C2 adds `conversations.read`, which opens the
named session's own transcript file and answers it as stored
(ontic.decision.raw_transcripts). It reads Claude, Codex, Antigravity and
Grok. Stage C3 adds the turn check that marks uncited turns. Stage
D2 adds `status.waiting` with its backlog figure and its per-harness uncited
count.

```spec-meta
id: ontic.tools
kind: integration
status: draft
summary: "/mcp lives on the agent endpoint: POST JSON-RPC, GET answers 405, the browser endpoint refuses it, and SessionBearer checks hashed per-session tokens. The tool list holds exactly what the session's definition grants, the same on every harness, with no look.propose. Every write attributes its change to {:agent, agent_id, session_id, turn} and cites that turn as a harness_turn source. Every fact ref a tool returns is recorded per session and turn, and at turn end a turn that read the ontology and cited nothing is marked uncited. bw tools act only on the configured boards, and a call on another board is refused with an Add this board item; status tools read state deterministically; conversations.read answers the named session's own transcript file as stored. Tests never call a live mcpd; Req.Test stubs replay M's goldens."
surface:
  - lib/ontic/tools/watches.ex
  - lib/ontic/tools/routines.ex
  - lib/ontic/tools/routines/saved.ex
  - lib/ontic/tools/pr.ex
  - lib/ontic/tools/pr_board.ex
  - lib/ontic/context/linked_brief.ex
  - lib/ontic/fleet/agent_rpc.ex
  - lib/ontic/fleet/outbox.ex
  - lib/ontic_web/peer/outbox_controller.ex
  - lib/ontic/watches.ex
  - lib/ontic/watches/watch.ex
  - lib/ontic/watches/governance.ex
  - lib/ontic/agents/house_lines.ex
  - lib/ontic/shared.ex
  - lib/ontic/shared/doc.ex
  - lib/ontic/tools/shared.ex
  - lib/ontic/tools/helpers.ex
  - lib/ontic/tools/flows.ex
  - lib/ontic/tools/swarm.ex
  - lib/ontic/tools/events.ex
  - lib/ontic/tools/messages.ex
  - lib/ontic_web/agent_router.ex
  - lib/ontic_web/agent/mcp_controller.ex
  - lib/ontic_web/agent/session_bearer.ex
  - lib/ontic/tools.ex
  - lib/ontic/tools/tokens.ex
  - lib/ontic/tools/context.ex
  - lib/ontic/tools/memory.ex
  - lib/ontic/tools/ontology.ex
  - lib/ontic/tools/status.ex
  - lib/ontic/tools/status/machine.ex
  - lib/ontic/tools/machine.ex
  - lib/ontic/instances/switches.ex
  - lib/ontic/tools/visible.ex
  - lib/ontic/tools/projects.ex
  - lib/ontic/tools/render.ex
  - lib/ontic/tools/agents.ex
  - lib/ontic/tools/look.ex
  - lib/ontic/tools/bw.ex
  - lib/ontic/tools/conversations.ex
  - lib/ontic/tools/logs.ex
  - lib/ontic/tools/thread.ex
  - lib/ontic/threads/lifecycle.ex
  - lib/ontic/threads/tidy.ex
  - lib/ontic/tools/media.ex
  - lib/ontic/image_gen.ex
  - lib/ontic/image_gen/runner.ex
  - lib/ontic/parts.ex
  - lib/ontic/parts/chart.ex
  - lib/ontic/bw.ex
  - lib/ontic/bw/cli.ex
  - lib/ontic/mcpd/client.ex
  - lib/ontic/mcpd/http.ex
  - lib/ontic/sources/fetch.ex
  - lib/ontic/turns.ex
decisions:
  - ontic.decision.split_endpoints
  - ontic.decision.ledger_transact
  - ontic.decision.facts_with_sources
  - ontic.decision.domain_rule
  - ontic.decision.harness_transports
  - ontic.decision.look_as_data
  - ontic.decision.deny_and_hold
  - ontic.decision.drafts_in_ontic
  - ontic.decision.pointers_not_copies
  - ontic.decision.test_tiers
  - ontic.decision.friction_floor
  - ontic.decision.no_floor_run_free
  - ontic.decision.raw_transcripts
  - ontic.decision.pr_watcher
```

```spec-requirements
- id: ontic.tools.flows
  priority: must
  statement: "`flows.start`, `flows.status`, and `flows.cancel` (`Ontic.Tools.Flows`) expose durable Oban-backed multi-stage flows over `/mcp`. Every agent holds them (ontic.helpers.any_agent), and eval and side-chat sessions omit them. `flows.start` validates `title`, `mode` (`sequential`, `parallel`, or `fan_out_join`), 1 to 40 `steps` and an optional `goal` for the flow and each step (ontic.workers.req.flow_lines), binds `parent_thread_id`, `parent_session_id`, `project_id`, and `domain` from caller context, and returns `run_id` and initial step summaries. `flows.status` returns live status, stage progress, and secret-screened step summaries for a given `run_id` or lists active runs scoped to the caller's thread or project, enforcing domain visibility so work sessions never see personal runs. `flows.cancel` cancels a visible active run cleanly."
- id: ontic.tools.swarm
  priority: must
  statement: "`swarm.start`, `swarm.post`, `swarm.read`, `swarm.finish` and `swarm.stop` (`Ontic.Tools.Swarm`) are the same five tools on every harness. They read their arguments and call `Ontic.Swarms`, which holds every rule. `swarm.start` takes a goal and members, each with a handle, a task or a ticket_ref, and the role author (the default) or reviewer. Without a goal it adds the members to the swarm that the caller runs. Whom a post wakes is the argument `wake` and is never read from the text. A `wake` that is not a list of handles is refused and not dropped, because a post that names nobody wakes the thread that started the swarm. `shows` names pictures and changed files of the author (ontic.swarms.shows), and one that is not a list of names is refused too. `swarm.read` answers the goal, the members with their state and one line for each post, or the whole text of one post by its number. Without `swarm` a call means the caller's own swarm. Whoever holds `workers.start` holds start, finish and stop, and whoever holds `messages.send` holds post and read, so they have no switch of their own. Their descriptions and schemas together stay under 800 tokens."
- id: ontic.tools.events
  priority: must
  statement: "`events.subscribe`, `events.update`, `events.list`, `events.recent` and `events.unsubscribe` (`Ontic.Tools.Events`) ride with the grants of `watches.create`, `watches.list` and `watches.cancel`, since both wake their caller later. A session is shown them only while this Ontic has a service to subscribe to, or a linked machine that could have one, since a session reads its tools once at its start and that machine may answer later. They act on the caller's own chat, thread or worker and call `Ontic.Events`, which holds every rule. `events.list` answers the caller's subscriptions, those that ended in the last week with the reason, and each login it may use with the filters its service knows, also those of linked machines, each with its `machine` or why it cannot be asked. `events.subscribe` takes that `machine` (ontic.events.linked). The filter fields are flat arguments, and one that is no list of texts is refused and not dropped, because a wish without it would hear more. `events.update` changes the filter, mutes for `mute_hours` or ends after `end_in_hours`, each at most 90 days and 0 for not any more, and says when the change starts silent (ontic.events.update). `events.recent` answers what one of the caller's own subscriptions heard and what became of it, at most 50, each event quoted as a wake quotes it, so an outside author's text is left out."
- id: ontic.tools.thread_lifecycle
  priority: must
  statement: "Both bare thread ids and ids after `thread:` must be hyphenated UUIDs. A 16-byte key cannot mutate the thread with the matching raw id. A non-helper with thread.* can settle, unsettle, rename, archive and unarchive a local thread in its project, or its own standalone thread. Ontic checks the project before locking, locks both profiles before the thread row and rechecks the project and profile on the locked row. If the profile changed while waiting, Ontic releases the locks and retries once. An unchanged title keeps its source and creates no ledger change. The caller needs current access to both its original session domain and the thread domain. Personal profiles can manage Work threads. Rename rejects Unicode line breaks and NUL before trimming, including at either end. It screens the entire trimmed line before locking and saves it in full. Thread labels show the first 120 code points. Rename also screens the previous title before locking and redacts it in the audit record if the scan fails, flags it or the locked title differs. Settle preserves the session and its first settlement time. Same-project agents can archive project threads without being blocked by `unowned_session?`, while out-of-project callers and open side chats are still refused. `thread.archive` also takes the ref of a worker the calling agent started: it stops that worker (ontic.workers.stop) and answers the ref, title and archived. The caller needs the same access as for a thread, checked again under the workers lock, so a ref it did not start, one in a domain it cannot reach, or any ref from a revoked Personal session answers \"No thread in your project has that id.\" Archive ends the live session as finished and revokes its bearer in the same transaction, even when shutdown times out. Each mutation records old and new values and the calling agent, session and turn in the ledger. Archive serializes its commit with chat turn changes and releases the turn lock before waiting for shutdown. After commit the thread announces presence once and notifies open pages once, even if session shutdown outlasts the archive wait."
- id: ontic.tools.thread_tidy
  priority: must
  statement: "`thread.settle` and `thread.unsettle` (`Ontic.Threads.Tidy`) take one name in `thread`, many in `threads`, or both; a call with neither is refused. A session of kind chat with no project, read from its own row and never from the agent's name, reaches beyond ontic.tools.thread_lifecycle: any thread of this machine that is not archived, by its id or `thread:` and its id, and any agent's canonical chat (`Ontic.Agents.tuckable?/1`), by the agent's slug, its id or `chat:` and its id. It reaches only what `status.threads` lists for its domain, so a work caller gets no personal project's thread, no standalone thread on a personal login and no personal agent's chat. Helpers, workers and sessions of a project reach what they did before, and `thread.archive`, `thread.unarchive` and `thread.rename` reach no further for anyone. Whatever is out of reach, archived, plain or no chat answers \"No thread in your project has that id.\", as an unknown id does. A settle leaves alone what is pinned, what works, what waits for the owner (a hold they snoozed included), what stopped early, and what started a worker that is not done, read once for the whole call. A worker is not done while its start is queued, under way or failed, while it waits for the owner, while its session is live or stuck, and until it is stopped or has merged and rests; its starter need not have asked for word of it. The pin, for a settle, and the domain, for both, are asked again on the locked row, and one that moved out of reach meanwhile answers as an unknown id, never with its new name or a reason. That holds for every thread outside the caller's project and for every thread of a call with `threads`, but never for the caller's own thread. One name answers as ontic.tools.thread_lifecycle does, or the error with the reason. `threads` answers `settled` or `unsettled`, each with the name given and the title, and with the note \"had an unread reply\" where a settle put away a reply the owner had not read, and `left_alone`, each with the name given and one line on why; one left alone never stops the rest. Every change is in the ledger with the calling agent, session and turn. A settle ends no session or worker and cancels no watch, and an unsettle brings the row back."
- id: ontic.tools.threads_there
  priority: must
  statement: "`thread.settle`, `thread.unsettle`, `thread.rename`, `thread.archive` and `thread.unarchive` take a thread of another of the owner's machines, named `<machine>/<id>` or `<machine>:thread:<id>` (`Ontic.Tools.Thread.There`). One `POST /peer/v1/agent/threads/change` for each machine carries them with the caller's domain key, and that machine needs `may_start_here` for the caller's. It changes only a thread that the calling conversation opened there with `thread.open` (`Ontic.Threads.Opened`). It goes by what it recorded then: the brief names the machine that the key proved and the session, and the thread keeps the conversation, which a later session of it still names. Any other thread, one of a domain that the key or the link does not reach, and one that moved there meanwhile answer \"No thread in your project has that id.\", as an unknown id does. A settle leaves alone what is pinned, works, waits for the owner or started a worker that is not done, as ontic.tools.thread_tidy says, and an archive ends no session that another brief started. Each action sets a state, so a repeat changes nothing more. A machine that does not answer never stops the change of the others in `threads`. An Ontic without the route answers in words."
- id: ontic.tools.propose_project
  priority: must
  statement: "`thread.propose_project` (wire thread_propose_project, in the thread family) takes a project slug and a reason of at most 200 characters, stores the ask through `Ontic.Threads.Move.propose/4` and answers the proposal's id and \"Asked the owner. Wait for their answer before working in the repo.\"; a refusal answers its words and stores nothing."
- id: ontic.tools.pr
  priority: must
  statement: "`pr.watch`, `pr.unwatch` and `pr.status` let a session hand a GitHub pull request to Ontic's PR watcher (ontic.decision.pr_watcher) instead of polling it. Creation and renewal lock the calling session and its open chat thread before writing a PR watch. `pr.watch(number, repo?, wake_on?)` watches a PR for the calling session's own target, its project thread, else its chat agent's chat, else its worker's ticket. The repo, as owner/name or a GitHub URL that may also give the number, defaults to the session's own; workers may watch only their owned project or worktree repo (never historical watches), while threads and PMs may watch their own repo or any Ontic-tracked project repo in their same domain; a non-tracked repo, a repo in the other domain, or one whose domain has no GitHub account configured is refused with the reason and writes nothing. `wake_on` takes checks_failed, changes_requested, merge_conflict, checks_passed and approved: omitting it uses all five, while passing an explicit `[]` disables all five configurable transitions (threads and chat agents still receive merge and close notices; a worker receives them for a PR that is not its own, and a merge ends only that PR's watch). Watching a PR the target already watches renews that watch. `pr.unwatch(number, repo?)` stops only the caller's own active watch by ID under lock, refuses an explicitly blank or malformed `repo`, and refuses without stopping anything when more than one active watch matches `number` across different repos without `repo`. `pr.status(number?, repo?)` reads the active watches and those that ended in the last 7 days, a work session's only work repos', marking the caller's own, and answers enums, safe check/thread counts and completeness flags (`checks_total`, `checks_truncated`, `checks_capped`, `check_basis`, `review_threads_truncated`), draft/exact merge-state/auto-merge flags, times and Ontic's own summary, never a PR title, head branch, check name or URL, review or comment; it writes nothing and asks GitHub nothing. The chief of staff, without a project, holds `pr.status` alone of the family and gets the Pull requests page from it, by the page's own loader (`Ontic.Tools.PrBoard`): each open PR of this machine and of every linked one, with its machine, link, project, owners, state, checks, review, merge state and whether it is merged, never its title or head branch. The failing checks have names on this machine and a count on a linked one. PRs that ended in the last 7 days are counted, and listed, at most 50, with `ended` or a number. `not_current` names each linked machine that is out of reach, has sent nothing yet or runs an Ontic too old to send its PRs, with the reason and when it was last heard, and rows it sent before stay. A machine whose link is switched off is left out, as on the page. Every other agent reads this machine alone. The Triage PM and the worker template hold `pr.*`, an eval session lists only `pr.status`, and a version that grants `pr.watch` reads a house line telling it Ontic watches its PRs, so it never polls them."
- id: ontic.tools.watches
  priority: must
  statement: "`watches.create`, `watches.list` and `watches.cancel` let a session ask Ontic to wake it later instead of a shell loop or a harness schedule. Creation locks the live session and then its open chat thread through insertion so archive cancellation cannot miss the watch. A watch targets only the calling session's own place: its project thread, else its chat agent's chat, else its worker's ticket; a helper, extractor or eval session sets none. A create on a target that can take no run (its worker stopped, its thread archived; a merge or a removed worktree is no reason, ontic.workers.over_by_owner) is refused with the reason. A `timer` runs once after a positive `delay_seconds` and expires an hour after that run; an `interval` runs every `interval_seconds` (15 or more) until cancelled or an optional positive `max_runs` or `expires_in_seconds` limit, with opt-in `backoff` (`none`, `1.5x`, `2x`, or boolean `true`/`false`, defaulting to `none` so watches stay steady without `watches.check_in`), capped at `max_interval_seconds` (15 or more seconds, default 3600, never below the interval), so run 1 waits exactly the interval. The label, stop condition and dedupe key are screened through `Ontic.Secrets` before anything is written, and a finding or a scan with no verdict refuses the create. Under one advisory lock a create replaces the target's active watch with the same dedupe key and treats the workspace per-target limit (default 100) as an advisory threshold (logging a warning rather than blocking with a hold). It keeps the full label and stop condition, and writes the row and its first job in one transaction. Session rotation (`:handed_off`) preserves active watches and PR watches. The table checks positive run limits and the interval floor. For watches with backoff enabled, `watches.check_in` reports changed or quiet (a missing report counts as quiet, doubling the wait past the quiet threshold up to `max_interval_seconds`, and `changed` restoring the interval). `watches.list` reads the active watches, a work session's only work-domain ones, marking the caller's own; `watches.cancel` ends only the caller's own, and a chat of the Operator (`Ontic.Operator`) ends any that it lists. The agent that such a watch wakes gets a message that says who ended it, and the answer says when nobody was there or it could not be sent."
- id: ontic.tools.show_image
  priority: must
  statement: "The thread.* grant includes thread.show_image. It copies a validated image into the calling thread and domain. It checks the given path and its real path with the same secret-path rule as thread.show_file. In a session that reads work it refuses a personal file, also through a link (`Ontic.Messages.Files.closed?/2`, which decision cards use too). A file of the session's own project or one that came to its thread still opens. The same holds for the reference images of media.generate_image. The result gives the inline image, its caption and the `link` a reply can name it by, and asks the agent to avoid describing it again."
- id: ontic.tools.image_gen_setting
  priority: must
  statement: "The owner sets where agents make images in the row Pictures of Which model does what (ontic.house.req.settings_card), for each domain: Automatic (the default), Off, or one enabled, installed Codex or Grok login that is not marked with the other domain (`Ontic.ImageGen`, job pictures in job_models). Each save is one ledger change. Nobody can choose the picture model, so a pick names the program's own. Antigravity is never offered, since headless `agy -p` cannot limit its tools without auto-approving every one. Automatic runs on the first such profile in harness order Codex, Grok, a profile of the thread's own domain first. It skips disabled profiles and leaves a personal thread off a work profile while the machine has another login of any tool (`Ontic.Domains.serves?/2`). A pick whose login is off, signed out, gone or marked with the other domain since stays saved, Automatic runs and the row says why. The one login for both domains that a machine had before stays for the domain of its login, for both when that has no mark, and the other domain starts on Automatic. Off stays Off for both."
- id: ontic.tools.generate_image
  priority: must
  statement: "`media.generate_image` (`Ontic.Tools.Media`) rides with `thread.show_image`'s grant and is listed only while the calling thread's domain resolves an image backend. It takes `prompt` (required), up to 4 `reference_images` (each passing `thread.show_image`'s secret-path rule on the path as given and its real path before anything runs), `aspect_ratio`, `transparent_background`, `caption` and `show` (default true). It runs one headless single-turn generation on the backend's own subscription with no API key of Ontic's (`Ontic.ImageGen.Runner`: Codex `exec` with image_generation, Grok `-p` with image_gen and image_edit). The run reaches no MCP server, Ontic's or the profile's: Codex skips the profile's `config.toml` and turns apps off, and Grok denies every MCP tool and runs with every secret-env name unset. It takes only an image the run saved in its own folder, an image file its output names that lies under the profile's home and changed during the run, the one Codex kept there for the run's own thread, or Codex's inline result, and its folder is removed when it ends. It stores the image in `Ontic.Attachments` for the thread's scope, and answers its path and caption, with the image itself, shown once in the thread, unless `show` is false. The turn's end links it as an artifact node named by its caption. With no backend a call is refused in words and nothing runs."
- id: ontic.tools.agent_messages
  priority: must
  statement: "`messages.send` takes a recipient and text. `messages.reply` takes text and addresses the agent whose message the running turn read (ontic.tools.reply_to_asker). A granted caller can use either in any permission mode. Both answer with the message id, recipient name and session id, and what delivery did. A message to a recipient in the other domain goes at once like any other (ontic.domains.req.cross_domain_notice). Blank text fails before resolving a recipient. A recipient resolves as a session id, then a project thread's id (its live session, else a start in that thread, which resumes its newest session), then a worker's ticket, then an agent by slug or id, then an agent by exact name and a project's lead by the project's slug or by the title of the thread that leads it (`Ontic.Projects.Lead.called/1`), any case. Several agents with that name answer before a title is tried. A name that finds a lead and also another agent, lead or open thread with that title goes to none of them: \"Several go by <to>: <id (agent in project); ...>. Pass one of these ids.\" It lists only what the sender may see, and a lead they may not see changes no answer. Over a link that serves one domain it says \"leads project\" or \"in project\" in place of the agent's name. Several agents alone are listed by their slugs. A lead with no title of its own goes by its project alone. A work sender finds no lead of a personal project this way. A message sent on this machine that names no agent then tries the stored title of an open thread, trimmed and in any case, among the threads the sender's domain sees by the rule `status.threads` applies (ontic.tools.status_threads), so an untitled thread never matches. One match goes to that thread as its id would. Several answer \"Several threads are titled <to>: <thread id with agent in project; ...>. Pass a thread id from status.threads.\" None answers one sentence whether or not a thread in the other domain bears the title: \"No visible agent, thread, or session goes by <to>. Call status.threads to search visible threads, or ask the owner for the thread id if it lives in the other domain.\" A thread id still resolves across domains. A message from another machine (ontic.tools.remote_messages) resolves by no title but a lead's and answers \"No agent or session goes by <to>.\" when nothing matches. A message to an ended chat session of a project thread resumes it in that thread or goes to that thread's live session, never to the PM's canonical chat. An archived thread takes no message, and the answer says so: \"<agent>'s chat could not start: its thread is archived.\""
- id: ontic.tools.mcp_on_agent_endpoint
  priority: must
  statement: "`POST /mcp` on the agent endpoint (127.0.0.1:4849) accepts MCP JSON-RPC over streamable HTTP and answers `initialize`, `tools/list` and `tools/call`. The MCP parser allows 48 MiB plus 64 KiB for an 8 MiB widget expanded by JSON Unicode escapes and its RPC envelope. HTML validation limits the decoded widget to 8 MiB. A notification gets 202 with no body, and `tools/call` runs through `Ontic.Tools.call/3`. `GET /mcp` on the agent endpoint answers 405. The browser endpoint (127.0.0.1:4848) answers 404 to `GET /mcp` and `POST /mcp`, with or without a valid bearer or a signed-in cookie, and runs no tool. A tool argument sent as JSON null or a blank string counts as absent, except on a field that can be cleared, such as a project's workdir, where it clears the field. A time given to the whole second, such as 2026-12-04T09:00:00Z for valid_from or a source's observed_at, is stored as that time, so no argument value turns a call into a server error. An `initialize` whose params are not an object gets a JSON-RPC invalid params error, and an empty batch gets one invalid request error."
- id: ontic.tools.bearer_required
  priority: must
  statement: "A request to `/mcp` runs only when its `Authorization: Bearer` token hashes to an `mcp_tokens` row whose `revoked_at` is null. A token has no expiry of its own: it stays valid for its whole session, however long a worker runs, and the session's end revokes it. A missing, unknown or revoked token gets 401 and runs no tool, and a signed-in browser cookie never stands in for the bearer."
- id: ontic.tools.tokens_stored_hashed
  priority: must
  statement: "Issuing an MCP token for a session returns the plaintext token once. `mcp_tokens` keeps only its hash with the session id, and no row of any table and no log line holds the plaintext."
- id: ontic.tools.list_is_the_grant
  priority: must
  statement: "`tools/list` returns exactly the tools granted by the agent version the session runs and those every agent holds (ontic.helpers.any_agent), each named `<family>.<tool>` inside Ontic and listed under its wire name (ontic.tools.wire_names), less `media.generate_image` while the session's thread has no image backend (ontic.tools.generate_image). Only a project lead’s canonical chat with PM commitments enabled can list and offer workers.propose. It never dispatches work. Only that lead’s canonical chat sees the revision parameter on workers.start. Only an explicit patch.apply grant lists or runs the worker patch broker. Neither workers.* nor patch.* grants it. A local.<server>_<tool> grant only lists and runs a read the operator approved for the session domain. Only the exact local.<server>_<tool> and local_<server>_<tool> spellings invoke that read. Local mounts never appear in evals or side chats. An eval session runs its version narrowed to the read tools among those grants (`Ontic.Evals.ToolSet`, ontic.visibility.eval_tools_read_only). A `tools/call` for a tool that version does not grant, or for a name Ontic does not serve, returns a JSON-RPC error naming the tool and runs nothing: no changes row, no bw command, no mcpd request."
- id: ontic.tools.wire_names
  priority: must
  statement: "`tools/list` serves each tool under its wire name, its dotted name with the dot made an underscore (`ontology_search` for `ontology.search`, `Ontic.Tools.wire_name/1`). Every wire name matches ^[a-zA-Z0-9_-]{1,64}$, which Antigravity checks and Claude already applied, so every harness lists every Ontic tool, and no two tools share one. A `tools/call` by the wire name or by the dotted name runs the same dotted tool, since a stored turn or a harness that kept the dot may still send it. Grants, the gate, holds, the thread and the specs name tools by the dotted name. Everything Ontic writes for an agent names a tool Ontic serves by its wire name and leaves other dotted words alone (`Ontic.Tools.wire_text/1`): tool descriptions and their input schemas' descriptions, a tool's error text, the launch instructions (the definition's own included), the house lines, the context block and a helper's brief. The thread reads a call by either name, stored or new, as the same tool."
- id: ontic.tools.same_tools_every_harness
  priority: must
  statement: "For one agent version, `tools/list` returns the same names, descriptions and input schemas whether the session runs on Claude, Codex, Antigravity or Grok, so a harness swap changes no tool the agent sees. Every harness sees the same fallback lists for `helpers.ask` and `helpers.council`. The ask schema encourages a short optional topic to distinguish helpers in the sidebar and explains the model and effort fallback. Council requires its topic. Their schemas explain that the selected profile can offer other models, its first visible model takes precedence over the fallback and the chosen model determines which effort levels apply."
- id: ontic.tools.memory
  priority: must
  statement: "Every agent has `remember` and `recall`, whatever its version grants. `remember` takes one sentence, its kind (decision, rule or trap) and why, and may name the ref it replaces and another project the session can see. `recall` takes a question and answers with plain sentences and their refs, and with a note when nothing fits. Both work without a project. When a sentence would replace what the owner wrote or confirmed, nothing is saved and the answer says to propose it in the chat. An eval session and a side chat have `recall` only, and an extractor has neither."
- id: ontic.tools.look_grant
  priority: must
  statement: "No session lists or runs `look.propose`. `look.set_tokens` appears only in sessions whose agent version grants it. The seeded chief of staff holds it; the seeded Triage PM, Worker template and Backfill extractor do not."
- id: ontic.tools.owner_fields_held
  priority: must
  statement: "When an agent calls `projects.update` to move a project's domain from personal to work, or changes a profile's domain, the tool answers with the ref of a new `field_change` hold and its pending item, and the value stays as it was until the owner approves. An agent's `agents.update` that changes an agent's permission, profile, tools or mcpd mounts, including a grant of `look.set_tokens`, writes the new version at once and answers with that version and the ref of its `agent_changed` pending item, which offers Restore. `projects.create` called by an agent creates the project in the personal domain, or in the work domain on a host that serves work only, whatever domain the call names, and makes its PM (`Ontic.Projects.Lead.ensure/3`), in Ask me when the calling agent is. The answer names the PM, or says why there is none; the project stays either way."
- id: ontic.tools.writes_attributed_to_turn
  priority: must
  statement: "Every write a tool makes to an audited table commits through `Ontic.Ledger.transact/3` with the actor `{:agent, agent_id, session_id, turn}` of the calling session and its current turn. A fact written by `ontology.assert` or `ontology.replace` carries a `harness_turn` source whose locator names that session and turn, whether or not the agent passed sources of its own. Each entry in `sources` accepts either a domain-visible stored `source_id` (as returned by `ontology.explain` and `sources.refresh`) or a `kind` and non-blank `locator`. Such a write and `ontology.link_artifact` run every check that can refuse them (including `Ontic.Ontology.evidence_ok?/3` on confirmed facts) before they create a node on the way, so a refused call leaves no node behind. They open no transaction of their own, so each node and fact screens its text before its own ledger transaction opens. A tool's answer names only the fields its own writes stored redacted or unscreened, and `projects.update` answers the pending item its own change opened, so parallel calls in one turn never mix their notices or item ids."
- id: ontic.tools.projects_list
  priority: must
  statement: "`projects.list` lists the projects the session's scope can see, oldest first, each with its slug, name, description when it has one (ontic.house.req.descriptions_shown), kind, domain, repo key, working folder, lead agent's slug and rail pin, as materialized. `projects.create` and `projects.update` take a description, stored as the agent's. With `include_unopened_repos` it adds the catalog repos no project tracks after them, as not materialized; a work session gets only work projects and work repos. An optional `query` keeps rows whose name, slug, repo key or folder name holds it, ignoring case, and `limit` (default 50, at most 100) caps the rows, with `more` counting the rest. The Triage PM holds it as a seeded grant, and a deployed one gains it once."
- id: ontic.tools.report_groups_turn
  priority: must
  statement: "In the session project, ontology.assert can record a provisional inference or a delegated decision by the lead or a worker with a rationale. Both cite the agent turn. Agreements stay out of reports. A turn that wrote only agreements opens no report item. A turn without assertions can still report a summary such as worker progress. `ontology.report` writes one open pending item of kind report for the calling turn. Its refs list every fact that turn wrote, by assert or by replace, and no fact written in another turn or session."
- id: ontic.tools.agent_definition_read
  priority: must
  statement: "`agents.get` answers an agent's current definition whole: instructions, tools, skills, mcpd mounts, harness, model, profile, permission, the Host saved for it (`host`, null for none), and which of the tools every agent has are switched off. An answer over a link leaves the Host out, since it can name a third machine, and says so in `left_out`. `agents.update` replaces each list and text it is given, so an agent reads them first. It belongs to the agents family, so only an agent that may change agents holds it."
- id: ontic.tools.reads_scoped
  priority: must
  statement: "No tool returns a retired fact value to an agent. Outside its own project a session whose domain is work never receives a personal-domain fact or node from any tool, and a session on a personal profile, or the chief of staff on any profile, receives both domains. `status.agents` and the agents family give a work session no agent that is personal by its project, the project it leads or its login, but for its own project's and Ontic's own definitions with no project (`Ontic.Agents.Seeds.built_in?/1`): the chief of staff, the Operator, plain chat, the Worker, Helper and Project manager templates and the extractor. A status result shows a change about facts or nodes (one that wrote them, or wrote a source link, conflict or pending item naming facts) by the facts and nodes of those that still stand, never its reason, and a pending item about a fact that no longer stands without its summary, since either text can quote a retired value or name. A work session gets no change or pending item about a fact or node outside its domain, whatever project its rows sit in. `status.project` counts only the standing facts and the open items the session can see, so a fact whose subject or object node is retired is not standing."
- id: ontic.tools.visibility_sweep_clean
  priority: must
  statement: "With three canaries seeded (a fact corrected away from the value CANARY-CORRECTED, an eval question holding CANARY-EVAL, and a fake token in an archive fixture), calling every tool of every seeded definition with generated arguments returns no response that contains a canary. When one does, the sweep fails and names the tool and the canary."
- id: ontic.tools.served_refs_recorded
  priority: must
  statement: "The tool writes served refs and citation evidence in one transaction. Every ref of a fact the calling session can see in a successful tool result returned over `/mcp`, including a granted local MCP read, is recorded against that session and its current turn before the result goes back, once per session, turn and ref, however many refs the result holds, in `served_refs`, which `Ontic.Tools.served_refs/2` reads back. A refusal records no ref, and neither does a ref of a retired fact or of a fact outside the session's domain. A ref served only to another session is never recorded for this one. Two machines can give different facts the same ref, so nothing that another machine wrote is searched for refs: neither `linked_machines` of `recall` nor an answer that comes from another `instance`."
- id: ontic.tools.uncited_turn_marked
  priority: must
  statement: "Eval turns keep all raw markers for grading and recovery. For other turns, `Ontic.Turns.check/3` records against that turn the distinct refs from the brief or structured tool results that its answer cites with `[[f-...]]` markers, and marks the turn uncited exactly when the turn was served at least one fact ref and its answer carries no credited marker. A turn served no fact ref is never marked uncited. The session broadcasts the refs and the mark as the turn's report; no answer text is stored."
- id: ontic.tools.status_deterministic
  priority: must
  statement: "Status history resolves local agent actors by slug or hyphenated UUID, including 16-byte slugs and uppercase UUIDs. The status tools (waiting, agents, workers, sessions, threads, since, project) answer from the database and local process state only. A call starts no session, makes no harness or model call and writes no row, and two calls over unchanged state with the same `now` return equal results. Each answers as of its `now`, so a session that started after it is not a worker yet. The one status call that leaves this machine is `status.threads` naming another machine's `instance`: one GET through `Ontic.Fleet.AgentRpc`, whose answer it passes on."
- id: ontic.tools.status_sessions
  priority: must
  statement: "`status.sessions` answers `live`, every session not ended, and `ended`, those that ended in the last 24 hours, newest end first with ties by id, plus `total_live`, `total_ended` and `truncated`. Optional `q` keeps sessions whose title, agent name or slug, project slug or ticket holds it in any case; `status` is all (the default), live or ended, and the list it leaves out comes back empty with a total of 0; `project` and `agent` (slug or id) keep one project's or agent's sessions, and one the caller cannot see answers \"Unknown project <key>.\" or \"Unknown agent <key>.\" as one that does not exist would; `limit` (1 to 50, default 50) caps only `ended`. Each row names its agent, agent slug, project slug and thread id where it has them, read in the same query, and a `title`: its thread's label when it runs in a thread, else its worker's title, else none, so a side chat, helper or eval never reads as its agent's canonical chat. An ended row says in `can_go_on` how it can go on (`Ontic.Tools.Status.GoOn`): resume, sign in (its login ran out), after the limit resets (`limit_resets_at`), waits for the owner (a hold waits in its thread or worker), went on already (a newer session of the same thread or worker), or no (its harness has the conversation no more, its login is switched off, or it is no chat, worker or helper)."
- id: ontic.tools.status_usage
  priority: must
  statement: "`status.usage` (`Ontic.Tools.Status.Limits`) answers how full each login's limits are, from the measurement the Usage page reads: harness, login, domain, `checked_at`, and per window its name, state, `used_percent` and `resets_at`. `not_read` names the harnesses that could not be measured. It names no account, cost or token count. A work session sees no login of the personal domain. To another machine a login goes only when it is marked with the domain the link or the key is for, so one that nobody marked goes over a link with both domains alone. Then `only_marked` names that domain in every answer, whatever is left out, and an error goes without its words."
- id: ontic.tools.status_machine
  priority: must
  statement: "`status.machine` (`Ontic.Tools.Status.Machine`) answers how this machine is and changes nothing: `runs`, the build that runs; `updates`, with the build that waits and why, from what the updater last said, or from Ontic's own check on a machine without an updater; `health`, the fields of /healthz without the report of the logins; and `mcpd`, whether it is switched off, whether its list could be read and when, and each mount with the logins it serves, null for all. No tool approves or starts an update. A work session hears of no mount that serves personal logins alone and of no personal login on another one, and on a machine for both domains it does not hear the updater's words that count the sessions it waits for."
- id: ontic.tools.operator_address
  priority: must
  statement: "`status.instances` gives with each machine `operator`, the address of its Operator as `messages.send` takes it, when a message of the calling session gets there, and leaves it out otherwise. The session's own messages must be able to leave over the link (`Ontic.Messages.to_operator?/2`), as every personal agent's can over a link for work only (ontic.domains.req.operator_messages). The other machine says in its snapshot which address its Operator has (`capabilities.operator`), and over a link for one domain only when a message of that domain reaches it (`Ontic.Messages.operator_for/1`). A machine that only connects here has no snapshot here and names the address by the same rule when it opens its stream (ontic.platform.open_line), unless agents here may not write there. An older Ontic says nothing, so its row has none."
- id: ontic.tools.machine_switches
  priority: must
  statement: "`machine.switches` (`Ontic.Tools.Machine`, `Ontic.Instances.Switches`) reads and sets the switches for terminals of a machine on /instances: `terminals` (ontic.terminals.switch), and of its link to the machine in `link` `allow_terminals` (ontic.platform.peer_links). The lead of a project, the chief of staff and the Operator have it, in a chat, and its description tells them to set something only when the owner asked. No other agent sees it, and a call of one is refused. Without a switch it changes nothing. It answers `changed`, a sentence for each switch that is another one now, and how both stand. Every change stands in the history under the agent. Terminals over a link go off on any link, and on only where that machine may start work here or manages this one. Elsewhere that is a new right, so the tool says where the owner ticks the box. A yes stores none, so it goes with that right. While an agent that asks may not start a free one (ontic.workers.keeps_ask), no agent turns either on, here or from a linked machine, and turning them off stays. What can be known is checked before the first change. With `instance` it acts on that machine (ontic.tools.acts_elsewhere), which refuses unless its entry for the caller's says that it manages it, and which names to a work session, or over a link for one domain, only the links of that domain. It sets no key, no domain and no link, and ends no machine."
- id: ontic.tools.acts_elsewhere
  priority: must
  statement: "`bw.create`, `bw.update`, `bw.label`, `bw.comment`, `bw.close`, `bw.reopen`, `bw.dep` and `machine.switches` take an optional `instance`. Naming another machine, they act there (`Ontic.Tools.Status.Elsewhere.act/5`) with one POST at `/peer/v1/agent/tools/<tool>` and the caller's domain key, and that machine needs `may_start_here` for the caller's. A link for the other domain alone sends nothing, where a read may borrow its key. `Ontic.Tools.ForLink.Acts` has the whole list of tools that act so. The answer is what the tool gives there, with its machine as `instance`. The caller reaches only the boards that `bw.list` names it there: those on that machine's list, in the domain of its key, and over a link for one domain only those of that domain. Any other board answers in the same words, whether it exists or not, and puts no Add this board item in front of the owner. `bw.create` names its board, and the others find the board that has the ticket. A comment carries the machine and the agent that wrote it. Each call has an id of its own. When no answer comes back it is sent once more with the same id, and that machine does it once and answers what it did (`Ontic.Fleet.Once`, which keeps the ids for a week). When it stopped in between, or no answer comes the second time either, the caller reads that it may have been done and should look first. A ticket opened on another machine is not kept as one that the session opened here. An Ontic without the route answers in words."
- id: ontic.tools.reads_elsewhere
  priority: must
  statement: "`projects.list`, `status.project`, `status.agents`, `agents.get`, `recall`, `bw.list`, `bw.show`, `bw.history`, `pr.status`, `flows.status`, `watches.list`, `routines.list`, `routines.read`, `status.machine`, `logs.files`, `logs.read`, `status.since` and `shared.list` take an optional `instance`. Naming another machine, they read it there (`Ontic.Tools.Status.Elsewhere.read/5`) with one GET at `/peer/v1/agent/tools/<tool>` and the caller's domain key, or over the stream that machine holds open, and write nothing. `Ontic.Tools.ForLink` has the whole list of tools that answer so and what each tells. The answer names its machine as `instance` and says when it was read in `read_at`, and the path of a project leads there from here. It never names a third machine: `led_elsewhere` says that the PM of a project runs on another one. Over a link for one domain only what is known to be of that domain goes out. An agent goes by its own project and those it leads, and only without one by its login, and Ontic's own agents stay out. A login of the other domain and what only it reaches (its own servers, an mcpd mount) are left out. A project of the other domain that the owner opened to the link (ontic.access.req.shared_project) has `shared` true and tells its slug, name, domain and lead, and its agents their slug, name, kind and project. What stays closed answers as what is not there. `recall` there reads the project of that slug, or every one the caller may read, up to 30 sentences, each whole and without its ref, with the note for what does not fit and `more` when there are more. An eval asks no other machine. The tickets there are those of the boards of the domain, as bw gives them on that machine. A board goes by the path that `bw.list` names there, and `bw.show` and `bw.history` find the board of a ticket without one. A ticket is told as not there only when bw says so on each board. When a board cannot be read, the answer says that the ticket may exist, with the board and the reason, or without them over a link for one domain. What runs there is told for the whole machine, since the caller has no thread there: the pull requests it watches with the names of the failing checks, its flows, its timers and its routines. The words of a prompt, and the script, instruction, folder and environment of a command, stay on their machine, which also takes the secrets and the login tokens of browsers out of a log before it sends it, and sends nothing of one it could not check. `status.machine` there names in `reads` the tools that answer so. Over a link for one domain it tells the mounts and logins of that domain and how each health field is without its reason. No line of Ontic's own log says of which domain it is, so `logs.files` and `logs.read` answer only a personal caller over a link for both, and refuse the others in the same words whatever the machine holds. `status.since` tells over a link for one domain only the changes whose every row is in a project of it, and neither an agent whose own project the link may not see nor a third machine by name. `shared.list` names the documents of a project and who wrote them, without a path. A machine that is out of reach, may not be asked or runs an Ontic without the route answers in words, never as an empty list."
- id: ontic.tools.status_elsewhere
  priority: must
  statement: "`status.waiting`, `status.workers`, `status.sessions` and `status.usage` take an optional `instance`. Naming another machine, they read it with one GET through `Ontic.Fleet.AgentRpc` (`Ontic.Tools.Status.Elsewhere`) at `/peer/v1/agent/waiting`, `/worker-sessions`, `/sessions` and `/usage`, with the caller's domain key as `status.threads` does, and write nothing. The answer is what the tool gives there (`Ontic.Tools.Status.for_link/4`), with `instance` and `read_at`, when it was read, which `status.threads` and `conversations.read` give for another machine too. The path of a session leads there from here. A machine that is out of reach and one on an Ontic without the route answer in words, never as an empty list. Over a link for one domain only what is known to be of that domain goes out, by the rules of `OnticWeb.Peer.Scope`: a session by its own domain, a waiting thing as on Home over that link, so none between the two domains, and no count of uncited turns. A session of the link's domain that runs on a login of the other one, or of an agent whose own project the link may not see, goes without that name."
- id: ontic.tools.status_threads
  priority: must
  statement: "`status.threads` lists the threads the owner's sidebar holds as of `now`: each chat agent's canonical chat, each open project or standalone thread, and each worker whose newest session runs, ended stuck or has a pending hold (a cleanly ended one never shows), each with `to` (the handle messages.send takes: the thread id, the agent's slug or the ticket), `kind` (chat, project_thread, standalone_thread or worker), `description` (a thread's, when it has one, ontic.house.req.descriptions_shown), `title` (`Ontic.Threads.label/2` for a thread, so an untitled standalone one reads New thread; the agent's name for a canonical chat; the worker's title else its ticket), agent name and slug, project slug, thread id, `session_id` (the newest chat session, any status), `status` (its presence, `Ontic.Agents.Presence.of/2` over that session and the pending holds opened by `now`), `settled` (`Ontic.Threads.tucked?/3` at `now`, `Ontic.Agents.tucked?/3` for a canonical chat), `snoozed_until`, `worktree_branch`, `group` (read once from `Ontic.ThreadGroups.list/1`) and `last_active_at`, with fields that have no value left out. Every query is bounded by `inserted_at <= now`. Waiting, working and stuck threads come first, then by `last_active_at` newest first, ties by `to`. A work caller sees only work threads: a canonical chat in its agent's project's domain, else the domain of the project it leads, else its current profile's; a project thread in its project's domain; a standalone thread in its profile's (a profile with no row is work); a worker in its session's project's domain, else its session's. That rule runs before any filter and before `total` is counted, so no answer counts a hidden thread. Over a link that serves one domain the threads and workers of a project the owner opened to it are there too (ontic.access.req.shared_project), a thread or worker reads waiting only for an item that the link may see (`OnticWeb.Peer.Scope.unseen/1`), and `group` stands only for a group whose every member is known to be of the link's domain. `q` keeps rows whose title, agent name or slug, project slug, ticket or branch holds it in any case; `status` active (the default) keeps rows not settled, so a snooze already past counts as active and a waiting or stuck thread is never settled, settled keeps the settled ones and all keeps both; archived threads never show. `project` and `agent` resolve as in ontic.tools.status_sessions, a hidden one answering as an unknown one. `limit` is 1 to 50, default 20, and the answer carries `instance` (this machine's name), `total` and `truncated`. Naming another machine's `instance` sends `GET /peer/v1/agent/threads` with the caller's domain key (a personal caller may use a work-only peer's work key; a work caller and a personal-only peer answer \"<peer> holds only personal threads, which a work session cannot list.\" and send nothing), and that route answers the same list for the key's domain at its own now. The caller names each row's `to` `<instance>/<to>` with the peers.json name it asked for and sets `instance` to it. A peer whose Ontic lacks the route answers \"<peer> runs an Ontic without that request yet. Update it there.\" Every agent granted `status.*` holds it; side chats and evals do not (ontic.tools.side_chat_reads)."
- id: ontic.tools.waiting_counts_own_items
  priority: must
  statement: "`status.waiting` counts only what waits in Ontic's `pending_items` and `holds`, each waiting thing once, so a hold and its own hold pending item count as one. A caller that reads work gets what waits in work projects, and of what has no project only what is known to be of work, by the rule of a question about a card (`Ontic.Cards.Place.domains/1`): its session's domain, for Ontic's own agents their login's, and for what nobody raised the domain of a machine that serves one alone. A message between the domains and a hold that cites a personal fact stay out. For a question, either form shows the first question from the visible hold’s screened payload and the count of further questions in a single-line preview capped at 200 characters. The preview reserves space for the count before shortening the first question. mcpd cards, Slack mentions and bw tickets never count. It returns how many are older than 3 days as of `now` as `older_than_3_days`, broken down by kind as `old_by_kind`, and sets `backlog` when that number is above 20. Home's lead line reads the same answer through `Ontic.Tools.Status.waiting/1` with the owner's context (`Ontic.Tools.Status.owner/1`), so the chief and home never disagree."
- id: ontic.tools.waiting_names_uncited_harnesses
  priority: must
  statement: "`status.waiting` returns the number of turns of the last 7 days marked uncited per harness as `uncited`, with the window as `uncited_days`, a map from each harness whose number is above zero to that number. A harness with no uncited turn is not named."
- id: ontic.tools.bw_configured_boards
  priority: must
  statement: "bw tools act only on boards in Ontic's configured board list, never on boards found through the bw registry. Without a board they act on the one of the session's project that has the ticket, else on its first. When there is none, the error says so, names the configured boards the session may use and where the owner links one: the project's Board tab, Link board. Each bw command they run carries `-C` with a listed board's path. A call naming any other board returns an error naming that board, runs no bw command, and opens one pending item for that board, at most one while it stays open, whose object offers Add this board and Skip. An agent whose request the owner skipped opens no further item for that board, and reads that they skipped it. The proposal records the requested domain and offers Add as work and Add as personal. The owner's choice (`Ontic.Bw.add_board/3`) writes the board and its domain, then settles the item in the same change. Work profiles can retry after they add a work board. Close and reopen have dedicated commands, and add and remove dependencies are idempotent. When bw.label adds a configured owner label, an optional nonblank reason posts one attributed Decision request comment on the ticket. A comment failure reports that the labels changed. Board mutations and sync run one at a time per board, concurrent sync callers share the result, and a transient ref or pack error gets one retry. A source that failed on such a board offers the same add on its own row: `Ontic.Bw.add_board_path/2` takes the board's path instead of the item, writes the same change and settles the board's open item (`Ontic.Bw.add_board_item/1`), and writes nothing for a board already listed; `Ontic.Bw.add_board_path/4` with `watch_on_home: false` adds a board agents read whose labeled tickets stay off Home; `Ontic.Bw.unlisted?/1` names a board it can add. Only a bw board can be added: `Ontic.Bw.board?/1` holds for a path inside a git work tree whose repository has a local beadwork branch, the two things bw needs, and reads files through `Ontic.Ops.Disk` without running a command, since an agent can name a folder macOS holds (ontic.platform.reads_never_stall). A read that is refused or stalls makes the path no board, answered at once once Disk holds that folder, and the error names the file it could not read and why. A call naming a path that is not a bw board returns 'No bw board at <path>: <what it lacks>.', runs no bw command and opens no item; `add_board/2` and `add_board_path/2` refuse it with that error; `unlisted?/1` is false for it; and `sources.propose_list` refuses a bw source naming it, with an error that names the path and the configured boards. The configured list is `config :ontic, Ontic.Bw, boards:` plus the boards the owner added that are still bw boards (`Ontic.Bw.boards/0`), so an added row whose path is not a bw board stays in bw_boards and reaches no reader, and `bw.list` with no board names them. Worker ticket discovery checks visibility before reading saved refs. Only genuine absence skips a missing branch; symlinked, non-regular or unreadable ref metadata and malformed packed references return a read error and stop discovery in the selected scope. The backfill's read of a board (`Ontic.Sources.Fetch.bw/2`) goes through the same list, and with `since` it keeps only tickets updated after it, leaving out one that names no time, so a refresh never reads that ticket again (ontic.repo_backfill.source_refresh)."
- id: ontic.tools.bw_links_from_bw_url
  priority: must
  statement: "Starter releases run the packaged Beadwork executable without looking for a personal link helper. Legacy hosts resolve the wrapper, stock executable and bw-url once per VM. Beadwork and its link helper run without inherited Git overrides. A bw tool result reports what bw returned after the command ran. The list tool returns at most 50 rows with descriptions excerpted to 200 characters, and resolves links only for those rows. List summaries reuse bw-url results until the board head advances or an Ontic sync runs. Backfill reads full descriptions and comments, including closed tickets, with no link lookups. Backfill cites each ticket by instance, board UUID and ticket id. A ticket link is the single HTTP or HTTPS URL that `bw-url` printed successfully for that ticket. Reject malformed output and embedded credentials. When `bw-url` exits 3, the result carries the bare ticket id and no link. No link is assembled by hand. A bw command still running at the CLI timeout is stopped with every process it started, and the call answers that it did not finish; a bw command that cannot run answers an error, never a crash. A bw-url still running at the CLI timeout is stopped the same way, and like one that cannot run it leaves the bare ticket id and no link. bw runs with `BW_CONFIG=/dev/null` unless the CLI's env names another config, so no command reads the bw registry: a registered repo under ~/Documents made every bw command under launchd block until its timeout. If the caller exits while bw or bw-url is still running, the CLI stops the OS process group."
- id: ontic.tools.mcpd_client_reads_only
  priority: must
  statement: "`Ontic.Mcpd.Client.call/3` sends `tools/call` to mcpd as client ontic, with `X-Mcpd-Client: ontic`, only for tools on its read list. A read on the jira mount also sends `X-Mcpd-Profile` with `Ontic.Mcpd.Client.work_profile/0` (ontic.domains.req.jira_work_only), and a read on any other mount sends no profile. A call for any other tool returns an error and sends no request, so no tool in this subject sends an outbound message. Ontic authenticates every MCP request from the BEAM with `X-Mcpd-Ontic-Auth` derived from ontic.key. The HTTP client sends no process ID."
- id: ontic.tools.mcpd_token_never_logged
  priority: must
  statement: "The mcpd client token comes from the `token` file in mcpd's config dir (~/.config/mcpd on homebox), the one file a session's mcpd mounts take it from too, and leaves Ontic only in mcpd request headers. It and the BEAM credential stay out of logs, errors and stored tool data."
- id: ontic.tools.jira_fetch_reuses_mcp_session
  priority: must
  statement: "One Jira filter fetch initializes one mcpd session, then uses it for the search and each issue read. A standalone issue read can still run by itself."
- id: ontic.tools.mcpd_never_live_in_tests
  priority: must
  statement: "In the test environment, `Ontic.Mcpd.Client` refuses a base URL on port 7425 with an error and opens no connection, so a test reaches only a Req.Test stub replaying stage M's goldens or a scratch mcpd on a free port."
- id: ontic.tools.conversations_read
  priority: must
  statement: "`conversations.read`, the one tool `Ontic.Tools.Conversations.tools/0` lists, reads a past session from the one file its pointer resolves to under the pointer's home, named for that session's own id. It supports Claude's session JSONL, Codex's rollout, Antigravity's SQLite database and Grok's updates JSONL. It returns transcript text as stored, unredacted (ontic.decision.raw_transcripts), leaves out a skill Claude loaded and a summary it wrote for itself, and names in `from` who wrote a user message that the owner did not type (ontic.house.req.only_typed_words). Antigravity and Grok return string roles and flatten each tool call to `[called <name>]`, including calls in turns with no reply text. A missing, relative or otherwise unusable pointer returns an error naming the problem. A pointer that resolves to no file says the harness no longer has the session. A store read failure returns a readable error, and a pointer whose harness has no reader returns an error naming the harness. On its own machine a session reads every session of its own project on any login, as long as that session's thread still belongs there. Outside its project, a work-domain session asking for a personal-domain session, or for a session whose thread has since moved into the personal domain (`Ontic.Threads.domain/1`), gets a refusal before the reader opens the transcript. The JSON result keeps its newest messages within 40,000 bytes. An oversized newest message keeps its start and carries `cut: true`. A complete read reports `earlier_left_out`. Claude and Codex read backward, count earlier messages exactly for files up to 4 MiB and report `truncated` and `omitted_bytes` when a larger read stops early. Antigravity and Grok read by turn and report `truncated` when older pages remain after the budget fills."
- id: ontic.tools.logs_read_only
  priority: must
  statement: "`logs.files` and `logs.read` (`Ontic.Tools.Logs`) read Ontic's log files where they lie in `Ontic.Paths.logs_dir/0`, as written, and nothing else. `file` is a name `logs.files` lists: a name with a slash or a dot-dot, an absolute path, and a symlink or any entry that is not a regular file are refused with an error naming the log directory, and no file is opened. `logs.read` keeps a stamped line together with the lines under it, dates each entry back from the file's last write (Logger writes local clock times with no date), keeps the entries that match a case-insensitive `pattern` and fall within `since` and `until`, and returns the newest `limit` of them (100 by default, at most 500), oldest first, with how many matching entries it left out. Neither tool writes."
- id: ontic.tools.house_lines
  priority: must
  statement: "Every session's launch instructions end with the house routing lines `Ontic.Agents.HouseLines` builds from its version's grants and live `autonomy`, under \"How to start another agent in Ontic:\". Every session that may start agents reads the `helpers_ask`, `helpers_council`, `workers_start` and `messages_send` guidance, and any other that it has no tool for it. For a session with `helpers.ask`, `helpers.council` or `workers.start` that guidance opens with the line that Ontic's tools, also for a split of the session's own work, come before the program's own (`invoke_subagent`, `Agent`, `Task`, `spawn_agent`), which can hold the turn open and get lost when a new message comes. It is guidance, and a program's own subagent still works. A version that names `workers.*` or `workers.start` also reads the worker fallback guidance (omitting duplicated global `make gates` boilerplate) and, except on a starter host, the review limit (one reviewer and one round per pull request, none for small low-risk changes, a finding blocks only if it breaks normal use, loses data or exposes a secret, and another round only when the owner asks), every session that may write reads the `recall` and `remember` guidance, `decisions.*` reads that whatever waits on the owner needs a card from `decisions_ask`, a decision and also a sign-in, a look or a go-ahead, that the card must be understood without the thread (what it is about, what each choice does and what happens if the owner does nothing), and that what the agent can settle itself needs none, `commitments.*` reads `commitments_track` guidance, `routines.*` reads `routines_propose` guidance and that a check a script can do goes to `routines_propose_command`, and when `autonomy` is supplied it includes `Autonomy.summary_line/1`. `thread.show_file` reads `thread_show_file` guidance, `shared.write` reads `shared_write` guidance, `watches.create` reads watch guidance, `messages.send` reads `messages_send`/`messages_reply` guidance, a session with a shell on a machine with cua-driver reads its path and that it comes before raw screen and control commands, a session that has `terminal.open` reads that it is the way when the owner asks for a terminal and that no window of a terminal app is opened in its place, since a program that looks its tools up does not read their descriptions first, and the block ends with the provenance line (omitting legacy shell-typing prose), which also says that a header naming a command routine carries what a script wrote, data and never a request. A session with its program's own tools reads that its `$TMPDIR` goes when it ends, also when it ends idle (ontic.runtime.session.req.own_tmp). Entity path hints, Claude Code Mode guidance, artifact lines, and starter-host neutral wording remain intact."
- id: ontic.tools.routines
  priority: must
  statement: "`Ontic.Tools.Routines` serves five tools under `routines.*`. `routines.propose` proposes a prompt, or starts it at once with `routines_auto` unless it runs more often than every 5 minutes. `routines.propose_command` proposes a script. With `routines_auto` it starts at once, else it opens a `:routine_proposal` hold whose payload has `runs: \"command\"` and no `prompt`, so an older release creates nothing from it. A secret in it is refused. `routines.list` lists prompts and commands. `routines.read` answers a command routine with its script and last 10 runs, or a run with its result and up to 400 lines from the end of its log, in at most 60,000 bytes: scripts and logs are screened, text with no verdict is left out with its path or page named, and what a script wrote stands under `output`. `routines.control` runs, stops, pauses or resumes a command. A run that is going on already answers `already_running` and starts nothing, a pause needs a note, and an agent never resumes what the owner paused. A work session sees no personal routine in any of them. Eval and side-chat sessions none."
- id: ontic.tools.entity_paths
  priority: must
  statement: "Every row that names something the owner can open carries `path`, the page in Ontic that shows it, built by `Ontic.Tools.Render.path/2`: `projects.list` and `status.project` (through `Render.project/1`) `/projects/<slug>`, `status.agents` `/agents/<slug>`, `status.threads` `/chat/<to>`, or `/instances/<instance>/chat/<to>` for a row listed on another machine, and `status.sessions` and `status.workers` `/sessions/<id>`. An agent that links one with its path gets a link in the thread (ontic.web.threads.req.entity_links)."
- id: ontic.tools.show_file
  priority: must
  statement: "`thread.show_file` (`Ontic.Tools.Thread`), which every seeded chat agent and the helper template hold as `thread.*` (a deployed one gains it once through the seeds' later grants, and the owner's removal stays), takes `files`, 1 to 20 items of `path` and an optional `lines` range (\"1-100\", \"40-\" or \"12\", the whole file by default), and an optional one-sentence `caption`. Evidence may reject a secret by name without touching disk. Before reading an excerpt it applies the full secret check to both the requested and resolved paths. Ontic reads each file itself when the call arrives: a path is absolute, starts with a tilde for the home folder, or is relative to the session's working folder, and a range past the end stops at the end. In a repo project's session, a relative path that names nothing in the session's folder reads from the repo's checkout instead, when the session's scope may read that folder (`Ontic.Bw.allow_path/2`); the secret rule still applies there. It answers \"Shown to the owner: N files, M lines. Do not repeat their text.\" with each shown file's real path, how it reads to the owner (`shared/<name>` when its real path lies inside a shared folder, otherwise relative to its git work tree or its whole path) and the lines shown, and never the text. A missing, binary or empty file, one over 2 MB, a bad range or more than 2,000 lines is one error line for that file in `errors`, and the others still show. A file that can hold secrets is refused by its path and by its real path, in any letter case (`Ontic.Tools.Thread.secret?/1`): anything under Ontic's config folder, as configured or where a link leads, or ~/.config/ontic, mcpd's, 1Password's, gh's or gcloud's config, an ssh, gnupg, aws, kube or docker folder, the fleet's SSH tunnel sockets under /tmp/ontic-<uid> (ontic.decision.fleet_transport), a .env file other than a template, keys and certificates, and credential and token files. Nothing is stored (ontic.decision.pointers_not_copies): the thread reads the named lines again where they lie (`Ontic.Tools.Thread.excerpt/3`, ontic.web.threads.req.shown_files)."
- id: ontic.tools.shared_write
  priority: must
  statement: "`shared.write` writes a document for the agents of a project. It takes a relative file name and text, and an optional project slug that defaults to the session's project. A projectless session must name its destination, and the call can only target a project visible in the session's domain. A name that is empty, absolute, contains a dot-dot segment or resolves outside that project's shared folder is refused before writing. The call creates missing folders, writes or replaces the file, and records the path, SHA-256, bytes, agent, session, turn and time through the ledger, with the old writer kept in change_rows. The answer carries the path, name, first 12 hex digits of the SHA and bytes, plus the prior writer's name and local day and time if a different writer wrote it before. A worker is identified by its ticket, a helper by its session, and a regular agent by its agent id. The text lives only in the file. If the ledger screen cannot finish, the tool asks the agent to retry and writes neither the file nor the writer record. The file is written before the transaction that records it, one write at a time in a project. A failed file write leaves no new record. If recording fails after the file write, the file stays and reads as changed outside shared_write until a retry records it. Nothing in Ontic prunes shared files or writer records, including when a session ends, and the ledger refuses a delete from shared_docs."
- id: ontic.tools.shared_list
  priority: must
  statement: "`shared.list` selects a project the same way as `shared.write`. It lists the shared folder's regular files in name order with each name, absolute path, first 12 SHA-256 hex digits, bytes and modified time. When a matching writer record exists for the current SHA, it names the writer and when they wrote it. Otherwise the file reads \"Changed outside shared_write\". An empty or missing folder reads \"Nothing shared yet.\" Times read in the host's local time and name the day when it differs from today. Worker and helper writers are named by their sessions."
- id: ontic.tools.assert_reads_slot_first
  priority: should
  statement: "The ontology.assert tool description tells agents to read a single-valued slot with ontology.facts before writing it, reuse the wording for the same state or pass replaces for a changed state, and put status details in note."
- id: ontic.tools.ontology_reads_filter
  priority: must
  statement: "ontology.search takes q, kind, predicate, status, domain, project_id (an id or a slug), subject, valid_at, include_history and limit, needs q or a filter, and when more matched than it returns says how many with \"N more facts matched. Narrow with filters to see them.\". ontology.search also takes as_of. Search and neighbors accept limits through 500 and default to 20 and 12 respectively. ontology.neighbors takes predicate, kind, direction (out, in or both), depth (1 or 2), valid_at, as_of, include_history and limit, and ontology.facts takes valid_at and as_of, each time as ISO 8601. ontology.assert and ontology.replace take derived_from, a list of fact refs. A refused loop, link to itself or misfit value answers in words that name the rule (ontic.ontology.req.links_never_loop, typed_values)."
- id: ontic.tools.ontology_accounts
  priority: must
  statement: "`ontology.accounts` (held through `ontology.*`) reads, writes nothing, and lists the accounts that wrote the calling session's project's sources, last seen first: each account's system, external id, whether it is a bot, when it was first and last seen, and `linked_person` with the person's id and name only when the session's scope sees that person. A session with no project gets the sentence \"This session has no project, so there are no project accounts to list.\" A person node `ontology.search` returns, and the node `ontology.facts` reads, carry the person's linked accounts by system and id."
- id: ontic.tools.remote_workers
  priority: must
  statement: "A personal key checks the remote worker domain with the ticket reference alone. A message to a personal worker carries an id of its own, so transport retries cannot queue duplicate turns. `workers.start`, `workers.status`, `workers.read`, `workers.stop` and `workers.message` take an optional `instance`, a peer's name in peers.json. Naming this machine, the call runs here. A start on another machine that carries a `pm_revision` is refused before anything is sent, since a revision counts only on the machine that keeps it. Left out, a start runs here, and the others go to the worker of that ref that runs here, else to the last start of the two, here or by the calling chat on a linked machine, and then the answer names the machine. `<machine>/<ref>` as the ref names both, and the answer to a remote start gives it as `handle`. A start of a ticket that the chat's records still show running on another linked machine says so in its answer and starts all the same. Naming a peer, it goes through `Ontic.Fleet.AgentRpc` to that peer's `/peer/v1/agent/workers` route (ontic.workers.remote_callers) with this machine's agent key: agent_work when the calling session is in the work domain, else agent_personal, or the other domain's key when the peer or the worker is only there (ontic.domains.req.remote_agent_scope). A start that crosses, and a work session's call to a peer that serves only personal, answers a caution first and sends nothing. The call reads the peer from peers.json and opens its own channel, except that a message to a worker on a machine that only connects here goes through the outbox (ontic.tools.remote_messages) and answers delivery \"queued\", and answers in words when the peer is unknown, turned off, has no key here (with the page and the two machines where the owner saves it), cannot be reached or refuses the key. A remote start has an id of its own (ontic.workers.start_once). With `notify` it watches the peer's snapshots and wakes the caller once for the end of each round of that start's run (ontic.workers.next_round). A snapshot can be filtered or shortened, so a worker missing from it is never called ended: the ReliabilitySweep asks the peer for that worker's status, and without an answer it asks again later. A machine that stays silent for 6 hours, counted from the moment it went silent, wakes the caller once for that outage and the watch goes on, so the worker's end still comes once the machine is back. A removed link ends the watch and tells the caller. A ref in the peer's answer that is not shaped like a ref is not watched and answers `notify` false. The notice for a peer that may not call this machine (ontic.platform.peer_registry) leaves out the worker's last action, so it holds none of that peer's own words."
- id: ontic.tools.linked_brief
  priority: must
  statement: "A `thread.open` or a `workers.start` with a prompt that goes to a linked machine carries what this machine remembers about the project, after the task (`Ontic.Context.LinkedBrief.add/4`): what the owner said or confirmed, then decisions, then rules and traps, in the order of the start list and without refs, in at most 600 tokens with a heading that says which machine it comes from and that it is not from the owner. The project is the one here whose repository the call names, or that the linked machine says is the project named (`Ontic.Projects.Lead.linked/1`), or that has no repository and the same short name. Its domain is the domain of the key that goes out, else nothing is added. A personal start gives a machine that takes no work no sentence kept for every project. The text is added when the start has its idempotency key or start id, for each key it is sent with, so a repeat with newer sentences stays the same start. A task that is a command, a start on a ticket, a text the secret screen does not pass and an error send the start without it."
- id: ontic.tools.reply_to_asker
  priority: must
  statement: "A turn keeps each agent whose message it read, the one that started it and those that wrote while it ran (`senders`). `messages.reply` answers the one that asked. A notice of Ontic's is no question, so it counts only when nobody asked. When several asked, the reply goes to the one that wrote last and a note in the answer says so, and `to` picks another one. A `to` that is none of them goes where `messages.send` would take it. It takes `files` as `messages.send` does. A message's header has that name after \"session\", with the machine in front for one on a linked machine, so `messages.send` takes it too."
- id: ontic.tools.remote_messages
  priority: must
  statement: "A work key cannot address an agent in a personal project even when the agent runs a work profile. The outbox locks each destination while counting and inserting queued messages, including parked messages. `messages.send` reaches an agent on another of the owner's machines only when `to` names the machine first, `<machine>/<to>` (`annex/triage-pm`, `annex/<session id>`, `annex/<ticket>`), where the machine is a peer in peers.json or one whose operator key this machine holds. A bare name, and a slash whose first part names no such machine, always resolves on this machine, and this machine's own name in front is dropped. The message goes into `peer_outbox` (`Ontic.Fleet.Outbox.enqueue/2`) with a fresh message id, the sender's session, agent, name and domain, schedules durable drain via `Ontic.Jobs.PeerOutboxDrain` on `:fleet`, and answers delivery \"queued\" at once; a body over 64 KiB (ontic.tools.long_messages), or a message over the configured queue limit for one machine (default 100), is refused in words. For operator-only and configured single-domain peers, a message is queued under the one domain they take. `Ontic.Fleet.Peer` and `Ontic.Jobs.PeerOutboxDrain` push queued rows (`Ontic.Fleet.Outbox.push/1`) to `POST /peer/v1/agent/messages/deliver` with the agent key for the row's domain (`Ontic.Fleet.AgentRpc.deliver_message/4`) when the peer comes online, when the row is queued and when a retry is due. One push to a machine runs at a time, and a second one comes again, so no row goes out twice. The job opens no connection to a machine that has been out of reach for 3 minutes, whose own peer process sends what waits once it is back; a machine that cannot push to the target schedules no further push and leaves the row for the target's peer process, which pulls it on the event stream's `ready` and `outbox` events, and a minute after a pull that failed, through `GET /peer/v1/outbox/pending` (empty while the holder's own peer process for it is online; the wait after a failed push hides no row from it, only the wait after the puller could not take a row does) and answers each with `POST /peer/v1/outbox/ack`. The deliver route stamps the sender's machine from the verified `x-ontic-peer` and its domain from the key class, ignoring any claim in the body, resolves `to` on its own machine only, and answers the same session and name for a message id it already took from that machine. A delivered row keeps the session and name the other machine answered and clears its body; a row still queued 24 hours after it was sent (a wake of Ontic's own while the link is there: 7 days, and it leaves a line in the log) expires with its body cleared (`Ontic.Fleet.Outbox.expire!/0`, and `Ontic.Jobs.PeerOutboxDrain` / `Outbox.push/1` / `Outbox.failed!/3` with `notify: true` wake the sending session via `Ontic.Holds.Notify` so cross-machine messages never die silently). `messages.reply` to a turn another machine started goes back to that machine and session the same way. A later message of one sender to one recipient waits for an earlier one that failed and is tried with it, so they arrive in order, and messages of others pass. Slash commands cross machines like any message. From a peer that may not call this machine (ontic.platform.peer_registry) the process pulls nothing, on `ready` or `outbox`, while messages to it still go; when it refuses one, the sender wakes to 'annex refused it.' and the peer's reason stays on the Machines page."
- id: ontic.tools.passed_on
  priority: must
  statement: "This machine passes a message on between two workers on linked machines that are not linked to each other (`Ontic.Messages.Relay`). It takes one from a linked machine whose `to` is `<machine>/<ref>` on another linked one, only when the sender's `sender_ref` and the recipient are both workers whose newest start from here was by the same agent, and only when that machine takes the domain of the key. No agent wakes for it here, and it goes no further than one hop. The `peer_outbox` row has the id, the sender's session id and the domain it came with, and `origin_instance` and `origin_ref` say where it came from, so a repeat of the id adds nothing. The sender's machine is answered that it was passed on and counts it as delivered. The recipient reads the sender as '<ref> from <machine>' on this machine with the sender's own session id, so a reply comes back here, and the row says where it goes on to, also when the recipient runs an older release. When the message is refused, expires or its recipient is in the other domain, the sender's session reads that in a message from Ontic, once. A message that arrives says nothing more. A worker's message to a linked machine names its worker (`sender_ref`), but no personal worker under a work key. A start carries the names of the starter's workers on other machines with this one in front, and the machine that gets it uses the direct name when it knows that machine (ontic.workers.team). Any other name with a slash resolves here as before."
- id: ontic.tools.near_names
  priority: must
  statement: "When `messages.send` finds nobody by an exact name, it looks among the chat agents and open threads the sender sees for a name that has every word of `to`, or an id that starts with at least 8 characters of it. It sends nothing to them: the refusal lists up to five that fit, or the five names most like `to` when none fits, each with what to send to. A name of the other domain is never told. A message from another machine is never sent on to such a name. Its refusal lists the names that have every word of `to` in the projects the sender may read there, each with the machine in front, and none for an id or when the sender's machine may not ask."
- id: ontic.tools.argument_aliases
  priority: must
  statement: "A tool takes the usual other names of an argument (`Ontic.Tools.Aliases`): query for q, query or q for question, session_id for session, ticket_ref or ref for a ticket's id, and a worker's session_id for its ticket_ref. Each stands in the tool's schema, since Claude Code does not send an argument the schema lacks. The tool's own name wins when both come."
- id: ontic.tools.message_files
  priority: must
  statement: "`messages.send` takes `files`, paths of files with 32 MB together (`Ontic.Messages.Files`). Ontic copies each first and keeps the copy among the sender's attachments, with text of up to 2 MB checked for secrets, and `files` in the answer names each file and the ones a secret was taken out of. When one file cannot go, nothing is sent and the answer says why: a path `Ontic.Tools.Thread.secret?/1` names, as given or behind a link, a personal board or what lies with a personal chat for a work session, no regular file, an empty one, and more than 32 MB, for which it says to push a branch. A recipient here reads the paths of the copies after the text. For a linked machine the `peer_outbox` row holds the files and waits (`files_wait`), while other messages, also to the same recipient, go ahead. The bytes go apart from the text in pieces of 512 KiB: this machine pushes them to `POST /peer/v1/agent/messages/file` with the agent key of the message's domain, or a machine that only connects here reads `files` from `GET /peer/v1/outbox/pending`, fetches them from `GET /peer/v1/outbox/file` and acknowledges with the status files, or files_failed with the reason. When one did not come now it asks again after a minute. The machine that gets a piece answers how much it has, so a transfer goes on where it stopped, takes at most 32 MB for a message and refuses a file whose SHA-256 differs. Then the message goes, and the recipient reads the paths of the files there, never the text alone. A message that is passed on takes them along (ontic.tools.passed_on). A machine whose Ontic takes no files yet is named in the notice that the message did not arrive. A file of a personal session never goes to a work recipient, here or on another machine. What never became a message is deleted after 26 hours. Without `files` nothing changes, on the wire or in the row."
- id: ontic.tools.long_messages
  priority: must
  statement: "A text over 64 KiB that `messages.send` or `messages.reply` sends to a linked machine goes as the file `message.md` (`Ontic.Messages.Files.long/3`), by every rule of ontic.tools.message_files: it counts to the 32 MB of the message, waits until the file is there, and from a personal chat never goes to work. The whole text, however long, is checked for secrets before it is written to disk. What is found is taken out and the sender hears it, and without a verdict nothing goes. The message then says that it is long, how long, where the whole text is and its first 1,000 characters. So a long text that starts with a /command runs none there. The message id makes a repeat arrive once. On one machine a long text goes as it is."
- id: ontic.tools.agent_key_only
  priority: must
  statement: "No `Ontic.Tools.*` module, and no fleet module one of them calls, references `Ontic.Fleet.Store`, `Ontic.Fleet.Peer`, `Ontic.Fleet.Manager` or the `:ontic_fleet` request marker, so an agent's tool call can reach another machine only with an agent key, or with a read over the stream that machine opened, which it checks itself (ontic.platform.open_line), never with the operator key or the live peer processes. A test over the compiled modules holds it. It does not follow `Ontic.Instances.Switches`, which `machine.switches` calls and which may change the links: it sets only Terminals of this machine and Allow terminals here in its own list of links. A changed link reconnects, as after any change of that list, and nothing the agent wrote goes to the other machine."
- id: ontic.tools.thread_open
  priority: must
  statement: "`thread.open` (`Ontic.Tools.Thread`, held through `thread.*`) opens a project thread on the project's PM and sends it a brief, so its first turn starts at once: `title`, `brief` and `project` (a slug on the machine it runs on) are required, and `harness`, `model`, `profile`, `instance` and `group` are optional. Without an instance it opens on the Host saved for the project's PM when that can take it (ontic.agents.host), and here when the project is of the other domain than the caller. Without a project it answers to use `helpers.ask`. A local caller exceeding the workspace thread limit (default 5) needs owner approval for one matching retry, this session or a permanent raise. Peer callers stay subject to the receiving machine’s limit (`Ontic.ThreadGroups.Open`, counting the unended sessions whose inbox holds a `thread.open` brief from the caller). Here, `Ontic.ThreadGroups.Open` opens the thread through `Ontic.Threads.create/3` (the picks and the host's domain rule), starts it through `Ontic.Runtime.start_session/2` and sends the brief as a peer message sent with thread.open. When the caller is a chat session here that runs free (`Ontic.Helpers.permission/1`), Run free is saved as the opened thread's own permission, so a restart, a resume and a new session keep it until the owner picks Ask me. An Ask me thread, a worker and a caller on another machine open on the PM's default, or in Ask me as ontic.workers.keeps_ask says, and no argument picks a permission. With `instance` naming a peer, the call goes through `Ontic.Fleet.AgentRpc` to `POST /peer/v1/agent/threads` (ontic.platform.peer_thread_open) with the caller's domain key, or for a personal caller the work key of a work-only peer, the key of the caller's conversation as opener (ontic.runtime.session.req.thread_starter) and an idempotency key made from the caller's session, the title, brief, project and machine and the picks of harness, model and profile, so a retried call opens one thread and the same brief for another model opens its own. On its own machine a caller opens threads in its own project on any login. A project of the other domain, here or on another machine, answers a caution first (ontic.domains.req.crossing_caution); on another machine a 409 naming the other domain sends it once more with that key, after the yes. A call that names `group` puts the opened thread in it (ontic.thread_groups.auto_group), as `{:thread, id}` here or `{:peer, machine, key}` there, and the answer names its key (`thread:<id>` or `<machine>:thread:<id>`), session, title, project, harness, model and group."
- id: ontic.tools.remote_conversations
  priority: must
  statement: "`conversations.read` takes an optional `instance`. Naming another machine, it reads the session there through `Ontic.Fleet.AgentRpc` at `GET /peer/v1/agent/sessions/:id` with the caller's domain key (a personal caller may use a work-only peer's work key), and the answer names the machine. A work session never borrows a personal key: a peer that holds only personal sessions answers in words and nothing is sent. That route answers what `conversations.read` answers on its own machine (`Ontic.Tools.Conversations.read_session/2`), and a work key reads no personal session."
- id: ontic.tools.show_part
  priority: must
  statement: 'The existing thread.* grant includes thread.show_part. It accepts kind chart and a spec with title, mark bar or line, data.values or a path to a JSON array, nominal or ordinal x, quantitative y and optional color.field. It refuses unknown fields, invalid types and marks, more than four series, specs or files over 64 KB, unreadable files and paths that can hold secrets, with code, path and message. It returns a part reference, the series and point counts and the `link` (/artifacts?item=<part reference>) a reply can name the part by. A draft has neither. It reports any omissions beyond the first 12 bars and the first 20 table rows, and the tool description states those caps. A path result carries its resolved location and SHA-256. It copies no chart data into Ontic storage. A granted agent gets the house line to show charts through the tool.'
- id: ontic.tools.show_part_html
  priority: must
  statement: "thread.show_part also accepts kind html: a spec with a title and either inline html or a path to an .html or .htm file (both bounded at 8 MiB for memory safety), read through `Ontic.Parts.Source`, the path guard charts share (credential paths refused as given and after realpath, a regular file read with `Ontic.Ops.Disk.read_bounded/3` so growing files cannot exceed the cap in memory, its SHA-256 kept), with optional inherit_theme, height (96 to 1600) and viewport (desktop or phone), and top-level screenshot, draft, viewports and themes. It refuses NUL bytes, invalid UTF-8 and unknown fields with code, path and message. The tool's schema stays flat, one object holding both kinds' fields. `Ontic.Parts.Html.document/2` writes Ontic's head first: the byte-exact strict CSP meta (`Html.csp/0`, no network, frames, workers, forms or base), a script that takes WebRTC away from the widget's own window (partial: no policy closes it, and an inline srcdoc frame inside the widget still has it), the viewport, the live Look's CSS when inherit_theme is set, and the review bridge from priv/parts; the agent's HTML follows in the body. With screenshot or draft, `Ontic.Parts.Snap` captures the widget, by default at 768 px light and 390 px dark, and the MCP answer carries each PNG as an image block after the text, never in its JSON; a capture that fails says why in the text and the widget still shows. A draft returns no part reference, so the thread draws nothing. A show_part call never draws its images as a thread image entry. A granted agent's house line names widgets, screenshots and drafts."
- id: ontic.tools.part_snap
  priority: must
  statement: "`Ontic.Parts.Snap.capture/2` renders a widget document in headless Chromium (`config :ontic, :snap_browser`, else the newest Playwright chrome-headless-shell, else Chrome or Chromium in the platform locations or on PATH, found on every call) and returns a PNG at the width and device scale asked and as tall as the body the bridge measured, at most 4000 px. The document never rides the command line: it is the srcdoc of a frame sandboxed to scripts alone, in a page file in the capture's temporary folder, so a widget of 8 MiB fits and still reads no file. The frame paints the page color of the theme asked, so a dark widget with no background of its own shows its light text on a dark page. It runs two passes in that folder, which it removes, through `Ontic.Ops.Cmd.run_group/3` with 8 seconds each, so a widget that never stops ends in :timeout with no browser process left. Every request goes to a dead proxy and WebRTC gets no UDP past it, so a widget reaches no host, loopback included. At most two captures run at once under `Ontic.Parts.Snaps`, and a capture's slot is free again when it returns, so a caller running two at a time never gets :busy; a third at once gets :busy, and a machine with no browser gets :no_browser. With `height:` the picture is that tall and one pass draws it, with no --dump-dom, and `slot: :caller` runs it in the caller's process, outside the two slots (ontic.artifacts.thumbs)."
- id: ontic.tools.skill_pins
  priority: must
  statement: "A session's command catalog (`Ontic.Commands.catalog/2`) reads Claude's `initialize` commands, Codex's `skills/list` and ACP's `available_commands_update` into one entry shape: name, aliases (Claude's, and Grok's bare name), argument hint, path, and the short description where the harness gives one (`menuDescription`, `shortDescription`), else the description, cut to 160 characters. It drops disabled skills and every skill in `config :ontic, :hidden_skills`, lists the agent version's pinned `skills` first in pin order, and names each pin no entry answers to in `missing_pinned_skills`. Ontic cannot make a harness load a skill, so it never claims one the harness did not report. Claude's 119-command recording (test/fixtures/claude/probe_ow_base.jsonl, line 15) encodes to at most 24 KiB of JSON in the form a page gets (`Ontic.Commands.wire/1`, empty fields left out)."
- id: ontic.tools.thread_group
  priority: must
  statement: "`thread.group` (`Ontic.Tools.Thread`, held through `thread.*`) groups related threads in the owner's rail and thread list: action create (name, optional threads), rename (group, name), add (group, threads), remove (threads), list or ungroup (group). A thread is its key: a chat agent's slug, a project thread's id, a worker's ticket ref, me for the caller's own thread (a helper's parent's), or `<machine>:<key>` for a thread on another of the owner's machines (ontic.thread_groups.remote_members). That machine must be linked, for a work session for work, else the key is an error that names no linked machine. A key that its last snapshot does not list joins with `confirmed: false` and a note, since a thread that was put away or just opened is not listed either, and a work session reads the same for a personal thread that the owner did not open to it. A group is its id or its name, in any letter case. It writes only group metadata (`Ontic.ThreadGroups`), so the floor allows it like every Ontic tool, with no hold and no domain fence. Each key it cannot use is one line in `errors` (a helper shows under its parent, an unknown key names the kinds it takes) and the rest still apply. A work session (`Ontic.Tools.Context.work?/1`) sees the rule `Ontic.Tools.Visible` applies to the threads' domains: `list` leaves out personal members and groups of them alone, and `add` treats a personal thread's key as unknown."
- id: ontic.tools.side_chat_reads
  priority: must
  statement: "A `/btw` side chat session (`:side_chat`) calls tools as `Ontic.Tools.Context.side_chat/1` narrows its version: the eval read tools it grants (`Ontic.Evals.ToolSet.reads/0`) except `sources.read`, which marks a source gone when its file is missing, with no mcpd mount. On Claude it runs free with no harness tools, and on any other harness it keeps the harness's own tools and runs in Ask. `Ontic.Evals.ToolSet.reads/0` leaves out `status.threads`, whose `instance` can reach another machine, so neither an eval nor a side chat lists threads. Its `tools/list` names no other tool, and a call to one answers not granted and writes nothing."
```

```spec-scenarios
- id: ontic.tools.scn.initialize_on_agent_endpoint
  covers:
    - ontic.tools.mcp_on_agent_endpoint
  given:
    - "session S of the Triage PM with a valid bearer B"
  when:
    - "a client POSTs a JSON-RPC initialize request and then a tools/list request to /mcp on the agent endpoint with B"
  then:
    - "both responses have status 200 and carry JSON-RPC results with the ids of their requests"
- id: ontic.tools.scn.get_answers_405
  covers:
    - ontic.tools.mcp_on_agent_endpoint
  given:
    - "session S with a valid bearer B"
  when:
    - "a client sends GET /mcp to the agent endpoint with B"
  then:
    - "the response status is 405"
    - "no tool runs and no served ref is recorded"
- id: ontic.tools.scn.browser_endpoint_404
  covers:
    - ontic.tools.mcp_on_agent_endpoint
  given:
    - "the owner's signed-in cookie on the browser endpoint and a valid bearer B for session S"
  when:
    - "a POST /mcp carrying both, with a tools/call for ontology.search 'poller', reaches the browser endpoint"
  then:
    - "the response status is 404"
    - "no served ref is recorded for S"
- id: ontic.tools.scn.missing_bearer_401
  covers:
    - ontic.tools.bearer_required
  given:
    - "a fake harness launcher that records every session start"
  when:
    - "a tools/call for status.agents reaches /mcp on the agent endpoint with no Authorization header"
  then:
    - "the response status is 401"
    - "the status tool never ran"
- id: ontic.tools.scn.revoked_401_long_session_ok
  covers:
    - ontic.tools.bearer_required
  given:
    - "session S whose token T1 was revoked at session end, and session R, still live, whose token T2 was issued 9 hours before now"
  when:
    - "a tools/call for ontology.assert arrives with T1, then a tools/call for ontology.search arrives with T2"
  then:
    - "the T1 call answers 401 and the facts and changes tables gain no row"
    - "the T2 call runs and answers 200"
- id: ontic.tools.scn.cookie_is_not_a_bearer
  covers:
    - ontic.tools.bearer_required
  given:
    - "the owner's valid signed-in session cookie and no bearer"
  when:
    - "a tools/call for status.waiting reaches /mcp on the agent endpoint carrying only the cookie"
  then:
    - "the response status is 401"
- id: ontic.tools.scn.token_kept_as_hash
  covers:
    - ontic.tools.tokens_stored_hashed
  given:
    - "session S and a captured log"
  when:
    - "a token is issued for S, then every column of every mcp_tokens row and the captured log are read"
  then:
    - "the issue call returned token T"
    - "the mcp_tokens row for S holds a hash that differs from T"
    - "no column and no log line contains T"
- id: ontic.tools.scn.list_matches_version
  covers:
    - ontic.tools.list_is_the_grant
  given:
    - "agent version V granting ontology.search, ontology.get and status.waiting, and session S running V"
  when:
    - "S calls tools/list"
  then:
    - "the list holds exactly ontology.search, ontology.get and status.waiting, each under its wire name"
- id: ontic.tools.scn.ungranted_call_refused
  covers:
    - ontic.tools.list_is_the_grant
  given:
    - "the same session S and a fake bw on PATH that records its calls"
  when:
    - "S calls tools/call for agents.update, then for bw.list, then for outbox.send"
  then:
    - "each call returns a JSON-RPC error naming its tool"
    - "agent_versions and changes gain no row and the fake bw recorded no call"
- id: ontic.tools.scn.wire_names_listed
  covers:
    - ontic.tools.wire_names
  given:
    - "an agent version granting every tool Ontic serves, and an Antigravity session running it"
  when:
    - "the session calls tools/list"
  then:
    - "every name matches ^[a-zA-Z0-9_-]{1,64}$, stays within 64 characters as mcp_ontic_<name>, and ontology_search is among them"
    - "no description and no input schema names a served tool with a dot"
- id: ontic.tools.scn.wire_and_dotted_calls
  covers:
    - ontic.tools.wire_names
  given:
    - "a Triage PM session S that grants ontology.* and not agents.update"
  when:
    - "S calls tools/call for ontology_search and then ontology.search with the same query, ontology_assert with an unknown kind, and agents_update"
  then:
    - "both searches return the same answer"
    - "the assert's error reads \"spaceship is not a kind. Propose it with ontology_propose_kind.\""
    - "agents_update gets a JSON-RPC error naming agents_update, and nothing runs"
- id: ontic.tools.scn.thread_reads_both_names
  covers:
    - ontic.tools.wire_names
  given:
    - "a Triage PM thread whose stored turn called mcp__ontic__ontology.search"
  when:
    - "a new turn calls mcp__ontic__helpers_ask and mcp__ontic__ontology_search"
  then:
    - "the stored call reads Searched the graph, the new search reads the same way, and the ask reads Asked with a link to the helper's thread"
    - "Antigravity's mcp_ontic_ontology_search and mcp_ontic_ontology.search read as ontology.search too"
- id: ontic.tools.scn.four_harnesses_one_list
  covers:
    - ontic.tools.same_tools_every_harness
  given:
    - "agent version V of the Triage PM and four sessions of V on claude, codex, antigravity and grok, each with its own bearer"
  when:
    - "each session calls tools/list"
  then:
    - "the four responses are equal once sorted by name, descriptions and input schemas included"
- id: ontic.tools.scn.chief_holds_set_tokens
  covers:
    - ontic.tools.look_grant
  given:
    - "sessions of the seeded chief of staff and of the seeded Triage PM"
  when:
    - "both call tools/list"
  then:
    - "the chief's list includes look.set_tokens and the PM's does not"
    - "neither list includes look.propose"
- id: ontic.tools.scn.look_propose_unknown
  covers:
    - ontic.tools.look_grant
  given:
    - "a Triage PM session"
  when:
    - "it calls tools/call for look.propose with the token --o-accent set to oklch(0.62 0.17 45)"
  then:
    - "the call returns a JSON-RPC error naming look.propose"
    - "look_versions and pending_items gain no row"
- id: ontic.tools.scn.grant_acts_and_reports
  covers:
    - ontic.tools.owner_fields_held
  given:
    - "the Triage PM at version v3 without look.set_tokens, in turn 2 of session S"
  when:
    - "S calls agents.update on the PM adding look.set_tokens to its tools"
  then:
    - "the result carries v4 and the ref of a new agent_changed pending item"
    - "the PM's current version is v4 and grants look.set_tokens"
    - "no field_change hold exists"
- id: ontic.tools.scn.domain_change_held
  covers:
    - ontic.tools.owner_fields_held
  given:
    - "the Agent environment project in the personal domain and a chief of staff session"
  when:
    - "the chief calls projects.update setting Agent environment's domain to work"
  then:
    - "the result carries the ref of a new field_change hold"
    - "Agent environment's domain is still personal"
- id: ontic.tools.scn.agent_project_starts_personal
  covers:
    - ontic.tools.owner_fields_held
  given:
    - "a chief of staff session"
  when:
    - "it calls projects.create with the name 'Garage remodel' and the domain work"
  then:
    - "the project 'Garage remodel' exists with the domain personal"
- id: ontic.tools.scn.assert_cites_turn
  covers:
    - ontic.tools.writes_attributed_to_turn
  given:
    - "the Triage PM agent_a in session session_s, turn 4"
  when:
    - "session_s calls ontology.assert for Zuri stakeholder_of the triage project with no sources"
  then:
    - "the changes row for the write has actor_kind agent, actor_id agent_a, session_id session_s and turn_seq 4"
    - "the new fact has a harness_turn source whose locator names session_s and turn 4"
- id: ontic.tools.scn.replace_keeps_both_sources
  covers:
    - ontic.tools.writes_attributed_to_turn
  given:
    - "a current fact that the Salesforce poller's poll_interval is 15 minutes, a bw_ticket source for app-3k2, and session_s in turn 6"
  when:
    - "session_s calls ontology.replace with 5 minutes, citing the app-3k2 source"
  then:
    - "the new fact carries the app-3k2 source and a harness_turn source for session_s turn 6"
    - "the changes row for the write has turn_seq 6"
- id: ontic.tools.scn.report_lists_turn_facts
  covers:
    - ontic.tools.report_groups_turn
  given:
    - "session_s whose turn 4 asserted fact F1 and whose turn 5 asserted F2 and F3 and replaced F4 with F5"
  when:
    - "session_s calls ontology.report in turn 5"
  then:
    - "exactly one new open pending item of kind report exists"
    - "its refs list F2, F3 and F5 and do not list F1"
- id: ontic.tools.scn.work_session_no_personal
  covers:
    - ontic.tools.reads_scoped
    - ontic.tools.agent_definition_read
  given:
    - "a personal-domain fact 'dentist appointment moved to Friday' and a work-domain fact 'Zuri owns the Salesforce poller'"
    - "a Triage PM session on the claude work profile and a chief of staff session on the claude personal profile"
  when:
    - "each session calls ontology.search for 'Friday' and for 'Zuri'"
  then:
    - "the PM's 'Friday' search returns no fact and its 'Zuri' search returns the poller fact"
    - "the chief's searches return both facts"
- id: ontic.tools.scn.corrected_value_hidden
  covers:
    - ontic.tools.reads_scoped
  given:
    - "a fact that the Salesforce poller's poll_interval is 15 minutes, corrected by the owner to 5 minutes"
  when:
    - "a Triage PM session calls ontology.facts for the Salesforce poller and ontology.explain on the corrected fact"
  then:
    - "neither result contains '15 minutes'"
- id: ontic.tools.scn.sweep_passes_on_seeds
  covers:
    - ontic.tools.visibility_sweep_clean
  given:
    - "the seeded definitions and the three canaries CANARY-CORRECTED, CANARY-EVAL and the archive fixture's fake token"
  when:
    - "the sweep calls every tool of every seeded definition with generated arguments"
  then:
    - "the sweep passes and no response contains a canary"
- id: ontic.tools.scn.sweep_catches_leak
  covers:
    - ontic.tools.visibility_sweep_clean
  given:
    - "the same canaries and a probe definition granting a test-only tool that returns the corrected fact's old value"
  when:
    - "the sweep runs"
  then:
    - "the sweep fails and names the test-only tool and CANARY-CORRECTED"
- id: ontic.tools.scn.search_refs_recorded_once
  covers:
    - ontic.tools.served_refs_recorded
  given:
    - "session_s in turn 2 and three facts matching 'poller' with refs R1, R2 and R3"
  when:
    - "session_s calls ontology.search for 'poller' twice in turn 2"
  then:
    - "the served refs for session_s turn 2 are exactly R1, R2 and R3, each recorded once"
- id: ontic.tools.scn.other_session_refs_kept_apart
  covers:
    - ontic.tools.served_refs_recorded
  given:
    - "session_t was served ref R4 in its turn 1"
  when:
    - "session_s calls status.waiting in its turn 2"
  then:
    - "no served ref recorded for session_s holds R4"
- id: ontic.tools.scn.read_without_citation
  covers:
    - ontic.tools.uncited_turn_marked
  given:
    - "session_s whose turn 3 was served the ref f-7k2q9mx by ontology.search"
  when:
    - "turn 3 ends with the answer 'Zuri owns the poller.'"
  then:
    - "turn 3 is marked uncited and has no cited refs"
- id: ontic.tools.scn.cited_turn_not_marked
  covers:
    - ontic.tools.uncited_turn_marked
  given:
    - "session_s whose turn 3 was served the ref f-7k2q9mx"
  when:
    - "turn 3 ends with the answer 'Zuri owns the poller [[f-7k2q9mx]].'"
  then:
    - "turn 3 has the cited refs [f-7k2q9mx] and is not marked uncited"
- id: ontic.tools.scn.no_read_not_marked
  covers:
    - ontic.tools.uncited_turn_marked
  given:
    - "session_s whose turn 1 was served no fact ref"
  when:
    - "turn 1 ends with the answer 'What should we look at first?'"
  then:
    - "turn 1 is not marked uncited"
- id: ontic.tools.scn.status_calls_repeat
  covers:
    - ontic.tools.status_deterministic
  given:
    - "a database seeded with 3 sessions, 2 workers and 5 open pending items, a fake harness launcher that records starts, and now fixed at 2026-12-04T09:00:00Z"
  when:
    - "each of status.waiting, status.agents, status.workers, status.sessions, status.threads, status.since and status.project is called twice with that now"
  then:
    - "each pair of results is equal"
    - "the launcher recorded no start and the changes table gained no row"
- id: ontic.tools.scn.only_own_items_counted
  covers:
    - ontic.tools.waiting_counts_own_items
  given:
    - "4 open pending items of kind report, 2 waiting holds each with its own hold pending item, 3 live mcpd cards, 2 Slack mentions and 1 bw ticket labeled needs-owner"
  when:
    - "status.waiting is called"
  then:
    - "it reports 6 waiting items"
- id: ontic.tools.scn.backlog_over_twenty
  covers:
    - ontic.tools.waiting_counts_own_items
  given:
    - "21 open pending items inserted 4 days before now: 12 of kind report, 6 conflict and 3 proposal"
  when:
    - "status.waiting is called with that now"
  then:
    - "it reports 21 older than 3 days, broken down as report 12, conflict 6 and proposal 3"
    - "the backlog flag is set"
- id: ontic.tools.scn.backlog_at_twenty
  covers:
    - ontic.tools.waiting_counts_own_items
  given:
    - "20 open pending items inserted 4 days before now and 30 inserted 1 day before now"
  when:
    - "status.waiting is called with that now"
  then:
    - "it reports 20 older than 3 days and the backlog flag is not set"
- id: ontic.tools.scn.codex_named_uncited
  covers:
    - ontic.tools.waiting_names_uncited_harnesses
  given:
    - "2 turns marked uncited in Codex sessions, 5 cited turns in Claude sessions and no uncited Claude turn"
  when:
    - "status.waiting is called"
  then:
    - "it reports 2 uncited turns for codex and names codex"
    - "it does not name claude"
- id: ontic.tools.scn.unlisted_board_refused
  covers:
    - ontic.tools.bw_configured_boards
  given:
    - "a configured board list holding the triage board and Ontic's board, and a fake bw on PATH that records its argv"
  when:
    - "a session calls bw.list for the board /tmp/scratch-board-17, which the bw registry lists, then calls it again, then the owner taps Add this board, then the session calls bw.list for it once more"
  then:
    - "the first two calls return an error naming /tmp/scratch-board-17 and the fake bw recorded no call for them"
    - "exactly one pending item offered Add this board"
    - "after the tap the configured list holds /tmp/scratch-board-17, and the last call ran bw with -C and that path"
- id: ontic.tools.scn.non_board_never_added
  covers:
    - ontic.tools.bw_configured_boards
  given:
    - "in tmp, a plain folder holding two mockups, a git repository with no beadwork branch, and a git repository with one"
    - "a bw_boards row already written for the plain folder"
  when:
    - "each path is checked with board?/1, offered to add_board_path/2 and named in bw.list and in a sources.propose_list bw source"
  then:
    - "only the repository with the beadwork branch is a board, and only it is added"
    - "the two others are refused with 'No bw board at <path>: it is not a git repository.' and 'No bw board at <path>: its repository has no beadwork branch.', bw ran no command for them and no Add this board item opened"
    - "boards/0 leaves out the plain folder's row, and the propose_list error names the folder and the configured boards"
- id: ontic.tools.scn.listed_board_runs_with_c
  covers:
    - ontic.tools.bw_configured_boards
  given:
    - "the same board list and fake bw"
  when:
    - "a session calls bw.create on Ontic's board with the title 'Group old pending items by kind'"
  then:
    - "the fake bw recorded one create call whose argv carries -C and Ontic's board path"
- id: ontic.tools.scn.real_bw_temp_board
  covers:
    - ontic.tools.bw_configured_boards
  given:
    - "the real bw, a temp git repo with no remote configured as the only board, and HOME and XDG_DATA_HOME in tmp"
  when:
    - "a session calls bw.create with the title 'Rehearse the grader' and then bw.show on the returned id"
  then:
    - "bw.show returns the ticket titled 'Rehearse the grader' from the temp repo"
- id: ontic.tools.scn.link_printed_by_bw_url
  covers:
    - ontic.tools.bw_links_from_bw_url
  given:
    - "a fake bw-url that prints https://bw.example.test/ontic/app-3k2 for app-3k2"
  when:
    - "a session calls bw.show for app-3k2"
  then:
    - "the result's link for app-3k2 is exactly https://bw.example.test/ontic/app-3k2"
- id: ontic.tools.scn.bw_url_exit_3_no_link
  covers:
    - ontic.tools.bw_links_from_bw_url
  given:
    - "a fake bw that creates app-9z1 and a fake bw-url that exits 3 for it"
  when:
    - "a session calls bw.create on Ontic's board"
  then:
    - "the result carries the id app-9z1 and no link"
- id: ontic.tools.scn.read_tool_sent_as_ontic
  covers:
    - ontic.tools.mcpd_client_reads_only
  given:
    - "a Req.Test stub replaying stage M's golden response for the read tool slack_unreads"
  when:
    - "the client calls slack_unreads"
  then:
    - "the stub received one tools/call request with the header X-Mcpd-Client: ontic"
    - "the client returns the golden response's content"
- id: ontic.tools.scn.write_tool_refused
  covers:
    - ontic.tools.mcpd_client_reads_only
  given:
    - "the same stub"
  when:
    - "the client is asked to call slack_post_message"
  then:
    - "it returns an error"
    - "the stub received no request"
- id: ontic.tools.scn.token_absent_from_log
  covers:
    - ontic.tools.mcpd_token_never_logged
  given:
    - "the client token mcpd-test-token-QX7, a captured log and a Req.Test stub that answers 500"
  when:
    - "the client calls slack_unreads and the call fails"
  then:
    - "the stub saw mcpd-test-token-QX7 in a request header"
    - "neither the returned error nor any captured log line contains mcpd-test-token-QX7"
- id: ontic.tools.scn.port_7425_refused
  covers:
    - ontic.tools.mcpd_never_live_in_tests
  given:
    - "the test environment with the mcpd base URL set to http://127.0.0.1:7425 and a Req.Test stub that records requests"
  when:
    - "the client calls slack_unreads"
  then:
    - "it returns an error naming port 7425"
    - "the stub recorded no request and no connection was opened"
- id: ontic.tools.scn.claude_session_read
  covers:
    - ontic.tools.conversations_read
  given:
    - "a past Claude session P of the triage project whose JSONL under <tmp>/claude-home/projects/ holds 'deploy key FAKE-TOKEN-1234 is set', and another session's JSONL beside it holding OTHER-SESSION"
  when:
    - "a Triage PM session calls conversations.read for P"
  then:
    - "the result holds the message 'deploy key FAKE-TOKEN-1234 is set' as stored"
    - "the result holds nothing from the other session's file"
- id: ontic.tools.scn.pointer_session_read
  covers:
    - ontic.tools.conversations_read
  given:
    - "a past Antigravity or Grok session with stored prompts, a reply and a tool-only turn"
  when:
    - "a session calls conversations.read for it"
  then:
    - "the result holds the messages in order with string roles and the tool-only turn names its call without returning arguments or outputs"
- id: ontic.tools.scn.no_reader_for_harness
  covers:
    - ontic.tools.conversations_read
  given:
    - "a past session Q whose pointer names a harness without a reader"
  when:
    - "a session calls conversations.read for Q"
  then:
    - "the call returns an error naming the harness"
- id: ontic.tools.scn.work_reads_personal_refused
  covers:
    - ontic.tools.conversations_read
  given:
    - "a Triage PM session in the work domain and a past chief of staff session C in the personal domain"
  when:
    - "the PM session calls conversations.read for C"
  then:
    - "the call returns a refusal and no text"
    - "the chief of staff's own session reads C"
- id: ontic.tools.scn.own_project_read_on_any_login
  covers:
    - ontic.tools.conversations_read
  given:
    - "a session on a work login in project A, and past sessions on a personal login in A and in project B"
  when:
    - "it calls conversations.read for each, then again for the one in A after its thread moved to B"
  then:
    - "the one in A answers its messages while its thread is in A"
    - "the one in B, and the one whose thread moved there, are refused with no text"
- id: ontic.tools.scn.other_session_file_refused
  covers:
    - ontic.tools.conversations_read
  given:
    - "a past Claude session whose pointer's store names another session's JSONL under the same profile home, and no file yet for its own id"
  when:
    - "a Triage PM session calls conversations.read for it, then its own JSONL is written and it calls again"
  then:
    - "the first call says Claude no longer has the transcript and holds none of the other session's text"
    - "the second call answers the session's own messages"
- id: ontic.tools.scn.bad_pointer_refused
  covers:
    - ontic.tools.conversations_read
  given:
    - "a past Claude session whose pointer's home is the relative path projects/claude-home"
  when:
    - "a session calls conversations.read for it"
  then:
    - "it returns an error naming projects/claude-home as not an absolute path"
- id: ontic.tools.scn.logs_only_the_log_dir
  covers:
    - ontic.tools.logs_read_only
  given:
    - "a log directory holding ontic.log, with an error at 09:10 and an info line at 09:20, and a symlink there to a file outside it"
  when:
    - "a session granted logs.* reads ../config/secret, an absolute path, the symlink, and ontic.log with pattern error and since 09:00"
  then:
    - "the first three are refused naming the log directory; ontic.log answers the 09:10 entry with its stack line under it and nothing else"
- id: ontic.tools.scn.show_ten_files
  covers:
    - ontic.tools.show_file
  given:
    - "a Triage PM session whose working folder holds a git repo with ten 150-line files under lib/"
  when:
    - "it calls thread.show_file with the ten files at lines 1-100"
  then:
    - "the result reads \"Shown to the owner: 10 files, 1,000 lines. Do not repeat their text.\" and names lib/f1.ex to lib/f10.ex, each at 1-100, with no line of their text"
- id: ontic.tools.scn.show_file_errors_per_file
  covers:
    - ontic.tools.show_file
  given:
    - "the same session, lib/f1.ex of 150 lines, no lib/gone.ex, and a .env in the repo"
  when:
    - "it shows lib/f1.ex at 1-20, lib/gone.ex, lib/f1.ex at 300-400 and .env"
  then:
    - "lib/f1.ex shows at 1-20, and each other file has one error line: no such file, a start past its end, and a refusal because it can hold secrets"
- id: ontic.tools.scenario.show_part
  covers:
    - ontic.tools.show_part
  given:
    - "A Triage PM session with its thread grant."
  when:
    - "The agent calls thread.show_part with a chart or a malformed chart."
  then:
    - "A valid chart returns a part reference and counts. A refused chart returns code, path and message."
```

```spec-verification
- kind: tagged_tests
  covers:
    - ontic.tools.swarm
    - ontic.tools.events
    - ontic.tools.thread_lifecycle
    - ontic.tools.thread_tidy
    - ontic.tools.propose_project
    - ontic.tools.entity_paths
    - ontic.tools.side_chat_reads
    - ontic.tools.thread_group
    - ontic.tools.thread_open
    - ontic.tools.ontology_reads_filter
    - ontic.tools.ontology_accounts
    - ontic.tools.remote_conversations
    - ontic.tools.watches
    - ontic.tools.pr
    - ontic.tools.remote_workers
    - ontic.tools.linked_brief
    - ontic.tools.reply_to_asker
    - ontic.tools.remote_messages
    - ontic.tools.passed_on
    - ontic.tools.message_files
    - ontic.tools.agent_key_only
    - ontic.tools.skill_pins
    - ontic.tools.show_image
    - ontic.tools.house_lines
    - ontic.tools.shared_write
    - ontic.tools.shared_list
    - ontic.tools.mcp_on_agent_endpoint
    - ontic.tools.bearer_required
    - ontic.tools.tokens_stored_hashed
    - ontic.tools.list_is_the_grant
    - ontic.tools.wire_names
    - ontic.tools.same_tools_every_harness
    - ontic.tools.memory
    - ontic.tools.look_grant
    - ontic.tools.owner_fields_held
    - ontic.tools.writes_attributed_to_turn
    - ontic.tools.report_groups_turn
    - ontic.tools.reads_scoped
    - ontic.tools.visibility_sweep_clean
    - ontic.tools.served_refs_recorded
    - ontic.tools.uncited_turn_marked
    - ontic.tools.status_deterministic
    - ontic.tools.status_sessions
    - ontic.tools.status_threads
    - ontic.tools.status_usage
    - ontic.tools.status_machine
    - ontic.tools.machine_switches
    - ontic.tools.operator_address
    - ontic.tools.status_elsewhere
    - ontic.tools.waiting_counts_own_items
    - ontic.tools.waiting_names_uncited_harnesses
    - ontic.tools.bw_configured_boards
    - ontic.tools.bw_links_from_bw_url
    - ontic.tools.mcpd_client_reads_only
    - ontic.tools.mcpd_token_never_logged
    - ontic.tools.mcpd_never_live_in_tests
    - ontic.tools.conversations_read
    - ontic.tools.logs_read_only
    - ontic.tools.routines
    - ontic.tools.show_file
    - ontic.tools.show_part
    - ontic.tools.show_part_html
    - ontic.tools.part_snap
```
