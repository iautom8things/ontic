# Work and personal

The owner's accounts and projects fall into two domains, work and personal. The marks pick where something starts. They stop nobody: the owner runs any agent, thread, worker or project on any login that is signed in on the machine.

Until 2026-12-26 the marks refused. A work login could not run a personal project, the chief of staff ran only on personal logins, and a login with no mark ran nothing personal. A machine with one login marked Work could not start the chief of staff at all. The owner ruled that out: Ontic may choose a sensible default, but it never refuses what its owner chose.

What is left is about agents. One that starts something on its own takes the default, and may not send a personal project to a work login the owner did not pick for it. A session on a work login also reads less: work, and the one personal project it was started for. Another machine or person still needs its own key.

Profile domains follow the owner's answers of 2026-12-04, which replace reading 10 of the refined plan:

| Harness | Profile | Domain |
| --- | --- | --- |
| Claude | work | work |
| Claude | k3 | work |
| Claude | personal | personal |
| Codex | work | work |
| Codex | team | personal |
| Codex | personal | personal |
| Grok | personal | personal |
| Antigravity | the one account, `default` | personal, and work on a host that serves work only |

A profile added later and left unmarked works like any other, and counts as work where a session needs a domain to read in. The chief of staff has no project and reads both domains on any login. Jira reads and refreshes through `sources.read` and `sources.refresh` run on work profiles or the default work profile on hosts without named profiles.

