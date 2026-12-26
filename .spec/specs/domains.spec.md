# The domain rule

Work profiles need owner permission to run a personal project. The owner's accounts fall into two domains, work (Northwind) and personal. A personal account may serve a work project. The owner can allow work profiles on one personal project without sharing it with other work sessions.

The architecture checked the rule only at launch, and agents could change its inputs (04a T11). An agent holding `projects.update` could move a personal project to work and switch the rule off for it. An agent holding `agents.update` could move any definition, its own included, onto another profile, grant itself mcpd mounts or set itself to run free. Agent reads were unscoped, so a session on a work profile could search personal facts. Recovery relaunched a session on its stored profile without asking the rule again.

This subject closes each gap. `Ontic.Domains.allowed?/2` decides inside `Ontic.Runtime.start_session/2`, the only launch path, so every caller gets the same answer at the moment it launches. The Runs on grid and the quota Retry list ask the same function, so the page never offers a profile the launch would refuse. Agent read tools drop personal-domain rows for a session on a work profile. An agent's change that would widen the rule, a project moving from personal to work or any profile's domain, waits for their approval; its other definition changes act and report. The intent is that no launch, picker, read or agent edit lets personal context reach a work account without their tap.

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
| Antigravity | the one account | personal |

A profile added later and left unmapped counts as work. A work profile can still serve triage, a work project, so the build never waits on a mapping, and it can never serve a personal project by accident. The chief of staff has no project and reads both domains, so it runs only on personal profiles. Jira reads and refreshes through `sources.read` and `sources.refresh` run on work profiles or the default work profile on hosts without named profiles.