Agent messages may cross domains, but never silently (the owner's ruling of 2026-12-08, which overrules a hard refusal wall). A message from a session in one domain to a session in the other waits as a lightweight notice, "<Sender> wants to message <target>", that the owner answers with Allow once, Allow for this session or Deny. Same-domain messages go at once. No slash command is blocked.

Out of scope here: the worker setup picker (stage F renders it from the same function), how an approved `field_change` hold applies its change (stage C3), and one-way visibility across federated instances (a Should Have).

```spec-meta
id: ontic.domains
kind: policy
status: draft
summary: "Work and personal marks pick the login something starts on and refuse the owner nothing. Domains.default_runtime/1 takes a signed-in login of the project's domain, else an unmarked one, else the one that is there. Domains.agent_refusal/3 is the one rule left: an agent that saves a definition may not send a personal project to a work login the owner did not pick for it, while the machine has another of the same tool, and one that starts something is cautioned and asks in the chat. A session on a work login reads work and its own personal project, and an agent with no project reads both domains on any login. Profile domains follow the owner's table, and any later profile starts unmarked. Agent changes to a project or a mark apply at once and raise a report. Jira reads and refreshes run on work profiles or a profileless default work profile. Messages between the owner's own agents go at once in either domain."
surface:
  - "lib/ontic/autonomy.ex"
  - "lib/ontic/messages/one_domain.ex"
  - "lib/ontic/fleet/served.ex"
  - "lib/ontic/fleet/shown.ex"
  - "lib/ontic/domains.ex"
  - "lib/ontic/domains/account_marks.ex"
  - "lib/ontic/domains/account_mark.ex"
  - "lib/ontic/domains/antigravity.ex"
  - "priv/repo/migrations/20261227010000_add_account_marks.exs"
  - "priv/sqlite/migrations/20261227010000_add_account_marks.exs"
  - "priv/repo/migrations/20261226230000_let_any_login_hear_personal_wakes.exs"
  - "priv/sqlite/migrations/20261226230000_let_any_login_hear_personal_wakes.exs"
  - "priv/repo/migrations/20261212233015_create_domains_and_profile_grants.exs"
  - "priv/repo/migrations/20261212233016_add_domain_ids.exs"
  - "lib/ontic/projects.ex"
  - "lib/ontic/agents.ex"
  - "lib/ontic/runtime.ex"
  - "lib/ontic/spaces.ex"
  - "lib/ontic/spaces/space.ex"
  - "lib/ontic/projects/project.ex"
decisions:
  - ontic.decision.domain_rule
  - ontic.decision.owner_picks_any_login
  - ontic.decision.account_is_the_login
  - ontic.decision.one_launch_path
  - ontic.decision.one_tap_target
  - ontic.decision.friction_floor
  - ontic.decision.host_config_read_only
```

```spec-requirements
- id: ontic.domains.req.owner_any_login
  priority: must
  statement: "The owner may run any agent, thread, worker, helper or project on any login that is signed in on the machine: the agent page, New thread, New here, the composer's picker, Retry, a routine, a move into a project, and the same from a linked machine. The marks refuse none of it, ask no confirmation and need no setting first. A login with no mark works like any other and no page asks for one. Only a login the owner turned off refuses (`Domains.refusal/1`), and one that is signed out or not installed, each with what to do. A session hears its own wakes on any login: a watch, a PR event, a routine's result and a handoff reach it whatever its mark, and marking a login work while a session runs on it stops and clears nothing. A thread keeps its conversation when the owner moves it to another login."
- id: ontic.domains.req.agent_default
  priority: must
  statement: "An agent that starts, makes or changes something on its own takes the default login (`Domains.default_runtime/1`, `Domains.default_profile/2`). `Domains.agent_refusal/3` refuses it one thing: a login marked Work for a personal project, or for no project outside a work-only host, while the machine has another usable login of the same tool. On a machine with both domains a login with no mark counts the same for a personal project. The login the calling session runs on, and a login an agent of that project already runs on, are the owner's picks, so it may use them. On a machine whose only login is a work one it may use that. A saved definition is refused, with the project, the login and that only the owner can pick it. A start is cautioned instead (ontic.domains.req.crossing_caution)."
- id: ontic.domains.req.grant_parity
  priority: must
  statement: "Only Work and Personal exist. The database mirrors nullable domain IDs on legacy writes and projects stored profile mappings into Work grants for all marked profiles and Personal grants only for personal ones, for a rollback to an older release. The ledger records each grant change under the profile edit that caused it. No access check reads the grants. The database drops no message for a session's login and clears none when a mark changes."
- id: ontic.domains.req.plain_thread_any_profile
  priority: must
  statement: "A thread with no project on the plain chat agent runs on any login, as every thread does (ontic.domains.req.owner_any_login). The plain agent holds `thread.*` and the read-only `projects.list`, `status.threads`, `status.sessions` and `conversations.read`, which answer only what its session's domain may see (ontic.domains.req.scoped_reads, ontic.domains.req.thread_domain_now), and no mcpd mounts; its instructions read \"Use projects.list and status.threads for Ontic's projects and threads.\", and a deployed plain agent gains those grants and instructions once. A plain chat session always keeps its harness's full built-in tools on every harness and profile (the owner's ruling 2026-12-11: Ontic supplements native harnesses and never strips built-in tools from interactive chat sessions). `Ontic.Context.build/2` scopes its context to the session's domain."
- id: ontic.domains.req.thread_domain_now
  priority: must
  statement: "A thread sits in its project's domain, or with no project in its profile's, an unmapped profile counting as work (`Ontic.Threads.domain/1`), read as it is now. `threads.domain` keeps the domain it had when it was made, changed its project or changed its login. A thread with no project that was personal there stays personal when its login turns to work, by a new mark or by a switch, since what was said in it is personal. It turns to work only in a work project, and stays so when it is taken out of one. A switch before the first message goes by the new login, and a later one to a work login says in one line that the chat stays personal, on a linked machine's page too. A thread that arrives from another machine keeps it too. A work session's `status.sessions`, `status.workers` and uncited counts leave out every session whose thread now sits in personal outside the caller’s own project, even when the session itself ran on a work profile with no project: a plain thread started on a work profile and later filed under a personal project never shows its new title, or its old sessions, to a work session."
- id: ontic.domains.req.profile_domains
  priority: must
  statement: "`Domains.domain_of/1` returns work for Claude work, Claude k3 and Codex work, and personal for Claude personal, Codex team, Codex personal, Grok personal and the Antigravity account of the owner's table. On a host that serves work only the table has that account as work. An unmapped profile counts as work. Saving a note or toggling it leaves it unmapped for plain chat and starter activation. The owner may disable a profile and save an optional note without changing credentials or historical sessions. A disabled profile keeps its domain but is unavailable for launches, switches, automatic choices, helpers and active usage."
- id: ontic.domains.account_marks
  priority: must
  statement: "A Work or Personal mark belongs to the account a profile is signed in to (ontic.decision.account_is_the_login). `Ontic.Domains.AccountMarks.sync/0` keeps the mark of each account by its key in `account_marks`, with whether the owner made it and when, and writes it to every profile here that is signed in to the account, which is what the rest of Ontic reads. It picks the owner's mark before the system's, then the newest, from the account's last mark, the owner's marks in the linked machines' snapshots, and a mark made on a profile since. A machine linked for one domain only marks nothing as the other, and its mark counts only for an account that has none here or on a machine linked for both. A profile that signs in to another account takes that one's mark, or none. A login whose account is not known keeps the mark of its profile. It runs after a scan, a linked machine's snapshot and a change of a mark, and writes nothing when nothing changed."
- id: ontic.domains.antigravity_login
  priority: must
  statement: "Antigravity has one login on a machine, and its name is `default` on every host. Its mark says whose it is, never its name. Until 2026-12-28 it was `personal` and counted as personal. `Ontic.Domains.Antigravity.upgrade!/0` runs once with the seeds, before them, on a machine that had it, and writes down what was true. A mark of the old name goes to `default` with its switch and note, and one the owner made stays the owner's. With no mark it becomes Personal where the machine has personal among its domains. On a machine that serves work only it becomes Work, and the Antigravity sessions stored as personal become Work with it. There it stays Personal, and so do its sessions, when the owner or an agent marked it Personal, or when the machine holds anything else personal: a project, worker, board, graph node, space, watch or routine, a session of another harness or another login marked Personal. Settings then says at the login that the machine still holds something personal and offers Work with one tap. Both names always have the one mark, since a second one would turn an old private thread into work as soon as it took the new name. The change records the old value of each row it wrote, the sessions' too, and the log says how many sessions changed. From then on a mark or a switch written to one name is written to both, and pickers, Settings and the usage rings show it once. The host file's table may still say `personal`. It is read as `default` and writes over no stored mark. A definition or a thread saved with the old name takes `default` where the old name has no row. `Ontic.Agents.ProfileMoves` moves agents and threads to `default`. A conversation resumes across the two names, one that was open when Ontic stopped in its own row."
- id: ontic.domains.account_starts
  priority: must
  statement: "A thread or worker that starts here from another machine and names no profile takes the login here of the account it has there: the calling session's for `thread.open` and `workers.start`, and for New thread on that machine the login the same project's PM or the default chat runs on. The request carries only the account's key, and only to a machine that may see the login (`Ontic.Logins.key_for/2`). The harness has to be the same and the mark must not be the other domain's, else the default login applies. The answer names the account. The worker setup keeps the picked account when the owner changes the machine. A picker and Settings name a login by its account, or by its profile when the account is not known, and list each account once per machine."
- id: ontic.domains.req.launch_refuses
  priority: must
  statement: "`Runtime.start_session/2` checks that the owner left the profile on (`Domains.refusal/1`) before it issues an MCP bearer, builds the launch or starts a harness process. For one that is off it returns `{:error, {:refused, \"<Harness> <profile> is disabled. Enable it in Settings → Profiles and models.\"}}`, writes no `sessions` or `mcp_tokens` row, registers no session process and starts no OS process. No mark refuses a launch. A start for a key that is already live returns that session's id without asking again, since nothing launches. The session reader's Resume of an ended row, while the key has a row still live in the record with no process, returns `{:error, :live}` without asking either, and writes nothing. While `Ontic.Ops.ShipReceipt.held?/1` holds a logical key for an active deploy verification, `start_session/2` returns `{:error, :deploy_verifying}` and writes or starts nothing. A page that hears a refusal says why and what to do (`OnticWeb.ThreadLive.Thread.start_refusal/3`), naming a signed-out login or a missing CLI, and a linked machine's thread shows the same words with that machine's name."
- id: ontic.domains.req.one_launch_path
  priority: must
  statement: "Every session launch goes through `Runtime.start_session/2`: a chat's first message, `workers.start`, `Evals.run`, backfill extractor jobs, quota Retry and `Runtime.Recovery.run/2`. No other code starts a session process under the session supervisor. In a quiet boot (ontic.platform.quiet_boot) it answers `{:error, :quiet}` to each of them before it checks the profile. So a profile the owner turned off after a session started is checked again when Recovery relaunches that session."
- id: ontic.domains.req.scoped_reads
  priority: must
  statement: "`Domains.reads/1` gives the domain a session reads in: both for a login marked personal, and work for a work or unmarked one. An agent with no project, the chief of staff included, reads both on any login, and so does a helper it asks on that login; a plain thread reads what its login does. Archive, source and account tools check project access even when the caller omits the project. A node created in the session's own project takes that project's domain. The same project visibility rules apply when tools resolve a project by a 16-byte slug or by UUID. A work session may also read the personal project it runs in. This covers its own context, facts, nodes, boards, threads and workers. Its own boards are all that its project shows (`Ontic.Projects.BoardLinks.for_project/1`). One that the owner linked by hand is open also when it lies in another project's folder, and closes again with Unlink. Check every linked node and project. Exclude global personal data and every other personal project. Outside its own project a session that reads work gets no personal-domain node, no fact whose subject or object is a personal-domain node and no personal project from any agent read tool it holds. This covers the ontology reads (search, get, neighbors, facts, explain), the status tools, project reads and every read tool a later stage adds. Work profiles cannot discover, read or write personal bw boards through bw tools, source reads or worker starts. Nor can they start, list or wake a worker on an ad-hoc brief (ontic.workers.prompt_workers) whose project is personal, or, with no project, whose repo is: such a repo reads as unknown to the start, `workers.status` leaves the worker out, and a message to it after its session ended says a work login reads only its own project and resumes nothing. A worker with no project takes its repo's domain wherever Ontic reads a project's domain, `Runtime.start_session/2` and its resume included. Ontic refuses personal board paths and their subfolders, including paths under a personal project's folder, before probing disk. Refusals and board lists omit private paths. A board takes its domain only from configuration or the owner's saved choice. Missing values default to personal, and personal wins on disagreement. Project workdirs and slugs cannot change the domain. A session's own watches are always in its lists."
- id: ontic.domains.req.remote_message_notice
  priority: must
  statement: "A message from an agent on another machine carries the domain of the key it came with, or, when this machine pulled it, the domain the sending machine stored, which must be one of the domains peers.json gives that machine here. When its recipient here sits in the other domain, nothing wakes, resumes or starts and no inbox row is written: the deliver route answers 409 with the recipient's domain and name. Over a link that serves one domain it answers 422 as if nobody was there (ontic.domains.req.one_domain_messages). The sending machine then sends the message again at once under that domain, with no approval (ontic.domains.req.cross_domain_notice), when its link serves that domain. A work key alone cannot deliver to a personal project, and a personal key delivers there with no approval. When the other machine names the domain the message already came under, as an older release does for a personal project, sending it again changes nothing: the message fails once and wakes its sender with the reason. A machine that peers.json lists here without personal gets 422 and a sentence that says so for a personal message it pushes (ontic.access.req.peer_bearer). A work key's message to an ended worker outside its work list answers \"<ref> has no worker.\" and wakes nothing. A delivered message that crossed leaves the same ledger line as a local one, naming the target as the sender did. A domain the sending machine does not share with the target fails the message in words and wakes its sender with them, under the name the sender typed. A machine whose link is switched off, or whose peers.json entry Ontic refused, takes no message, and the answer says which of the two it is and what to ask the owner for. The name the peer gave stays out of the sender's rows. A message that an older build parked behind an approval stays parked until the owner answers: Allow sends it on, Deny and the end of its sender fail it and clear its body."
- id: ontic.domains.req.one_domain_messages
  priority: must
  statement: "Over a link that serves one domain, an agent's message of the other domain is refused at once: `messages.send`, `messages.reply` and `workers.message` answer their caller with the reason, and nothing is queued or sent under a domain that is not its own (`Ontic.Messages.OneDomain`). A sender and a recipient belong to the domain of their project, also on a login of the other domain, and only without a project to that of their login, a worker then to its repository's. The exception is a project the owner opened with the autonomy key `linked_messages`, off by default, which only the owner sets and no agent override replaces. Its agents write over the link under the link's domain, and a message from there reaches them, but does not start an ended worker, and it takes no start and no file with a message. What else the switch opens is ontic.access.req.shared_project. The switch is read on the machine that has the project. The refusal names the switch and its page, and does not name the other domain. To a closed project the receiving machine answers as if nobody was there, also for a worker that ended or was stopped there and for a name that a closed agent shares, and nothing of a file that came with a refused message stays on its disk. What waits in the outbox is asked again before it or its files leave, pushed or pulled, so a message refused after the owner narrowed the link or closed the project fails and tells its sender why. A swarm's message, and one passed on for another machine, keeps the domain it came with. A link for both domains, messages on one machine and what the owner writes from a page stay as they are. The chief of staff's own messages are ontic.domains.req.chief_messages, and those to an Operator ontic.domains.req.operator_messages."
- id: ontic.domains.req.uneven_link
  priority: must
  statement: "Each machine's own peers.json entry says what the other one may see there, so the two entries of a link can differ. Each tells the other its entry in the header `x-ontic-serves`, on every request once a key goes with it and on every answer after the key matched, and it counts from that request on (`Ontic.Fleet.Served`). What agents do goes by the domains that both entries have: messages in both directions, also pushed, fetched and passed on, the lists, conversations, facts, tickets and workers they read, starts, swarms, events, the sync of facts, the lead pins that a snapshot brings, and questions over an open stream. So with work and personal here and work alone there, agents on both sides have a link for work alone, a project shared with work-only machines stays reachable both ways (ontic.access.req.shared_project), and the agent key for personal gets 422 with a sentence that says which machine does not allow it. The owner's pages go by what the machine that answers allows (`Ontic.Fleet.Shown`), so one machine can show all of the other while it lets that one see only work. A project that the owner shares there (`linked_messages`) still has one lead: that machine's full list marks it `opened`, and the pins of ontic.agents.lead_pin cross for it also when the entry here lacks its domain. Rows that only the owner's pages may show reach no agent's list, brief or tool from what is kept here. What a machine names of its own things to the other one goes by its own entry. With no domain in both entries nothing of agents crosses, and the answer says so. A machine that has not said its entry, as an older Ontic, counts as if it were the entry here, and what it says never gives agents more than the entry here."
- id: ontic.domains.req.chief_messages
  priority: must
  statement: "Over a link for work only, a chat of the chief of staff itself writes to any agent that a work message reaches there, with `messages.send` and `messages.reply` and with no approval or switch (`Ontic.Messages.Chief`). It also writes to the chief of staff there, on any login, and that one writes back or first. One that may use the link anyway, as on a work login, goes the ordinary way with the mark `by_chief`. Every other personal sender stays refused but to the Operator there (ontic.domains.req.operator_messages), its helpers and side chats included. The text crosses with the agent's name and the session id, and no thread title, project, folder or file. A file is refused in words. The secret scan reads the text before it is queued and again before it leaves: a secret it finds stops the message and the reason names its kind, and a scan that fails or takes over three seconds stops nothing. The message goes to `POST /peer/v1/agent/messages/from-chief` with the work key, or is fetched, and says that it is personal, so an older Ontic refuses it and the sender reads that the machine has to be updated. The receiving machine takes it only from a link that carries work, sets the domain itself, reaches no personal project with it and puts a line before the text that names the owner's chief of staff, an agent on that machine, and says that it is no approval by the owner. A command in it runs nowhere. The agent that got the message, or the worker of its name, answers in the chat that wrote it, with text alone, while the link carries work. Anybody else who names that chat reads who may write there. Nothing personal starts on the other machine by this: a start, a thread and a move stay as they are. Nothing else opens: that chat, its thread and the owner's personal projects, files and facts stay closed to the other machine."
- id: ontic.domains.req.operator_messages
  priority: must
  statement: "Over a link for work only, every personal agent, as a chat, a worker or a helper, writes to the Operator there (`Ontic.Operator`) with `messages.send` and `messages.reply`, and with no approval or switch (`Ontic.Messages.ToOperator`). Every other agent there stays closed to it, and the chief of staff keeps its own way (ontic.domains.req.chief_messages). As on that way the text crosses with the agent's name and the session id and with no file, thread title, project or folder, and the secret scan reads it before it is queued and again before it leaves. The message goes to `POST /peer/v1/agent/messages/to-operator` with the work key, or is fetched, and says that it is personal, so an older Ontic refuses it and the sender reads that the machine has to be updated. The receiving machine takes it only from a link that carries work, sets the domain itself, gives it to its Operator and to nobody else, whatever stands under that name, and only when that Operator is of work, so the one of a machine for both domains is as nobody. It puts a line before the text that says that it is from a personal agent on that machine and is no approval by the owner. A command in it runs nowhere. The session of the Operator that got the message answers in the session that wrote it, with text alone, while the link carries work, and starts no worker that has ended. It hears the agent's name again and nothing else. To a personal agent that did not write to it, it writes nothing. Nothing personal starts or is stored there but the message."
- id: ontic.domains.req.remote_agent_scope
  priority: must
  statement: "An agent on another of the owner's machines reads and acts here in its peer key's domain only: `Ontic.Bw.scope/1` maps a `:remote_agent` actor to `{:agent, domain}`, never to every board, so a work key never reads a personal board, and `workers.status` over a work key leaves out every personal worker. A personal key reads both, except over a link for personal alone, where it reads what is personal (ontic.access.req.one_domain_link). On the sending machine, a call with `instance` uses the key of the caller's domain, or, when the peer or the worker is only in the other one, that domain's key: a message goes at once, and a start, or any call of a work session to a peer that serves only personal, answers the caution of ontic.domains.req.crossing_caution first and sends nothing."
- id: ontic.domains.req.remote_operator_launch
  priority: must
  statement: "A worker or thread the owner starts on another of their machines from this one (ontic.workers.remote_operator) is decided by the receiving machine: its `Workers.start/3` runs as `{:owner, \"peer:<name>\"}` through its own `Runtime.start_session/2`. The owner may pick any login that machine lists. A refused start answers 422 with that machine's words, having started no harness and written no session, and this machine shows them."
- id: ontic.domains.req.autonomy_grants
  priority: must
  statement: "`Ontic.Autonomy` governs per-project default autonomy (`projects.autonomy`) and per-agent overrides (`agent_versions.autonomy`, where an absent or nil key inherits the project default and an explicit value overrides it). Only the owner may update autonomy (`Projects.update_autonomy/2,3`, `Agents.update_autonomy/2,3`, or owner updates); agent actors are refused with `:owner_only`, and every owner update refreshes live session gate rows (`Gate.Rows.refresh_for_project/1`, `refresh_for_agent/2`) and triggers `Mcpd.Sync.trigger/0` so grants and revocations take effect immediately. A session with no process at that moment, as an idle one after a restart or a helper that is picked up again, keeps the version it ran on but reopens with the autonomy of its agent's current version. Supported keys cover Slack (`slack_reply`, `slack_post`, `slack_react_mark`, `slack_channels`), Jira (`jira_comment`, `jira_transition`, `jira_edit`, `jira_projects`), `cross_domain`, `linked_messages` (ontic.domains.req.one_domain_messages and ontic.access.req.shared_project, where an agent's own override does not count), `routines_auto`, and `outside_agents` (for `:ask` mode; `:run_free` always allows outside agents). `Autonomy.to_mcpd_grants/1` encodes the live `mcpd` wire format (`scopes`, `slack_channels`, `jira_projects`, always including `scopes` even when empty for instant revocation), and `Mcpd.Sync.extra_claims/2` attaches `ag`, `pr`, and `auto` to Tier B session claims. Hard security floors (`slack_usergroups_*`, `relay`, every server except Slack and Jira, and secret-flagged outbox drafts) are never auto-approved."
- id: ontic.domains.req.owner_only_fields
  priority: must
  statement: "Only the authenticated owner can mutate autonomy grants, through a ledger change. Refuse an agent setting autonomy in either direction. Agent updates to project domain or profile domain apply directly and open non-blocking `agent_changed` / `report` items instead of blocking `field_change` holds; legacy `field_change` holds still apply or deny cleanly when decided by the owner. A display name never confers that permission."
- id: ontic.domains.req.other_fields_act
  priority: must
  statement: "A session on a work login changes neither the slug nor the working folder of its own personal project, since they select the board it reads. Outside these restrictions, an agent's change to any other field applies at once and creates no hold: an agent's instructions, skills, harness, model, permission, profile, tools or mcpd mounts as a new agent version, and a project's move from work to personal or a change to its name, slug, kind, workdir or lead agent. Each reaches the owner as an `agent_changed` pending item naming the change, which holds the values before it and offers Restore to them. Project Restore checks that the item is still open under lock before changing any project field. A login an agent may not pick on its own is refused at save (ontic.domains.req.agent_default). A repo project's working folder is the repo's checkout: an agent's change to it is refused as a changeset error on workdir and saves nothing, while the owner's applies."
- id: ontic.domains.req.agent_projects_personal
  priority: must
  statement: "A project an agent creates keeps an explicitly requested domain (`:work` or `:personal`, constrained to `:work` on a work-only host) and defaults to the calling session's domain when omitted. A project the owner creates keeps the domain they pick."
- id: ontic.domains.req.repo_domain
  priority: must
  statement: "The repo catalog classifies each checkout before deduplicating. A saved board supplies its domain, with an explicit personal rule taking precedence over a work board. Otherwise the longest matching path rule applies. A work prefix needs an allowlisted remote owner unless the rule names the checkout exactly. Missing evidence defaults to personal. A project asks for its own folder through `Ontic.Repos.Domain.takes?/4`, which lets a repo with no remote at all among the work folders be work too, so a new work project can begin there. A remote of another owner, a personal rule and a personal board still refuse it. When checkouts of one repo disagree, the catalog entry is personal."
- id: ontic.domains.req.project_node_domains
  priority: must
  statement: "A project domain change, whether applied directly or by approving a hold, updates the project's own node, its repo node if owned by that project, and all active nodes owned by the project in the same ledger change. Changes take any required locks in order, first project ownership, then profile mappings, then project decisions. Direct updates and approved domain holds take the exclusive owner lock before writing the project row, even when the slug also changes. The change prevents new decision attachments during discovery, then locks the owning project and each project named on its decision notes in sorted order. Held profile changes take the same profile lock as direct updates. Neither change can alter visibility during patch publication. A repo node owned by another project keeps its domain."
- id: ontic.domains.req.runs_on_grid
  priority: must
  statement: "The Runs on grid on /agents/new and /agents/:slug lists every enabled profile of the chosen harness with its domain, \"No domain\" for an unmarked one, and its account. Every one that is installed and signed in can be picked for any agent. A profile that is signed out stays listed but disabled with how to sign in. Once `Ontic.HostCatalog` has answered, the grid also lists the profiles active on this machine, and a profile it lacks stays listed but disabled, reading \"Not installed on this machine\" in place of its domain; a harness with none of its profiles here reads the same. On a profileless machine Claude and Codex list their default profile. A new agent starts on the default for its project (ontic.domains.req.default_runtime) until the owner picks one, and a line under the project says which kind that is and that any profile can run it. The rows read every profile domain in one query and the catalog from memory, so a grid of any size costs the same queries."
- id: ontic.domains.req.retry_list
  priority: must
  statement: "A turn that ended on a quota or an expired login offers \"Retry on <profile>\" for every enabled, signed-in profile: those of the project's own domain first, then the other domain's, so one quick tap never moves a project's work to a login of the other domain. In each domain the same program goes first, then the project's defaults (`Domains.default?/2`), then the most headroom by `agent-usage --headroom`, with the profile that ended last. Without a project only the defaults and the headroom order them, with the profile that ended last. The first one is selected, on a worker's card, in a thread and for both on a linked machine. Retry launches through `Runtime.start_session/2`, so a retry request that names a disabled profile is refused and starts nothing."
- id: ontic.domains.req.default_runtime
  priority: must
  statement: "`Domains.default_runtime/1` picks the runtime a new agent of a project, a domain or no project starts on, among the logins of this machine that are installed, signed in and enabled: one marked with the project's domain, else an unmarked one, else the one that is there. No project counts as personal. `config :ontic, Ontic.Domains, defaults:` for the domain (Claude Opus on work for work, on personal for personal and for no project) comes first unless that profile is marked with the other domain; after it the order of the enabled harnesses counts, each on its default model. `Domains.default_profile/2` answers the same for one harness. `installed?/2` holds for Claude, Codex and Grok when the profile resolves through its registry, and for Antigravity only when Ontic's configured shims hold an `agy` that exists. A host with no such login answers `{:error, {:no_allowed_profile, domain}}`."
- id: ontic.domains.req.crossing_caution
  priority: must
  statement: "An agent that starts another (`helpers.ask`, `helpers.council`, `flows.start`, `workers.start`, `thread.open`) in the other domain, here or on a linked machine, is not refused and opens no approval (`Ontic.Domains.Crossing`). That is a personal project from a session that reads work, a work project from a personal one, or a personal project on a login that the owner did not pick for it and that is marked Work, or on a machine with both domains not marked at all. The tool answers a caution that names what crosses, starts nothing and tells the agent to ask the owner in the chat. Called again with `owner_agreed`, it starts, and the yes counts for the whole thread, also in its later sessions (`domain_crossings`). The agent's word alone is not enough: the yes counts only when the owner sent a message in the thread, or answered a question there, after the caution. A no does not count, nor does what they said before it, also once the agent has read the message and its text is gone. A message from another agent does not count, nor one that a program wrote with the owner's key. A helper asks in the thread at the top of its line, through its answer. `autonomy.cross_domain` and an allowance for the session cross without asking. A login that is off is still refused, and a ticket on a personal board reads as not found to a work session until its thread has the yes."
- id: ontic.domains.req.cross_domain_notice
  priority: must
  statement: "Messages between the owner's own agents (`messages.send`, `messages.reply`, `workers.message`) wait for no approval. One whose sender session's domain differs from its recipient's delivers at once and leaves one ledger line, \"Cross-domain <tool> (<from> -> <into>) to <agent>\". Local messages use each participant's launch domain or, for an unopened chat, its profile domain. The answer to a work session names no personal thread. A post to other people, such as a Slack or Jira draft, is no such message and keeps its approval. A `cross_domain` hold that an older build opened still works: Allow delivers the held message from its original sender, Deny delivers nothing and tells the sender, and the end of the sender or of the live target withdraws it. After a restart its answer wakes an idle chat or worker only on its original session and saved profile, or waits in that session's inbox."
- id: ontic.domains.req.jira_work_only
  priority: must
  statement: "`sources.read` and `sources.refresh` fetch a Jira source only for a session on a work profile, Claude work or Codex work, or on the default profile when `Ontic.Runtime.Profiles.profileless?/0` is true and the profile belongs to the work domain. Other profiles are refused before Ontic calls mcpd. Every Jira read Ontic makes through mcpd, `jira_search` and `jira_get_issue` from these tools and from the backfill, sends `X-Mcpd-Profile: ontic-work` on each request, because mcpd's jira mount answers only the profiles its config lists. The name comes from `Ontic.Mcpd.Client.work_profile/0`, the one place `Ontic.Holds.Sender` takes it from too. A Slack read sends no profile, since mcpd does not fence the slack mount. Slack, bw and upload reads through `sources.read` are not limited by this rule."
- id: ontic.domains.req.work_host_no_project
  priority: must
  statement: "On a host whose instance serves work only (`Ontic.Instances.work_default?/0`), no project counts as work wherever a default is picked: `default?/2`, `snapshot/1` and `default_runtime/1`. So the work seed set's the Operator and helper template, which have no project, start on the host's work profile. The owner may still run anything on a personal login there."
- id: ontic.domains.req.board_domain_no_project
  priority: must
  statement: "A ticket worker on no project takes its board's domain. `Workers.start/3` picks the default login for that domain before any worktree, queue row or bearer, so a work-board ticket on no project starts on a work profile and a personal-board one on a personal profile. It stores the domain on the worker row for the launch and any resume, and `workers.status` with work_only lists the worker when the board is work. The /workers setup picker reads the same domain for such a ticket."
- id: ontic.domains.req.peer_domains
  priority: must
  statement: "Another machine's things read under the domain focus by their own domain. GET /peer/v1/snapshot names each agent's and worker's stable key (chat:<agent id>, thread:<thread id> or worker:<ticket ref>) and each agent's, worker's and waiting item's domain (work, personal or none), the way this machine's own pages read them (OnticWeb.DomainFocus), and ?domains=work or ?domains=personal leaves out the other domain's rows, keeping the rows with none. Ontic.Fleet.Remote reads each row's domain, else the peer's one allowed domain, so a peer that serves both domains shows each row under its own. A snapshot read asks for every domain the peer allows under any focus, so what waits there counts here. A work host such as annex may list a peer that serves both in peers.json: under All it shows that peer's personal threads, projects and workers, and hides them on Work in every open tab, except a thread that needs the owner. Nothing fences them on a link that allows both domains (one that allows a single domain is ontic.access.req.one_domain_link): a personal thread or project of that peer opens and takes messages under any focus, and on a work host its header's second line reads 'Runs on' and the peer's <.instance_tag>, in place of the title line's tag, so the machine shows once with its mark, with no dialog or refusal."
- id: ontic.domains.req.link_logins
  priority: must
  statement: "The domains ticked for a link decide its logins too. When a link serves one domain (`Ontic.Instances.only_domain/1`), nothing that the other machine asks for runs here on a login marked with the other one: no worker, no retry and no thread. The answer is \"This link is for Work only. Name a work login, or none.\" (`Ontic.Domains.link_refusal/2`), nothing starts, and nothing is written. A login without a mark serves both. A queued worker is checked again when it starts, by the link as it is then. A link with both domains, a machine that is not listed and everything that starts on this machine keep `Ontic.Domains.agent_refusal/3`."
- id: ontic.domains.req.spaces
  priority: must
  statement: "A space is a label inside Work or Personal, never a third domain. Ontic.Spaces writes spaces through Ontic.Ledger.transact/4 (create, rename, delete, restore and moving a project in or out), keeps the live ones in persistent_term, which Ontic.Ledger.Listener warms at boot and refreshes on every change to spaces, so reading them costs no query, and sets no most: a new space takes the tint the fewest live spaces wear, so past four they share (space-1 to space-4, look tokens paired at 4.5:1 on canvas, shelf, raised and well and 0.06 apart from each other and the domain tints). A slug is unique among live spaces and never all, work or personal. projects.space_id references (spaces.id, spaces.domain) through the composite key projects_space_wall on (space_id, domain), so Postgres refuses a project whose domain differs from its space's; a project whose domain changes (an edit through Ontic.Projects.update/4, Move to personal, or an approved field_change hold) leaves its space in the same write, and the default login of a project in a space is the space's domain's. A space that holds projects deletes only by moving them back to its domain in the same change, and restore/2 brings both back, under the next free slug when another space took its name. The domain focus narrows to a space (ontic.web.shell.req.domain_switch) and never fences one."
- id: ontic.domains.req.focus_never_fences
  priority: must
  statement: "The domain focus (ontic.web.shell.req.domain_focus) is a view. It hides the other domain's items from lists, feeds and search, never one that waits on the owner, and refuses nothing: under any focus /chat/:slug, /projects/:slug, /agents/:slug and /sessions/:id of either domain answer 200 with no refusal or notice, the focus changes no stored domain, and launches, reads and messages do not follow it. The owner switches the focus at any time with one tap."
- id: ontic.domains.req.starter_no_private_profiles
  priority: must
  statement: "On a starter host (`Ontic.Instances.starter?/0`), `Ontic.Domains.ProfileDomain.table/0` and `Ontic.Domains.table/0` return `[]` so `Ontic.Domains.seed!/1` inserts no private profile mappings and UI pickers never list private profiles. `Ontic.Runtime.Profiles.list(:antigravity)` returns `[\"default\"]` only for enabled Antigravity after native verification or successful registry discovery. Registry discovery checks the configured pin first. Without a pin it checks the configured `agy` shim. With neither configured it searches the service path for an executable `agy` outside checkouts. Otherwise the list is `[]` and never exposes `\"personal\"`. `Ontic.Domains.default_runtime/1` never falls back to hardcoded private profiles (`work`, `personal`), selecting only from explicit `:defaults` config or the enabled, installed and signed-in profiles of this machine, marked or not (ordered by `Ontic.Instances.enabled_harnesses/0` preference), returning `{:error, {:no_allowed_profile, domain}}` when none matches. Home and Work-only hosts keep the owner's table including `{:codex, \"team\", :personal}`."
- id: ontic.domains.without_profiles
  priority: must
  statement: "A Home or Work-only host where the CLIs run without profiles (`Ontic.Runtime.Profiles.profileless?/0`) has no named login of Claude or Codex. `Ontic.Domains.table/0` lists there only the logins of the host's file that `Ontic.Runtime.Profiles.list/1` finds, and gives `default` of Claude and Codex the host's own domain: Work where it serves work only, Personal where it serves personal only. With both domains `default` stays unmarked and Settings asks. A mark the file or the owner gave `default` wins. Rows of named logins that are stored stay stored, since old sessions and the domain rules read them, and Settings and the Runs on grid leave them out. `HostDefaults.profile/0` is `default` there, so no text or seeded agent names a login the host does not have. Reading Jira follows the mark as before: `default` could read it there while it had no mark, and nothing gains a write."
- id: ontic.domains.req.archived_excluded_from_active_lists
  priority: must
  statement: "`Ontic.Projects.list/1` and `Ontic.Agents.list/1` omit rows with `archived_at` set by default while preserving domain read scoping (`as:`); passing `include_archived: true` returns archived rows under the same domain read scope. Archiving or unarchiving an agent via `Ontic.Agents.archive/2` or `Ontic.Agents.unarchive/2` broadcasts `{:thread_changed, {:chat, slug}}` on `Ontic.Agents.Presence.topic()` so active thread and rail lists update immediately."
```

```spec-scenarios
- id: ontic.domains.scn.chief_on_the_only_login
  covers:
    - ontic.domains.req.owner_any_login
    - ontic.domains.req.agent_default
  given:
    - "a machine whose one Claude login is marked Work"
  when:
    - "the owner opens New here and says hi to the chief of staff, and does the same from a linked machine"
  then:
    - "each starts a session on that login and gets an answer"
- id: ontic.domains.scn.owner_moves_chief
  covers:
    - ontic.domains.req.owner_any_login
  given:
    - "a machine with one login marked Personal and one marked Work, and the chief of staff on the personal one"
  when:
    - "the owner picks the work one in the composer"
  then:
    - "the thread runs there with no refusal, question or setting, and the chief still reads both domains"
- id: ontic.domains.scn.agent_keeps_personal_off_work
  covers:
    - ontic.domains.req.agent_default
  given:
    - "the same machine and a personal project none of whose agents run on the work login"
  when:
    - "an agent on the personal login starts a worker or helper of that project and names the work login"
  then:
    - "the call says only the owner can pick a work login for that project, and starts nothing"
- id: ontic.domains.scn.disabled_profile_refused
  covers:
    - ontic.domains.req.launch_refuses
    - ontic.domains.req.one_launch_path
    - ontic.domains.req.retry_list
  given:
    - "a profile the owner turned off after a session ran on it"
  when:
    - "a chat's first message, Recovery, the session reader's Resume and a forged Retry name it"
  then:
    - "each hears that the profile is disabled and where to enable it, and nothing starts"
- id: ontic.domains.scn.space_keeps_wall
  covers:
    - ontic.domains.req.spaces
  given:
    - "a personal space Homelab with a personal project in it, a work project and every mapped profile"
  when:
    - "the work project is moved into Homelab, the personal project's domain is set to work by SQL, and the default is asked for each project in a space on each profile"
  then:
    - "the move is refused as the wrong wall, Postgres refuses the domain change on projects_space_wall, and default?/2 for each project equals default?/2 for its space's domain on every profile"
- id: ontic.domains.scn.focus_direct_links
  covers:
    - ontic.domains.req.focus_never_fences
  given:
    - "the focus set to Work, a personal project with its PM and a personal session"
  when:
    - "the owner opens /projects/<personal slug>, /chat/<personal PM> and /sessions/<personal session id> from their links"
  then:
    - "each page loads 200 with no refusal, and the project's domain stays personal"
- id: ontic.domains.scn.profile_table
  covers:
    - ontic.domains.req.profile_domains
  given:
    - "profile_domains seeded from the owner's table of 2026-12-04"
    - "no profile_domains row for the Claude profile contractor"
  when:
    - "Domains.domain_of/1 runs for {claude, work}, {claude, k3}, {claude, personal}, {codex, work}, {codex, team}, {codex, personal}, {grok, personal}, the Antigravity account and {claude, contractor}"
  then:
    - "it returns work, work, personal, work, personal, personal, personal, personal and work, in that order"
- id: ontic.domains.scn.launch_allowed
  covers:
    - ontic.domains.req.launch_refuses
  given:
    - "Triage PM on Support triage, a work project"
    - "a fake harness that records every start"
  when:
    - "Runtime.start_session/2 is called for Triage PM on Claude work"
  then:
    - "mcp_tokens has one new row for the session and the fake harness recorded one start"
- id: ontic.domains.scn.work_session_reads
  covers:
    - ontic.domains.req.scoped_reads
  given:
    - "a personal-domain node Agent environment with a fact whose value holds CANARY-PERSONAL"
    - "a work-domain node Support triage with a fact whose value holds CANARY-WORK"
    - "a fact linking Support triage to Agent environment"
  when:
    - "a Triage PM session on Claude work calls ontology.search for CANARY, ontology.neighbors of Support triage, ontology.facts, ontology.explain and status.project over /mcp"
  then:
    - "no response holds CANARY-PERSONAL, the Agent environment node or the linking fact"
    - "ontology.search returns the CANARY-WORK fact"
- id: ontic.domains.scn.personal_session_reads
  covers:
    - ontic.domains.req.scoped_reads
  given:
    - "the same three facts"
    - "the chief of staff running on Claude personal"
  when:
    - "the chief of staff session calls ontology.search for CANARY over /mcp"
  then:
    - "the response holds both the CANARY-PERSONAL fact and the CANARY-WORK fact"
- id: ontic.domains.scn.permission_acts_and_reports
  covers:
    - ontic.domains.req.other_fields_act
  given:
    - "Triage PM with permission ask, at version 3"
  when:
    - "a chief of staff session calls agents.update to set Triage PM's permission to run_free"
  then:
    - "Triage PM is at version 4 with permission run_free"
    - "no field_change hold exists, and one agent_changed pending item names the change and offers Restore"
    - "the tool answer tells the agent the change applied"
- id: ontic.domains.scn.project_to_personal_acts
  covers:
    - ontic.domains.req.other_fields_act
  given:
    - "Support triage in the work domain"
  when:
    - "a chief of staff session calls projects.update to set Support triage's domain to personal"
  then:
    - "Support triage is personal, no field_change hold exists, and one agent_changed pending item names the change"
- id: ontic.domains.scn.owner_applies
  covers:
    - ontic.domains.req.owner_only_fields
  given:
    - "Triage PM at version 3 with the mcpd mounts slack and jira"
  when:
    - "the owner removes the jira mount on /agents/triage-pm and saves"
  then:
    - "Triage PM is at version 4 with only the slack mount"
    - "no field_change hold exists"
- id: ontic.domains.scn.instructions_act
  covers:
    - ontic.domains.req.other_fields_act
  given:
    - "Triage PM at version 3"
  when:
    - "a chief of staff session calls agents.update to change Triage PM's instructions"
  then:
    - "Triage PM is at version 4 with the new instructions"
    - "no hold exists and one agent_changed pending item names the change"
- id: ontic.domains.scn.agent_created_project
  covers:
    - ontic.domains.req.agent_projects_personal
  given:
    - "no project named Garage cleanup or Vendor audit"
  when:
    - "a chief of staff session calls projects.create for Garage cleanup with domain work"
    - "the owner creates Vendor audit with domain work on /projects/new"
  then:
    - "Garage cleanup is stored in the personal domain"
    - "Vendor audit is stored in the work domain"
- id: ontic.domains.scn.grid_profileless_machine
  covers:
    - ontic.domains.req.runs_on_grid
  given:
    - "a profileless machine whose catalog lists Claude default, Codex default, the Antigravity account and no Grok profile"
  when:
    - "the owner opens /agents/new"
  then:
    - "Claude lists default as a pickable row, and Claude work is disabled and reads \"Not installed on this machine\""
    - "the Grok harness is disabled and reads \"Not installed on this machine\", and Antigravity stays enabled"
- id: ontic.domains.scn.jira_read
  covers:
    - ontic.domains.req.jira_work_only
  given:
    - "Jira issue TRI-42 as a source of Support triage"
    - "a fake mcpd client that records every call"
  when:
    - "sources.read for TRI-42 is called from Triage PM sessions on Claude work, on Codex work and on Claude k3"
  then:
    - "the Claude work and Codex work sessions each get TRI-42 through one recorded mcpd call"
    - "the Claude k3 session gets a refusal and the fake client records no call for it"
- id: ontic.domains.scn.jira_refresh_and_slack
  covers:
    - ontic.domains.req.jira_work_only
  given:
    - "Support triage with Jira refresh marks and a Slack thread source"
    - "a fake mcpd client that records every call"
  when:
    - "a Triage PM session on Claude personal calls sources.refresh for Support triage's Jira source"
    - "a Triage PM session on Claude k3 calls sources.read for the Slack thread"
  then:
    - "the refresh is refused and the fake client records no Jira call"
    - "the Slack read returns the thread through one recorded mcpd call"
- id: ontic.domains.scn.cross_domain_notice
  covers:
    - ontic.domains.req.cross_domain_notice
  given:
    - "the chief of staff on Claude personal and Triage PM on Claude work, each with a session"
  when:
    - "the chief sends Triage PM a message, and Triage PM sends one back"
  then:
    - "each arrives at once, with no hold, and leaves one line in the ledger"
    - "a message the chief sends the Operator, also personal, arrives at once and leaves none"
```


```spec-verification
- id: ontic.domains.vrf.tagged_tests
  kind: tagged_tests
  covers:
    - ontic.domains.req.owner_any_login
    - ontic.domains.req.agent_default
    - ontic.domains.req.plain_thread_any_profile
    - ontic.domains.req.thread_domain_now
    - ontic.domains.req.peer_domains
    - ontic.domains.req.remote_message_notice
    - ontic.domains.req.one_domain_messages
    - ontic.domains.req.uneven_link
    - ontic.domains.req.chief_messages
    - ontic.domains.req.operator_messages
    - ontic.domains.req.remote_agent_scope
    - ontic.domains.req.repo_domain
    - ontic.domains.req.project_node_domains
    - ontic.domains.req.profile_domains
    - ontic.domains.antigravity_login
    - ontic.domains.req.launch_refuses
    - ontic.domains.req.one_launch_path
    - ontic.domains.req.scoped_reads
    - ontic.domains.req.owner_only_fields
    - ontic.domains.req.other_fields_act
    - ontic.domains.req.agent_projects_personal
    - ontic.domains.req.work_host_no_project
    - ontic.domains.req.board_domain_no_project
    - ontic.domains.req.runs_on_grid
    - ontic.domains.req.retry_list
    - ontic.domains.req.jira_work_only
    - ontic.domains.req.default_runtime
    - ontic.domains.req.cross_domain_notice
    - ontic.domains.req.crossing_caution
    - ontic.domains.req.focus_never_fences
    - ontic.domains.req.remote_operator_launch
    - ontic.domains.req.spaces
    - ontic.domains.req.starter_no_private_profiles
    - ontic.domains.without_profiles
    - ontic.domains.req.autonomy_grants
    - ontic.domains.req.grant_parity
    - ontic.domains.req.archived_excluded_from_active_lists
```