Agent messages may cross domains, but never silently (the owner's ruling of 2026-12-08, which overrules a hard refusal wall). A message from a session in one domain to a session in the other waits as a lightweight notice, "<Sender> wants to message <target>", that the owner answers with Allow once, Allow for this session or Deny. Same-domain messages go at once. No slash command is blocked.

Out of scope here: the worker setup picker (stage F renders it from the same function), how an approved `field_change` hold applies its change (stage C3), and one-way visibility across federated instances (a Should Have).

```spec-meta
id: ontic.domains
kind: policy
status: draft
summary: "Personal projects refuse work profiles unless their owner opts in. Domains.allowed?/2 decides inside Runtime.start_session/2 for every caller, the Runs on grid and the quota Retry list disable or leave out what it forbids, and a work-profile session reads work facts and its own explicitly shared project while the chief of staff on a personal profile reads both. Profile domains follow the owner's table: Claude work and k3 are work, Claude personal is personal, Codex work is work, Codex team and personal are personal, Grok personal is personal, the Antigravity account is personal, and any later unmapped profile counts as work. When an agent moves a project from personal to work or changes a profile's domain, the change becomes a field_change hold they approve with one tap; an agent's other changes, permission, profile, tools and mcpd mounts included, apply at once and raise an agent_changed item with Restore; a project an agent creates starts personal. An unmapped profile's disabled row offers Mark personal. Jira reads and refreshes run on work profiles or a profileless default work profile. An agent message from one domain to the other waits as a cross_domain hold the owner allows once, allows for the sender's session or denies; same-domain messages go at once."
surface:
  - "lib/ontic/autonomy.ex"
  - "lib/ontic/domains.ex"
  - "priv/repo/migrations/20261214195733_add_allow_work_profiles_to_projects.exs"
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
  - ontic.decision.project_work_profiles
  - ontic.decision.one_launch_path
  - ontic.decision.one_tap_target
  - ontic.decision.friction_floor
  - ontic.decision.host_config_read_only
```

```spec-requirements
- id: ontic.domains.req.grant_parity
  priority: must
  statement: "During rollback compatibility, only Work and Personal exist. The database mirrors nullable domain IDs on legacy writes and projects stored profile mappings into Work grants for all mapped profiles and Personal grants only for personal profiles. The ledger records the backfill as a system change and each grant change under the profile edit that caused it. The stored domain alone decides access. No access check reads the grants, so an extra or missing grant changes no answer. A remap to Work removes Personal access on the next tool call, including in an existing session. A worker that loses Personal access cannot read, renew or cancel its Personal PR watches. Watch notifications check the current recipient profile before delivery, even on a live session. Upgrade clears pending private watch text for Work and unmapped profiles before rollback can expose it. A remap to Work atomically clears pending Personal watch and PR text for that harness and profile, including legacy inbox rows, while preserving Work notifications. The database drops an insert of a pending message that may hold a Personal watch's text when the session's profile is not Personal, and does both on Postgres and on SQLite. A revoked profile cannot set a new Personal timer. A worker with neither project nor domain is visible only to Personal profiles. A saved timer ID grants no access to a hidden label or cancellation."
- id: ontic.domains.req.plain_thread_any_profile
  priority: must
  statement: "A thread with no project on the plain chat agent may run on any enabled mapped profile, work profiles included (`Domains.allowed?(:plain, profile)`, read through `Ontic.Threads.domain_target/2` by thread saves, the picker and every launch): the plain agent holds `thread.*` and the read-only `projects.list`, `status.threads`, `status.sessions` and `conversations.read`, which answer only what its session's domain may see (ontic.domains.req.scoped_reads, ontic.domains.req.thread_domain_now), and no mcpd mounts; its instructions read \"Use projects.list and status.threads for Ontic's projects and threads.\", and a deployed plain agent gains those grants and instructions once. A plain chat session always keeps its harness's full built-in tools on every allowed harness and profile (the owner's ruling 2026-12-11: Ontic supplements native harnesses and never strips built-in tools from interactive chat sessions). `Ontic.Context.build/2` scopes its context to the session's domain and a handoff never crosses domains, so nothing it reads leaves the profile's domain. It also runs wherever an agent with no project may, so a profileless work host's unmapped \"default\" profile runs it. Any other unmapped profile is refused with its reason. Attaching the thread to a project applies that project's rule."
- id: ontic.domains.req.thread_domain_now
  priority: must
  statement: "A thread sits in its project's domain, or with no project in its profile's, an unmapped profile counting as work (`Ontic.Threads.domain/1`), read as it is now. A work session's `status.sessions`, `status.workers` and uncited counts leave out every session whose thread now sits in personal outside the caller’s explicitly shared project, even when the session itself ran on a work profile with no project: a plain thread started on a work profile and later filed under a personal project never shows its new title, or its old sessions, to a work session."
- id: ontic.domains.req.profile_domains
  priority: must
  statement: "`Domains.domain_of/1` returns work for Claude work, Claude k3 and Codex work, and personal for Claude personal, Codex team, Codex personal, Grok personal and the Antigravity account. An unmapped profile counts as work. Saving a note or toggling it leaves it unmapped for plain chat and starter activation. The owner may disable a profile and save an optional note without changing credentials or historical sessions. A disabled profile keeps its domain but is unavailable for launches, switches, automatic choices, helpers and active usage. When the owner remaps a profile, Ontic notifies live workers that lost project access through that mapping."
- id: ontic.domains.req.allowed
  priority: must
  statement: "`Domains.allowed?/2` returns true for a work project on any enabled profile. Revoking sharing refreshes queued and held operations and corrects live workers losing access. A personal project with allow_work_profiles enabled permits work profiles for agents, chats, workers, helpers and councils on hosts that serve personal projects. For every other personal project, and for an agent with no project such as the chief of staff, it returns true only when the profile's domain is personal, except on a host that serves work only (ontic.domains.req.work_host_no_project), where no project counts as work. Every other pair returns false. The answer comes from the project's domain and the profile's domain as stored when the call runs. The thread picker uses the project loaded with the thread to display choices without fetching the project twice. A fresh `Domains.snapshot/1` reads the stored grant even when the caller holds an older project."
- id: ontic.domains.req.launch_refuses
  priority: must
  statement: "`Runtime.start_session/2` asks `Domains.allowed?/2` about the project and profile it is about to launch, read at call time, before it issues an MCP bearer, builds the launch or starts a harness process. When the rule forbids the pair, it returns `{:error, {:refused, \"Work profiles never run personal projects.\"}}`, writes no `sessions` or `mcp_tokens` row, registers no session process and starts no OS process. A start for a key that is already live returns that session's id without asking again, since nothing launches. The session reader's Resume of an ended row, while the key has a row still live in the record with no process, returns `{:error, :live}` without asking either, and writes nothing. While `Ontic.Ops.ShipReceipt.held?/1` holds a logical key for an active deploy verification, `start_session/2` returns `{:error, :deploy_verifying}` and writes or starts nothing."
- id: ontic.domains.req.one_launch_path
  priority: must
  statement: "Every session launch goes through `Runtime.start_session/2`: a chat's first message, `workers.start`, `Evals.run`, backfill extractor jobs, quota Retry and `Runtime.Recovery.run/2`. No other code starts a session process under the session supervisor. In a quiet boot (ontic.platform.quiet_boot) it answers `{:error, :quiet}` to each of them before it asks the rule. So a profile whose domain changed after a session started is checked again when Recovery relaunches that session."
- id: ontic.domains.req.scoped_reads
  priority: must
  statement: "Archive, source and account tools check current project access even when the caller omits the project. Revocation takes effect on the next call. A node created in the shared project takes its personal domain. The same project visibility rules apply when tools resolve a project by a 16-byte slug or by UUID. A work session may also read the personal project it runs in while that project allows work profiles. This exception covers its own context, facts, nodes, board, threads and workers. Check every linked node and project. Exclude global personal data and every other personal project, even another shared one. Outside that exception a session whose profile is in the work domain gets no personal-domain node, no fact whose subject or object is a personal-domain node and no personal project from any agent read tool it holds. This covers the ontology reads (search, get, neighbors, facts, explain), the status tools, project reads and every read tool a later stage adds. Work profiles cannot discover, read or write personal bw boards through bw tools, source reads or worker starts. Nor can they start, list or wake a worker on an ad-hoc brief (ontic.workers.prompt_workers) whose project is personal, or, with no project, whose repo is: such a repo reads as unknown to the start, `workers.status` leaves the worker out, and a message to it after its session ended answers \"Work profiles never run personal projects.\" and resumes nothing. A worker with no project takes its repo's domain wherever the rule reads a project, `Runtime.start_session/2` and its resume included. Ontic refuses personal board paths and their subfolders, including paths under a personal project's folder, before probing disk. Refusals and board lists omit private paths. A board takes its domain only from configuration or the owner's saved choice. Missing values default to personal, and personal wins on disagreement. Project workdirs and slugs cannot change the domain. A session on a personal profile, the chief of staff included, reads both domains."
- id: ontic.domains.req.remote_message_notice
  priority: must
  statement: "Ending a sender with a pending notice fails the parked message and clears its body. When a peer reports a personal project, ignore session allowances and offer only Allow once or Deny. The outbox can carry approval only for the same message and a personal destination. Approval for Work never authorizes a personal retry. A personal project parks outbound messages before a peer can pull them. A remote sender needs a personal channel and approval for that message to reach a personal project. A work key alone cannot deliver it. A message from an agent on another machine carries the domain of the key it came with, or, when this machine pulled it, the domain the sending machine stored, which must be one of the domains peers.json gives that machine here. When its recipient here sits in the other domain, nothing wakes, resumes or starts and no inbox row is written: the deliver route answers 409 with the recipient's domain and name. The sending machine then passes the same cross-domain notice its own messages do (ontic.domains.req.cross_domain_notice): when the owner already allowed the sender's session that domain, the message goes again at once under it; otherwise the sender's session opens a `cross_domain` hold, \"<Sender> wants to message <target> on <machine>\", and the message waits parked in the outbox. Allow once and Allow for this session send it on under the recipient's domain; Deny tells the sender and fails the parked row as denied, its body cleared, so it no longer waits or counts toward the machine's queue limit (default 100). A domain the sending machine does not share with the target fails the message in words. Nothing refuses a cross-host message outright, and no slash command is blocked."
- id: ontic.domains.req.remote_agent_scope
  priority: must
  statement: "An agent on another of the owner's machines reads and acts here in its peer key's domain only: `Ontic.Bw.scope/1` maps a `:remote_agent` actor to `{:agent, domain}`, never to every board, so a work key never reads a personal board, and `workers.status` over a work key leaves out every personal worker. On the sending machine, a work session never uses a personal key: a call with `instance` naming a peer whose allowed domains leave out work answers \"<peer> runs only personal workers, which a work session cannot reach.\" and sends no request, reads and stops included. A personal session's `workers.start` or `workers.message` with `instance` whose key domain differs from its own, because the peer serves only work or the peer says the worker is in the other domain, passes the cross-domain notice (ontic.domains.req.cross_domain_notice) before any request leaves: it goes when the owner allowed the session that domain, or allowed this exact text to that target, and otherwise opens a cross_domain hold, answers delivery \"waiting for the owner\" and sends nothing."
- id: ontic.domains.req.remote_operator_launch
  priority: must
  statement: "A worker the owner starts on another of their machines from this one (ontic.workers.remote_operator) is decided by the receiving machine: its `Workers.start/3` runs as `{:owner, \"peer:<name>\"}` through its own `Runtime.start_session/2`, so its `Domains.allowed?/2` and, on a host that serves work only, its work-host refusal apply, and a refused start answers 422 with that refusal's words having started no harness and written no session. The sending machine's setup only previews the rule from the peer's one allowed domain: a work-only peer's personal profiles show disabled with \"<peer> runs work only.\"."
- id: ontic.domains.req.autonomy_grants
  priority: must
  statement: "`Ontic.Autonomy` governs per-project default autonomy (`projects.autonomy`) and per-agent overrides (`agent_versions.autonomy`, where an absent or nil key inherits the project default and an explicit value overrides it). Only the owner may update autonomy (`Projects.update_autonomy/2,3`, `Agents.update_autonomy/2,3`, or owner updates); agent actors are refused with `:owner_only`, and every owner update refreshes live session gate rows (`Gate.Rows.refresh_for_project/1`, `refresh_for_agent/2`) and triggers `Mcpd.Sync.trigger/0` so grants and revocations take effect immediately. Supported keys cover Slack (`slack_reply`, `slack_post`, `slack_react_mark`, `slack_channels`), Jira (`jira_comment`, `jira_transition`, `jira_edit`, `jira_projects`), `cross_domain`, `routines_auto`, and `outside_agents` (for `:ask` mode; `:run_free` always allows outside agents). `Autonomy.to_mcpd_grants/1` encodes the live `mcpd` wire format (`scopes`, `slack_channels`, `jira_projects`, always including `scopes` even when empty for instant revocation), and `Mcpd.Sync.extra_claims/2` attaches `ag`, `pr`, and `auto` to Tier B session claims. Hard security floors (`slack_usergroups_*`, `relay`, every server except Slack and Jira, and secret-flagged outbox drafts) are never auto-approved."
- id: ontic.domains.req.owner_only_fields
  priority: must
  statement: "Only the authenticated owner can enable or disable allow_work_profiles or mutate autonomy grants through a ledger change. allow_work_profiles defaults to false and has no effect on work projects. Refuse an agent setting allow_work_profiles or autonomy in either direction. Agent updates to project domain or profile domain apply directly and open non-blocking `agent_changed` / `report` items instead of blocking `field_change` holds; legacy `field_change` holds still apply or deny cleanly when decided by the owner. A display name never confers that permission."
- id: ontic.domains.req.other_fields_act
  priority: must
  statement: "Only the owner can change the slug or working folder of a personal project that allows work profiles. The slug selects the configured board. Outside these restrictions, an agent's change to any other field applies at once and creates no hold: an agent's instructions, skills, harness, model, permission, profile, tools or mcpd mounts as a new agent version, and a project's move from work to personal or a change to its name, slug, kind, workdir or lead agent. Each reaches the owner as an `agent_changed` pending item naming the change, which holds the values before it and offers Restore to them. Project Restore checks that the item is still open under lock before changing any project field. A profile the rule forbids is still refused at save. A repo project's working folder is the repo's checkout: an agent's change to it is refused as a changeset error on workdir and saves nothing, while the owner's applies."
- id: ontic.domains.req.agent_projects_personal
  priority: must
  statement: "A project an agent creates keeps an explicitly requested domain (`:work` or `:personal`, constrained to `:work` on a work-only host) and defaults to the calling session's domain when omitted. A project the owner creates keeps the domain they pick."
- id: ontic.domains.req.saves_keep_rule
  priority: must
  statement: "Unless the owner enables work profiles for that project, no save stores a definition that pairs a personal project, or an agent with no project, with a work-domain profile. A worker template's own definition is exempt, since each worker it starts passes the rule at launch for its ticket's or brief's domain. `Agents.update` refuses such a profile with the reason `Domains.refusal/2` gives (the rule for a personal project, the chief of staff's sentence for an agent with no project, the no-domain sentence for an unmapped profile) and writes no version. `Projects.update` refuses to move a project to personal while one of its agents, its lead included, or one of its open project threads runs on a work profile, naming each (a thread by its title), with archiving or switching a thread as the way out, and the project keeps its domain, and refuses to give a personal project a lead agent that runs on a work profile. The owner's saves are refused the same way. The project form refuses the Work domain with a working folder the repo catalog files as a personal repo: the refusal names the rule and the repo under the folder field, and the submit stays off until the domain or the folder changes."
- id: ontic.domains.req.repo_domain
  priority: must
  statement: "The repo catalog classifies each checkout before deduplicating. A saved board supplies its domain, with an explicit personal rule taking precedence over a work board. Otherwise the longest matching path rule applies. A work prefix needs an allowlisted remote owner unless the rule names the checkout exactly. Missing evidence defaults to personal. When checkouts of one repo disagree, the catalog entry is personal."
- id: ontic.domains.req.project_node_domains
  priority: must
  statement: "A project domain change, whether applied directly or by approving a hold, updates the project's own node, its repo node if owned by that project, and all active nodes owned by the project in the same ledger change. Changes take any required locks in order, first project ownership, then profile mappings, then project decisions. Direct updates and approved domain holds take the exclusive owner lock before writing the project row, even when the slug also changes. The change prevents new decision attachments during discovery, then locks the owning project and each project named on its decision notes in sorted order. Held profile changes take the same profile lock as direct updates. Neither change can alter visibility during patch publication. A repo node owned by another project keeps its domain."
- id: ontic.domains.req.runs_on_grid
  priority: must
  statement: "The Runs on grid on /agents/new and /agents/:slug lists every enabled profile of the chosen harness with its domain. A profile that `Domains.allowed?/2` forbids for the agent's project stays listed but disabled, with its reason under it: \"Work profiles never run personal projects.\" for a personal project, \"An agent with no project reads both domains, so it runs only on personal profiles.\" for an agent with no project, and for an unmapped profile, whose domain line reads \"No domain yet, so it counts as work\", the rule and the way out: \"Work profiles never run personal projects. Mark it personal to use it here.\" (\"An agent with no project runs only on personal profiles. Mark it personal to use it here.\" with no project). An unmapped profile's row also offers Mark personal: one tap by the owner records the profile's domain as personal, and the row then follows the rule for a personal profile. A harness with no allowed profile is disabled and reads \"No personal profile\". Once `Ontic.HostCatalog` has answered, the grid also lists the profiles active on this machine, and a profile it lacks stays listed but disabled, reading \"Not installed on this machine\" in place of its domain with no Mark personal; a harness with none of its profiles here reads the same. On a profileless machine Claude and Codex list their default profile. The rows read every profile domain in one query and the catalog from memory, so a grid of any size costs the same queries. Every allowed profile stays selectable."
- id: ontic.domains.req.retry_list
  priority: must
  statement: "A turn that ended on a quota or an expired login offers \"Retry on <profile>\" only for profiles `Domains.allowed?/2` permits for that session's project, leaving out the profile that ended, ordered by `agent-usage --headroom` with the most headroom first. A forbidden profile gets no Retry button. Retry launches through `Runtime.start_session/2`, so a retry request that names a forbidden profile is refused and starts nothing."
- id: ontic.domains.req.default_runtime
  priority: must
  statement: "`Domains.default_runtime/1` picks the runtime a new agent of a project, a domain or no project starts on: `config :ontic, Ontic.Domains, defaults:` for the domain (Claude Opus on work for work, on personal for personal and for no project), when `allowed?/2` permits that profile and `Ontic.Runtime.Profiles.installed?/2` finds it on this host. Otherwise it takes the first profile of `table/0` that passes both, the domain's own profiles first, on its harness's default model. `installed?/2` holds for Claude, Codex and Grok when the profile resolves through its registry, and for Antigravity only when Ontic's configured shims hold an `agy` that exists. A host with no profile passing both answers `{:error, {:no_allowed_profile, domain}}`."
- id: ontic.domains.req.cross_domain_notice
  priority: must
  statement: "After restart, a cross-domain decision wakes an idle chat or worker only on its original session and saved profile. Under the launch lock, check that the original session has not ended. If the harness cannot resume or launch, queue the notice in that session’s inbox before releasing the lock and leave sibling holds pending. Cross-domain agent messages (`messages.send`, `messages.reply`, `workers.message`) and thread opens honor `autonomy.cross_domain` (delivering directly and logging autonomous ledger activity when granted) and session allowances (`Rows.cross_domain_allowed?/2`), without per-message `crosses_project` digest-retry walls or `disallow_session_allow` restrictions. Without `autonomy.cross_domain` or a session allowance, a message whose sender session's domain differs from its recipient's opens a `cross_domain` hold offering `allow_once`, `allow_session`, and `deny`, and answers delivery \"waiting for the owner\" with the hold's ref. Local messages use each participant's launch domain or, for an unopened chat, its profile domain. Same-domain messages deliver at once with no hold. Ending the sender or the live target withdraws the pending hold and clears its offers. Boot clears stale holds for ended participants. Allow once and Allow for this session deliver the held message at once from the original sender; Deny delivers nothing and tells the sender in a system message. A refusal the domain rule already makes answers before any hold. Nothing refuses a cross-domain message outright, and no slash command is blocked."
- id: ontic.domains.req.jira_work_only
  priority: must
  statement: "`sources.read` and `sources.refresh` fetch a Jira source only for a session on a work profile, Claude work or Codex work, or on the default profile when `Ontic.Runtime.Profiles.profileless?/0` is true and the profile belongs to the work domain. Other profiles are refused before Ontic calls mcpd. Every Jira read Ontic makes through mcpd, `jira_search` and `jira_get_issue` from these tools and from the backfill, sends `X-Mcpd-Profile: ontic-work` on each request, because mcpd's jira mount answers only the profiles its config lists. The name comes from `Ontic.Mcpd.Client.work_profile/0`, the one place `Ontic.Holds.Sender` takes it from too. A Slack read sends no profile, since mcpd does not fence the slack mount. Slack, bw and upload reads through `sources.read` are not limited by this rule."
- id: ontic.domains.req.work_host_no_project
  priority: must
  statement: "On a host whose instance serves work only (`Ontic.Instances.work_default?/0`), no project counts as work wherever the rule reads a project: `allowed?/2`, `refusal/2`, `snapshot/1`, `default_runtime/1`, agent saves and `Runtime.start_session/2`. So the work seed set's Diagnose and helper template, which have no project, save and launch on the host's work profile. On a host that serves both domains, no project still runs only on personal profiles."
- id: ontic.domains.req.work_host_refuses_personal
  priority: must
  statement: "On a host whose instance serves work only (`Ontic.Instances.local_domains/0` returns [:work]), `Runtime.start_session/2` refuses a session whose project is personal or whose profile's domain is personal, even where the domain rule alone would allow it, such as a personal project on a personal profile. It answers `{:error, {:refused, \"This host runs work only, so it starts nothing on a personal project or profile. Start it from a host that also runs personal.\"}}` before it writes a sessions row, issues a bearer or starts a harness. A work project on a work profile starts as on any host."
- id: ontic.domains.req.board_domain_no_project
  priority: must
  statement: "A ticket worker on no project takes its board's domain. `Workers.start/3` checks the rule against that domain before any worktree, queue row or bearer, so a work-board ticket on no project starts on a work profile and a personal-board one only on a personal profile. It stores the domain on the worker row for the launch and any resume, and `workers.status` with work_only lists the worker when the board is work. The /workers setup picker reads the same domain for such a ticket."
- id: ontic.domains.req.peer_domains
  priority: must
  statement: "Another machine's things read under the domain focus by their own domain. GET /peer/v1/snapshot names each agent's and worker's stable key (chat:<agent id>, thread:<thread id> or worker:<ticket ref>) and each agent's, worker's and waiting item's domain (work, personal or none), the way this machine's own pages read them (OnticWeb.DomainFocus), and ?domains=work or ?domains=personal leaves out the other domain's rows, keeping the rows with none. Ontic.Fleet.Remote reads each row's domain, else the peer's one allowed domain, so a peer that serves both domains shows each row under its own. A work host such as annex, whose focus starts at Work, may list a peer that serves both in peers.json: it reads that peer's work rows only, shows its personal threads, projects and workers once the owner switches to All or Personal, and hides them again on Work in every open tab. Nothing fences them: a personal thread or project of that peer opens and takes messages under any focus, and on a work host its header's second line reads 'Runs on' and the peer's <.instance_tag>, in place of the title line's tag, so the machine shows once with its mark, with no dialog or refusal."
- id: ontic.domains.req.spaces
  priority: must
  statement: "A space is a label inside Work or Personal, never a third domain. Ontic.Spaces writes spaces through Ontic.Ledger.transact/4 (create, rename, delete, restore and moving a project in or out), keeps the live ones in persistent_term, which Ontic.Ledger.Listener warms at boot and refreshes on every change to spaces, so reading them costs no query, and sets no most: a new space takes the tint the fewest live spaces wear, so past four they share (space-1 to space-4, look tokens paired at 4.5:1 on canvas, shelf, raised and well and 0.06 apart from each other and the domain tints). A slug is unique among live spaces and never all, work or personal. projects.space_id references (spaces.id, spaces.domain) through the composite key projects_space_wall on (space_id, domain), so Postgres refuses a project whose domain differs from its space's; a project whose domain changes (an edit through Ontic.Projects.update/4, Move to personal, or an approved field_change hold) leaves its space in the same write, and Ontic.Domains.allowed?/2 answers for a project in a space exactly as for the space's domain. A space that holds projects deletes only by moving them back to its domain in the same change, and restore/2 brings both back, under the next free slug when another space took its name. The domain focus narrows to a space (ontic.web.shell.req.domain_switch) and never fences one."
- id: ontic.domains.req.focus_never_fences
  priority: must
  statement: "The domain focus (ontic.web.shell.req.domain_focus) is a view, not part of the domain rule. It hides the other domain's items from lists, feeds and search, and refuses nothing: under any focus /chat/:slug, /projects/:slug, /agents/:slug and /sessions/:id of either domain answer 200 with no refusal or notice, the focus changes no stored domain, and launches, reads and messages follow the domain rule alone. The owner switches the focus at any time with one tap."
- id: ontic.domains.req.starter_no_private_profiles
  priority: must
  statement: "On a starter host (`Ontic.Instances.starter?/0`), `Ontic.Domains.ProfileDomain.table/0` and `Ontic.Domains.table/0` return `[]` so `Ontic.Domains.seed!/1` inserts no private profile mappings and UI pickers never list private profiles. `Ontic.Runtime.Profiles.list(:antigravity)` returns `[\"default\"]` only for enabled Antigravity after native verification or successful registry discovery. Registry discovery checks the configured pin first. Without a pin it checks the configured `agy` shim. With neither configured it searches the service path for an executable `agy` outside checkouts. Otherwise the list is `[]` and never exposes `\"personal\"`. `Ontic.Domains.default_runtime/1` never falls back to hardcoded private profiles (`work`, `personal`), selecting only from explicit `:defaults` config or stored `profile_domains` rows whose harness is enabled and installed (ordered by `Ontic.Instances.enabled_harnesses/0` preference), returning `{:error, {:no_allowed_profile, domain}}` when none matches. Home and Work-only hosts keep the owner's table including `{:codex, \"team\", :personal}`."
- id: ontic.domains.req.archived_excluded_from_active_lists
  priority: must
  statement: "`Ontic.Projects.list/1` and `Ontic.Agents.list/1` omit rows with `archived_at` set by default while preserving domain read scoping (`as:`); passing `include_archived: true` returns archived rows under the same domain read scope. Archiving or unarchiving an agent via `Ontic.Agents.archive/2` or `Ontic.Agents.unarchive/2` broadcasts `{:thread_changed, {:chat, slug}}` on `Ontic.Agents.Presence.topic()` so active thread and rail lists update immediately."
```

```spec-scenarios
- id: ontic.domains.scn.space_keeps_wall
  covers:
    - ontic.domains.req.spaces
  given:
    - "a personal space Homelab with a personal project in it, a work project and every mapped profile"
  when:
    - "the work project is moved into Homelab, the personal project's domain is set to work by SQL, and the rule is asked for each project in a space on each profile"
  then:
    - "the move is refused as the wrong wall, Postgres refuses the domain change on projects_space_wall, and allowed?/2 for each project equals allowed?/2 for its space's domain on every profile"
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
- id: ontic.domains.scn.allowed_matrix
  covers:
    - ontic.domains.req.allowed
  given:
    - "Support triage, a work project, and Agent environment, a personal project"
    - "the eight mapped profiles plus the unmapped Claude contractor"
  when:
    - "Domains.allowed?/2 runs for Support triage, Agent environment and no project against each of the nine profiles"
  then:
    - "Support triage is allowed on all nine profiles"
    - "Agent environment and no project are each allowed on Claude personal, Codex team, Codex personal, Grok personal and the Antigravity account"
    - "Agent environment and no project are each refused on Claude work, Claude k3, Codex work and Claude contractor"
- id: ontic.domains.scn.launch_refused
  covers:
    - ontic.domains.req.launch_refuses
  given:
    - "the agent Env PM on Agent environment, a personal project"
    - "a fake harness that records every start"
  when:
    - "Runtime.start_session/2 is called for Env PM on Claude k3"
  then:
    - "it returns a refusal carrying \"Work profiles never run personal projects.\""
    - "mcp_tokens has no new row, the Registry has no key for the session, `Runtime.lookup/1` finds no live session under Env PM's chat key, and the fake harness recorded zero starts"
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
- id: ontic.domains.scn.every_caller_refused
  covers:
    - ontic.domains.req.one_launch_path
    - ontic.domains.req.launch_refuses
  given:
    - "Agent environment, a personal project, with Claude work as the requested profile"
    - "a fake harness that records every start"
  when:
    - "each caller asks for that pair in turn: a chat's first message, workers.start, Evals.run, a backfill extractor job, a quota Retry and Runtime.Recovery.run/2"
  then:
    - "each caller gets the refusal carrying \"Work profiles never run personal projects.\""
    - "the session supervisor has zero children and the fake harness recorded zero starts"
- id: ontic.domains.scn.recovery_rechecks
  covers:
    - ontic.domains.req.one_launch_path
  given:
    - "a chat session of Env PM on Agent environment, started on Codex team while Codex team was personal"
    - "the owner then maps Codex team to work"
  when:
    - "Runtime.Recovery.run/2 relaunches the session after a host restart"
  then:
    - "Runtime.start_session/2 refuses the relaunch"
    - "no harness process starts and the session is not resumed on Codex team"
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
- id: ontic.domains.scn.domain_held
  covers:
    - ontic.domains.req.owner_only_fields
  given:
    - "Agent environment in the personal domain"
    - "Codex team mapped to personal"
  when:
    - "a chief of staff session calls projects.update to set Agent environment's domain to work"
    - "an agent actor changes Codex team's domain to work"
  then:
    - "Agent environment is still personal and Codex team still maps to personal"
    - "two field_change holds and two pending items exist, one per change"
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
- id: ontic.domains.scn.agent_save_refused
  covers:
    - ontic.domains.req.saves_keep_rule
  given:
    - "Env PM on Agent environment, running on Claude personal at version 2"
  when:
    - "the owner saves Env PM with the profile Claude k3"
  then:
    - "the save is refused with \"Work profiles never run personal projects.\""
    - "Env PM is still at version 2 on Claude personal"
- id: ontic.domains.scn.project_switch_refused
  covers:
    - ontic.domains.req.saves_keep_rule
  given:
    - "Support triage in the work domain, led by Triage PM on Claude work"
  when:
    - "the owner saves Support triage with the domain personal"
  then:
    - "the save is refused with a reason that starts \"Work profiles never run personal projects.\" and names Triage PM"
    - "Support triage is still in the work domain"
- id: ontic.domains.scn.open_work_thread_blocks_personal
  covers:
    - ontic.domains.req.saves_keep_rule
  given:
    - "a work project led by a PM on Claude personal, with an open thread \"Release notes\" on Claude work"
  when:
    - "the owner saves the project with the domain personal, then archives the thread and saves again"
  then:
    - "the first save is refused with the rule, a sentence naming the thread \"Release notes\" and its profile, and the way out; the project keeps the work domain"
    - "the second save moves it to personal"
- id: ontic.domains.scn.grid_personal_project
  covers:
    - ontic.domains.req.runs_on_grid
  given:
    - "/agents/new opened on Agent environment, a personal project"
  when:
    - "Claude, Codex, Grok and Antigravity are chosen in turn in the Runs on grid"
  then:
    - "Claude work and Claude k3 are disabled with \"Work profiles never run personal projects.\" and Claude personal is selectable"
    - "Codex work is disabled with the same reason, and Codex team and Codex personal are selectable"
    - "Grok personal and the Antigravity account are selectable"
- id: ontic.domains.scn.grid_chief
  covers:
    - ontic.domains.req.runs_on_grid
  given:
    - "/agents/chief-of-staff for the chief of staff, which has no project"
  when:
    - "Claude and then Codex are chosen in the Runs on grid"
  then:
    - "Claude work, Claude k3 and Codex work are disabled with \"An agent with no project reads both domains, so it runs only on personal profiles.\""
    - "Claude personal, Codex team and Codex personal are selectable"
- id: ontic.domains.scn.grid_work_project
  covers:
    - ontic.domains.req.runs_on_grid
  given:
    - "/agents/triage-pm for Triage PM on Support triage, a work project"
  when:
    - "each harness is chosen in turn in the Runs on grid"
  then:
    - "all eight mapped profiles are selectable and none shows a reason"
- id: ontic.domains.scn.grid_unmapped_and_empty
  covers:
    - ontic.domains.req.runs_on_grid
  given:
    - "/agents/env-pm for Env PM on Agent environment"
    - "a Claude profile contractor with no profile_domains row"
    - "a fixture that maps the Antigravity account to work"
  when:
    - "Claude and then Antigravity are chosen in the Runs on grid, then Claude again and the owner taps Mark personal on contractor"
  then:
    - "Claude contractor was disabled with \"contractor has no domain yet, so it counts as work.\" and Mark personal"
    - "the Antigravity harness is disabled and reads \"No personal profile\""
    - "after the tap, profile_domains maps contractor to personal through a change attributed to the owner, and Claude contractor is selectable"
- id: ontic.domains.scn.grid_profileless_machine
  covers:
    - ontic.domains.req.runs_on_grid
  given:
    - "a profileless machine whose catalog lists Claude default, Codex default, the Antigravity account and no Grok profile"
  when:
    - "the owner opens /agents/new"
  then:
    - "Claude lists default as a pickable row, and Claude work is disabled and reads \"Not installed on this machine\" with no reason and no Mark personal"
    - "the Grok harness is disabled and reads \"Not installed on this machine\", and Antigravity stays enabled"
- id: ontic.domains.scn.retry_chief
  covers:
    - ontic.domains.req.retry_list
  given:
    - "a chief of staff turn on Claude personal that ended on a quota"
    - "agent-usage --headroom reports Codex personal 70, the Antigravity account 55, Codex team 40, Grok personal 20, Claude work 90, Claude k3 85 and Codex work 80"
  when:
    - "the quota object renders on Home"
  then:
    - "it offers Retry, in order, on Codex personal, the Antigravity account, Codex team and Grok personal"
    - "it offers no Retry on Claude work, Claude k3, Codex work or Claude personal"
- id: ontic.domains.scn.retry_work_project
  covers:
    - ontic.domains.req.retry_list
  given:
    - "a Triage PM turn on Claude work that ended on a quota"
    - "agent-usage --headroom reports Claude k3 90, Codex work 75, Claude personal 60, Codex team 50, Codex personal 45, the Antigravity account 30 and Grok personal 10"
  when:
    - "the quota object renders on Home"
  then:
    - "it offers Retry, in order, on Claude k3, Codex work, Claude personal, Codex team, Codex personal, the Antigravity account and Grok personal"
    - "it offers no Retry on Claude work"
- id: ontic.domains.scn.retry_forged
  covers:
    - ontic.domains.req.retry_list
  given:
    - "a chief of staff turn on Claude personal that ended on a quota"
    - "a fake harness that records every start"
  when:
    - "a retry event naming Claude k3 is pushed to the Home LiveView"
  then:
    - "Runtime.start_session/2 refuses it and the fake harness recorded zero starts"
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
    - "the chief sends Triage PM \"One\", the owner taps Allow once, the chief sends \"Two\", the owner taps Allow for this session, and the chief sends \"Three\""
  then:
    - "\"One\" and \"Two\" each answer waiting for the owner with a new hold and reach Triage PM only after their tap"
    - "\"Three\" reaches Triage PM at once with no hold"
    - "a message the chief sends Diagnose, also personal, reaches it at once with no hold"
    - "a message the owner denies never reaches Triage PM, and the chief reads that they said no"
```

- id: ontic.domains.scn.work_host_refuses_personal
  covers:
    - ontic.domains.req.work_host_refuses_personal
  given:
    - "a host whose instance file lists domains [\"work\"], Env PM on the personal project Agent environment, and Triage PM on its work project"
  when:
    - "Env PM starts on Claude personal, and Triage PM starts on Claude personal"
  then:
    - "both answer the work-only refusal, and the sessions and mcp_tokens counts and the fake harness's starts are unchanged"
    - "Triage PM on Claude work starts one session"
```

```spec-verification
- id: ontic.domains.vrf.tagged_tests
  kind: tagged_tests
  covers:
    - ontic.domains.req.plain_thread_any_profile
    - ontic.domains.req.thread_domain_now
    - ontic.domains.req.peer_domains
    - ontic.domains.req.remote_message_notice
    - ontic.domains.req.remote_agent_scope
    - ontic.domains.req.repo_domain
    - ontic.domains.req.project_node_domains
    - ontic.domains.req.profile_domains
    - ontic.domains.req.allowed
    - ontic.domains.req.launch_refuses
    - ontic.domains.req.one_launch_path
    - ontic.domains.req.scoped_reads
    - ontic.domains.req.owner_only_fields
    - ontic.domains.req.other_fields_act
    - ontic.domains.req.agent_projects_personal
    - ontic.domains.req.work_host_no_project
    - ontic.domains.req.work_host_refuses_personal
    - ontic.domains.req.board_domain_no_project
    - ontic.domains.req.saves_keep_rule
    - ontic.domains.req.runs_on_grid
    - ontic.domains.req.retry_list
    - ontic.domains.req.jira_work_only
    - ontic.domains.req.default_runtime
    - ontic.domains.req.cross_domain_notice
    - ontic.domains.req.focus_never_fences
    - ontic.domains.req.remote_operator_launch
    - ontic.domains.req.spaces
    - ontic.domains.req.starter_no_private_profiles
    - ontic.domains.req.autonomy_grants
    - ontic.domains.req.grant_parity
    - ontic.domains.req.archived_excluded_from_active_lists
```
