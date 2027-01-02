# Agent definitions and the agent pages

An agent is a durable definition in Ontic: its instructions, the tools and skills it gets, its mcpd mounts, and the harness, model, profile and permission it runs on. Sessions come and go, and the definition stays. Every saved change writes a new immutable version, so the spec's Must Have "They can restore an earlier version of an agent's definition from its history" becomes a new version copied from an old one, never an overwrite.

Agents come in three kinds (04d M5). Chat agents, such as the chief of staff and the Triage PM, get threads. The Worker template and the Backfill extractor are definitions that worker and extractor sessions start from. Without `agents.kind` they would show up as chat rows, and opening the Worker template would start a chat with no ticket.

Two writers edit one definition: the owner on the page and the chief of staff through the `agents.*` tools. Every save names the version it started from, and a stale save is refused, never merged (03 §4.3). For one user that check is enough, so no `:concurrency` race suite proves it (the owner's friction ruling, 2026-12-04, which drops 04b T4's suite here). An agent changes every definition field directly. A change to permission, profile, tools or mcpd mounts reaches the owner as an `agent_changed` item with Restore instead of a hold, because an agent may not send a personal project to a work login on its own and the floor holds irreversible calls under any permission (this replaces reading 7's hold).

The pages follow j-ontic (06 and DESIGN.md "Projects and agents"): /agents with chat agents first and a Templates group, /agents/new from `#new-agent` (04d M3), and /agents/:slug with the definition, the Runs on grid, the permission picker and versions with diffs. The grid lists every profile, and every signed-in one can be picked. Profile domains come from 07-review-answers.md: Claude work and k3 and Codex work are work; Claude personal, Codex team and personal, Grok personal and the Antigravity account are personal; an unmapped profile counts as work. A harness change asks to confirm only while a turn runs, so the swap stays one select (04e M6). No turn can run until the session runtime (C1) lands, so until then the page never asks.

Seeds create the agents week one needs, the Operator that every failure's Ask Operator sends included. The Triage PM's instructions carry three rules: cite every ontology claim with a `[[f-...]]` marker (03 §7), label bw tickets that need the owner `needs-owner` so the home row is not empty at launch (04e M4), and treat "you missed X" as a search task, which gives tripwire 1 an owner (04e H6).

B1 builds the tables, `Ontic.Agents` and the seeds. B3b builds the pages.

```spec-meta
id: ontic.agents
kind: module
status: draft
summary: "An agent is a durable definition (instructions, tools, skills, mcpd mounts, harness, model, profile, permission; kind chat, worker_template or system) with immutable versions. A save carries expected_version and a stale save is refused with \"Your change did not save. This agent became vN while the page was open.\" and Reload; Restore writes a new version; an agent's change to permission, profile, tools or mcpd mounts saves at once and raises an agent_changed item with Restore. /agents lists chat agents, then Templates and system agents; /agents/new opens from #new-agent; /agents/:slug shows the definition, the Runs on grid with domain-rule disables, the permission picker and versions with diffs; a harness change confirms only mid-turn. Seeds create the chief of staff, the Triage PM, the Worker template, the Helper template, the Project manager template, the Backfill extractor and the Operator."
surface:
  - lib/ontic/agents/seeds.ex
  - lib/ontic/operator.ex
  - lib/ontic/agents/chief_charter.ex
  - lib/ontic/agents/rest.ex
  - lib/ontic_web/components/chief_rest.ex
  - lib/ontic/agents/blueprints.ex
  - lib/ontic_web/live/agent_live/grid.ex
  - lib/ontic_web/live/agent_live/diff.ex
  - lib/ontic_web/live/agent_live/sent.ex
  - lib/ontic_web/live/agent_live/history.ex
  - lib/ontic_web/live/agent_live/linked.ex
  - lib/ontic_web/live/linked_agent_live.ex
  - lib/ontic_web/linked_agents.ex
  - lib/ontic_web/peer/agents_controller.ex
  - lib/ontic/agents.ex
  - lib/ontic/start_models.ex
  - lib/ontic/projects/lead.ex
  - lib/ontic/projects/lead_pin.ex
  - lib/ontic/context/lead_elsewhere.ex
  - lib/ontic/projects/repository.ex
  - lib/ontic/projects/setup.ex
  - lib/ontic/projects/vault_folder.ex
  - lib/ontic/projects/linked_folder.ex
  - lib/ontic/projects/clones.ex
  - lib/ontic/agents/writing_rule.ex
  - lib/ontic_web/live/agent_live.ex
  - lib/ontic_web/components/agent_components.ex
  - priv/repo/seeds.exs
decisions:
  - ontic.decision.ledger_transact
  - ontic.decision.domain_rule
  - ontic.decision.look_as_data
  - ontic.decision.extractors_propose
  - ontic.decision.test_tiers
  - ontic.decision.friction_floor
  - ontic.decision.host_config_read_only
```

```spec-requirements
- id: ontic.agents.restart_outdated
  priority: must
  statement: "An agent definition change card offers Restart its sessions while a chat of that agent runs an older version. Only an explicit click restarts that agent’s live or idle chats and project threads on older versions. Keep current sessions, other agents, workers and helpers untouched."
- id: ontic.agents.watch_grants
  priority: must
  statement: "The chief of staff, the Triage PM and the Worker template are seeded with `watches.*`, and a deployed one that none of whose versions held it gains it once as a new version. Their house lines tell a session that grants `watches.create` to wait with a watch, never a shell loop, and one that grants `workers.start` to ask for a worker's end with `notify: true` rather than poll, before the provenance line."
- id: ontic.agents.effort
  priority: must
  statement: "A definition names the effort level its sessions run at (`agent_versions.effort`: low, medium, high, xhigh or max, or none for the harness's own default), one its harness takes (`Ontic.Harness.Models.efforts/1`); `Agents.create` and `Agents.update` refuse any other with a changeset error and write nothing. A move to another harness that names no effort keeps the current one when the new harness takes it and drops it to the default otherwise. The agent page's Runs on card offers Default and each level the definition's harness takes as one `<.segmented>` choice under the grid, Default naming the level the definition's model resolves to on its profile (\"Default (High)\", `Models.default_effort/3`) when Ontic can tell, and a tap saves a version at once, as the grid's picks do. A new project thread starts at its PM's effort."
- id: ontic.agents.follows_pick
  priority: must
  statement: "The owner picks a login, a model and an effort for new threads and workers, one for each domain (`Ontic.StartModels`, job start in job_models). A chat agent or the Worker template either follows that pick or has its own, in `agents.follows_pick`. What follows starts each new thread or worker of the domain on the pick, also in a project that existed before. What a thread, a worker start or its caller names goes before the pick. A worker start that names a program or login other than the picked one runs as without a pick. A thread or worker that exists keeps what it has, also at a Retry. With no pick, or while its login is off, signed out or marked with the other domain, each agent's own definition counts, as before. An agent that Ontic makes, a project's PM included, follows. One that somebody makes has its own, and so has one whose harness, model, login or effort somebody changes. Another login that Ontic takes at a limit is no such change. The agent's page says which it is, with the model and login of the pick, and one tap changes it. The migration let those follow that Ontic made and nobody had changed so since, and gave every other its own."
- id: ontic.agents.plain_reads
  priority: must
  statement: "The plain chat agent holds `thread.*`, `projects.list`, `status.threads`, `status.sessions`, `messages.*` and the read-only `conversations.read`, and its instructions end \"Use projects.list and status.threads for Ontic's projects and threads.\" On an existing installation the seeds add each of these grants once, on a starter host `messages.*` alone, and respect a later removal, and a plain agent still on its first instructions takes the new ones as a new version; one anyone changed keeps its own."
- id: ontic.agents.message_grants
  priority: must
  statement: "The Chief of staff, Triage PM, Worker template and the Operator hold messages.*. The helper and extractor can receive messages without this grant. Seeds add the grant once on an existing installation and respect a later removal."
- id: ontic.agents.definition_fields
  priority: must
  statement: "Pending items use the same lookup for an actor’s name and agent id. `Agents.get` treats only a hyphenated 36-byte UUID as an id. It looks up every other string by slug, including 16-byte slugs. An agent is an `agents` row (slug, name, kind, project or none, current version) whose definition lives in `agent_versions`: instructions, tools (each `<family>.<tool>` or a whole `<family>.*`), skills, mcpd mounts, whether the harness's built-in tools are on, harness, model, effort, profile, permission, owner-only per-agent `autonomy` overrides, optional `blueprint_role`, and optional `default_instance`. `kind` is chat, worker_template or system, the harness is one of Claude, Codex, Antigravity or Grok, and permission is run_free or ask. `Agents.create` and `Agents.update` refuse any other value with a changeset error and write no row and no change; agent actors cannot mutate `autonomy` (`:owner_only`), and owner autonomy updates live-refresh Gate rows and trigger `mcpd` sync. On /agents/new and /agents/:slug, skills and mcpd mounts show as chips with the DOM id `OnticWeb.AgentComponents.chip_id/2` gives, safe and distinct for any item text (chip-mcpd_mounts-jira stays as it is), and the add box clears once an added item lands (`ontic.agents.skill_mount_pickers`). Agent names are one line and at most 60 characters. The changeset drops brackets and refuses the owner and You in any case."
- id: ontic.agents.versions_append_only
  priority: must
  statement: "Every saved change to a definition, whether from `Agents.create`, `Agents.update` or `Agents.restore_version`, inserts one `agent_versions` row numbered one above the current version and points the agent at it, inside one `Ontic.Ledger.transact/3` whose change id the version records. A create writes v1, and the seeds create their agents the same way. No code path updates or deletes a version, and a raw UPDATE or DELETE on `agent_versions` raises."
- id: ontic.agents.stale_save_refused
  priority: must
  statement: "`Agents.update` and `Agents.restore_version` take `expected_version`. When it is not the agent's current version number, the call writes no version and no change and returns the current number. For a pending Restore, a version mismatch instead returns settled if a competing decision already settled that item. The agent page then shows \"Your change did not save. This agent became vN while the page was open.\" with Reload, N the current number, and keeps the unsaved edit in the form. A save that lands shows \"Saved as vN.\" with the new number. Line breaks the browser sends as CRLF count as LF, so instructions that only went through the form never read as an unsaved edit."
- id: ontic.agents.restore_copies_old_version
  priority: must
  statement: "Restore of vK on an agent at vN, with K below N, writes vN+1 whose instructions, tools, skills, mcpd mounts, harness, model, profile and permission equal vK's. Versions vK through vN stay unchanged and listed. An agent's restore keeps the autonomy of today, and its permission too once the owner picked how agents run or while an agent that asks may not start a free one (ontic.workers.keeps_ask). The owner's takes both. A restore passes the same checks as an update: the stale refusal, the login check and the agent-actor hold. Restore on an agent's change puts back the agent's name and project from before it too."
- id: ontic.agents.sent_layers
  priority: must
  statement: "/agents/:slug shows what Ontic sent the agent's last session at its start, one row for each part with its size as an estimate of tokens: the instructions, the writing rule, Ontic's own lines, Ontic's tools and the context. A row opens to its text, and a part that differs from the session before says so and opens with the removed and added lines. The context shows its size alone. The card says that the program adds a prompt, files and skills Ontic cannot see. A run of an experiment is no session of the agent here. With nothing saved yet there is no card."
- id: ontic.agents.version_diffs
  priority: must
  statement: "Version history names the agent whether the change recorded a slug or a UUID in either letter case. /agents/:slug lists versions newest first in pages of 20, with each version's number, time and author from its change record. Show 20 more reveals older versions. Show changes computes and opens the diff against the version before it, with removed lines first and added lines after, and unchanged lines in neither; the first version is a plain Created entry with no diff, since a diff against nothing would repeat the whole definition. The instructions field reads in the page's sans, not monospace, because they are prose. Every version except the current one carries Restore."
- id: ontic.agents.linked_pages
  priority: must
  statement: "/agents also lists the agents of each linked machine that is switched on (`OnticWeb.AgentLive.Linked`, #linked-agents-<machine>), chat agents first, archived ones with Show archived, under the same domain focus. The page asks each machine as it opens (`GET /peer/v1/operator/agents`). One that does not answer says so in its own list with Try again, and one on an older Ontic says to update it. A row opens /instances/:instance/agents/:slug (`OnticWeb.LinkedAgentLive`): instructions, tools, skills and MCP servers, what it runs on, its permission and autonomy, its open threads, the newest 20 with a count of the rest, and its versions, 10 at a time, each with Show changes. `OnticWeb.LinkedAgents` holds both ends. Which agents a link for one domain reads is the rule of `Ontic.Tools.ForLink.agents/1`, for the owner's pages as for agents' tools: one of the other domain and Ontic's own read as ones that are not here, and one of an opened project is a name that opens its thread. Such a link hears of no login of the other domain, nor of a mount or local read that only it reaches, of no name of another domain's agent in the history, of no thread of the other domain and of no third machine (ontic.agents.linked_host). Edit agent (#linked-agent-edit) opens the sheet of ontic.web.threads.req.linked_agent on the agent itself, so also for one with no thread, and an earlier version has Restore. GET /peer/v1/operator/agents/:slug/edit and POST /peer/v1/operator/agents/:slug answer them with the operator key alone, and that machine writes the change as its own page does, as the owner's, only over the version that the page or the sheet read. The page's `edits` says whether this machine may change the agent. False shows neither button, and without it, as from an older Ontic, one line says to update it there. A link for one domain changes only an agent of that domain on which no thread of the other domain runs, and restores only a version that its history shows, on a login it may name. What they type while a save runs stays as an edit to the new version. When that machine answers 401, 403 or that it has no such agent, the sheet closes and nothing of the agent stays on the page. New agent beside a machine's list (#linked-agents-<machine>-new) opens a sheet (`OnticWeb.Components.LinkedNewAgent`) with a blueprint to start from, the name, the kind, the project and the fields of Edit agent, and that machine makes the agent at v1 with its own slug for the name. It starts with the tools of /agents/new. The Project pick also offers \"+ Create a new project…\" with the fields of ontic.agents.new_agent_inline_project, and that machine then makes the project, the agent in it and its PM in the same order and with the same checks (`OnticWeb.AgentLive.NewProject`). A refusal writes nothing. A project made without all of its agent opens at /instances/:instance/projects/:slug with what was made and what was not. Until they pick a login it follows the project's domain. A link for one domain makes a project of that domain alone, reads of a taken name only that no project there can take it, and hears of no third machine that leads the project. GET /peer/v1/operator/new_agent tells the projects and logins it can have, and POST /peer/v1/operator/agents makes it. A link for one domain hears of and picks only those of that domain, makes no agent that it would not see, and reads of a taken name only that no agent there can take it. A refusal keeps what they typed, and a close asks first. New thread on the page of a chat agent that is not archived, and New thread with it in the menu of its row in the sidebar, POST to /peer/v1/operator/agents/:slug/threads, which opens a thread as New thread on that agent does there: in the project that it leads, else one of its own. The history for a link of one domain begins after the last time that the agent moved to another project, that its project moved to another domain or, for an agent without a project, that it ran on a login of the other domain."
- id: ontic.agents.linked_holds
  priority: must
  statement: "Edit agent and New agent on a linked machine change the tools, skills and MCP servers of an agent there with the parts of /agents (`OnticWeb.Components.LinkedAgentFields.holds_fields/1`): the tool switches, the skill and mcpd mount pickers with their notes, and the switches of the approved local reads. Nothing is saved before Save or Create, and Save writes all of it with the rest of the sheet as one version, over the version the sheet read. A switch that is off and on again is no edit. That machine sends its own tool switches, its skills, its mounts by name and the logins each serves, and the local reads of each login by server and tool, never an address, a command, a header or a variable. A new login drops the local reads it does not have. New agent also offers that machine's blueprints. A pick fills the kind, instructions, tools, skills, mounts and Run free, which all stay editable, and the sheet says what else the blueprint allows without asking when that machine does not send the autonomy. A link for one domain hears only of the mounts that a login of its domain reaches and of that domain's local reads, and gets a blueprint without the others. A skill has no domain, so such a link is offered those of the agents it sees. What it does not hear of stays in the agent when it saves, and nobody is told. A name it was not offered is refused in the words for one that is not there. A machine on an older Ontic sends none of this, so its sheet says to update it, and an older one here leaves the tools as they are."
- id: ontic.agents.linked_autonomy
  priority: must
  statement: "Edit agent and New agent on a linked machine also change the autonomy of an agent there (`OnticWeb.AgentComponents.autonomy_fields/1`, as on /agents, with what the agent's project gives for what it inherits). It saves with the rest of the sheet as one version, over the version the sheet read, and a blueprint fills it too. Edit agent has the switch Your MCP servers (`OnticWeb.OwnServersSwitch`), which no version holds and which saves right away, as on the agent's page there. A link for one domain changes both only for an agent that it may change (ontic.agents.linked_pages). Neither takes a link that manages the machine, on purpose, while the autonomy of a whole project does (ontic.access.req.manages_machine). A machine on an older Ontic sends neither, and its sheet does not show them. An older one here leaves the autonomy as it is."
- id: ontic.agents.linked_host
  priority: must
  statement: "Edit agent and New agent on a linked machine also change the Host saved for an agent there (ontic.agents.host, ontic.workers.host), with the machines that the agent's own page there offers (`OnticWeb.AgentHosts`). It saves with the rest of the sheet as one version, over the version the sheet read. Under a pick of another machine the sheet says what starts there and what stays, for a chat agent and for the Worker template. A link that serves both domains reads and picks every name. A link for one domain reads and picks the machine that has the agent and the one that asks. Any other Host reads there as another machine, on the page, in the sheet and in what a version changed. A save that leaves it keeps it, and a name that was not offered is refused in the same words whether that machine is known there or not. A machine on an older Ontic sends no Host, and its sheet does not show one. An older one here leaves the Host as it is."
- id: ontic.agents.linked_loops
  priority: must
  statement: "The page of an agent on a linked machine has the standing loops of its own page there: the same card (`<.standing_loops_card>`) with its routines and watches, a switch that pauses a routine, Stop on a watch, and for a chat agent the same sheet to add a routine, with the suggested loops of its blueprint. `OnticWeb.AgentLive.Loops` reads the rows and holds the draft for both pages. That machine sends them with the page, only those that a link of the domain shares by the rule of ontic.web.shell.req.linked_schedules, and no prompt. Pause, Stop and the new routine go through the routes of that rule and of ontic.web.shell.req.linked_schedule_edits, once, as the owner's, and the page reads the agent again after each. While a save runs its button is off. A refusal keeps the sheet with what they typed and says why, and a late answer never closes a sheet opened since. An agent that machine shows no more takes the card and the sheet off the page. An older Ontic there sends no loops, so the page says to update it."
- id: ontic.agents.linked_sent
  priority: must
  statement: "The page of an agent on a linked machine shows what its last session was sent as its own page there does (ontic.agents.sent_layers), with the same card. That machine sends the parts with the agent's page, a context by its size alone. A link for one domain reads the last session of that domain among the agent's newest 50, by the rule of the sessions such a link may know of, and only on a version that its history shows. What such a session read through a login of the other domain is left out of the tools, and Ontic's own lines come by their size alone, since they quote a project of that machine's settings as an example. Without such a session there is no card and nobody says why. An older Ontic there does not send it, so the page says to update it. When nothing of the agent stays on its own machine alone, the line under the cards is gone."
- id: ontic.agents.list_groups
  priority: must
  statement: "/agents lists chat agents first, then a Templates group holding every worker_template and system agent, each group in the order `Ontic.Agents.list/0` gives (creation order). Each row is `#agent-row-<slug>` and links to /agents/<slug>; a Templates row never links to a thread at /chat/<slug>. A chat row carries the agent's icon from `OnticWeb.AgentComponents.picks/1`, which reads each chat agent's stored pick (`agents.icon_shape` and `agents.icon_hue`, set as the row is inserted, ontic.web.shell.req.pick_stored) and walks the chat agents in creation order only for a row stored without one, so the chief of staff draws the same icon as the rail's pinned row; a Templates row takes no icon and sits on a neutral tile. The page carries `#new-agent`, and with no agents it reads \"No agents yet.\""
- id: ontic.agents.new_agent_page
  priority: must
  statement: "`#new-agent` opens /agents/new, which uses the same definition form and Runs on grid as /agents/:slug. Create agent writes v1 through `Agents.create`, with the slug `OnticWeb.AgentLive.slugify/1` makes from the name, and opens /agents/<slug>. The crumbs read \"Agents / New agent\" on /agents/new and \"Agents / <agent name>\" on an agent page, and both pages light the Agents place. A new agent's draft starts as Run free."
- id: ontic.agents.new_agent_inline_project
  priority: must
  statement: "On /agents/new the Project picker also offers \"+ Create a new project…\". Picking it shows #agent-new-project under the picker with Project name, Domain (Work or Personal) and, for a chat agent, \"Make this agent the project's PM\", checked by default. The domain starts as Work, or Personal when the draft's profile is personal, and until the owner picks a profile the Runs on grid follows the domain picked. A note under Domain reads \"Starts on a work profile by default. Any profile can run it.\", or the same for personal, in place of the caption under the Project picker. The project name is checked as they type, and a name whose short name another project holds names that project and the address, such as \"Support triage already uses /projects/triage. Pick another name.\" A submitted name another project already goes by is refused inside #agent-new-project, keeps the draft, and writes nothing. Create agent stays disabled until the project has a free name, and a submit forced past it writes no project and no agent. Otherwise it writes (`OnticWeb.AgentLive.NewProject`) the project through `Ontic.Projects.create/2`, then the agent in it through `Agents.create`, then, with the box checked on a chat agent, the agent as the project's lead, each as the owner, and opens /agents/<slug>. When the agent is not the PM, the project gets a PM of its own (`Ontic.Projects.Lead.ensure/3`), and the message says so. A write that fails after the project exists opens /projects/<slug> with a message that names what was made and what was not."
- id: ontic.agents.runs_on_domain_rule
  priority: must
  statement: "The Runs on grid lists the harnesses this host runs (ontic.platform.enabled_harnesses), plus any harness an agent already runs on, a model picker and every enabled profile of the chosen harness: the owner's table, then any profile active on this machine (`Ontic.HostCatalog`), any with a `profile_domains` row, such as one marked personal by hand that no agent runs on yet, or that an agent runs on. Once the catalog has answered, a profile this machine lacks stays listed and disabled and reads \"Not installed on this machine\" in place of its domain. The grid reads the profile domains in one query and the catalog from memory. Any other enabled profile can be picked for any agent (`ontic.domains.req.runs_on_grid`), a signed-out one once it is signed in. `Agents.create` and `Agents.update` refuse a profile the owner turned off (`Ontic.Domains.refusal/1`), and an agent's pick of a work login for a personal project (`ontic.domains.req.agent_default`), and write nothing. The editor drops unavailable local reads on a profile change. Before writing a version, the transaction locks the target profile mapping before the agent row and leaves out each new local read its domain does not have. It never refuses for one, and `agents.create` and `agents.update` name what they left out. A read the agent held stays through a move."
- id: ontic.agents.skill_mount_pickers
  priority: must
  statement: "On /agents/new and /agents/:slug, skills and mcpd mounts each add through a field with a `<.combobox>` (#skills-picker, #mcpd_mounts-picker) listing what `Ontic.HostCatalog` found on this machine: the shared skills with their descriptions, a link to nothing tagged Missing and one from a worktree tagged Worktree, and the mcpd mounts, a fenced mount reading \"Only for <profiles>.\". A pick adds the chip at once with the id `chip_id/2` gives, and a name the list lacks still adds with Enter or Add; mcpd mount names are trimmed, lowercased and deduplicated on save (`Ontic.Agents.Version.normalize_mounts/1`) because mcpd mount routes are case-sensitive. The list opens above its field when there is more room there, so no part of it lies under the footer of a sheet. Until the catalog answers the list shows that it is looking, and a scan that lands while the page is open replaces the options and redraws the notes. Quiet notes under the pickers say what a pin does (\"Pinned skills come first in this agent's slash menu. Its sessions can use every skill installed for their harness either way.\"), and name a pinned skill or mount this machine lacks, a skill whose folder is gone, mcpd switched off, a mount whose fence leaves out the agent's harness and profile, and on Codex the command that moves a mount still on a local command to mcpd: codex-profile sync, or mcp-cutover on a profileless machine. The notes name no file and no state word."
- id: ontic.agents.permission_picker
  priority: must
  statement: "The permission picker on /agents/new and /agents/:slug offers exactly two choices, run free and ask. A native draft starts on Codex in Ask. Every harness takes either choice on every install. Picking a changed permission saves a new version with permission run_free or ask, and a chat agent's live session takes it at once (ontic.runtime.floor.live_permission). A pick that saves no version, such as a stale one the page refuses, leaves the live session as it is."
- id: ontic.agents.first_tap
  priority: must
  statement: "A harness change keeps the permission. A harness change on /agents/:slug, a Restore there, on Home and on a peer's item act on the first tap, on every install and also when the version runs free. A Restore writes the selected version as a new one with its history intact. If Keep wins the pending item lock, a competing Restore writes no version and cannot grant Run free."
- id: ontic.agents.agent_actor_holds
  priority: must
  statement: "When the actor is an agent, an `Agents.update` or `Agents.restore_version` writes its version at once, whatever fields it changes. A change to permission, profile, tools or mcpd mounts also opens one `agent_changed` pending item naming the agent and the fields, which offers Restore to the version before the change. Its summary reads '<who> changed <agent>'s <fields> (now vN).', '<agent> changed its own <fields> (now vN).' when the agent edits itself, or '<who> restored <agent> to vK (now vN).'; the version's change reads 'Changed <fields>' or 'Restored vK', since its own page already names the agent. An agent that creates an agent reports '<who> created the agent <name>. It runs free on <harness> <profile>.', or '... It runs on <harness> <profile> and asks you before each tool.' The domain check still runs, so a profile the rule forbids is refused and nothing is written. An agent's change that touches only instructions, skills, harness or model reaches the owner as the `agent_changed` item `ontic.domains.req.other_fields_act` describes. The owner's changes to any field save at once with no item."
- id: ontic.agents.project_lead
  priority: must
  statement: "`Ontic.Projects.Lead.ensure/3` answers a project's lead agent and, when the project has none, makes one in a single ledger change under a transaction lock on the project, so concurrent calls make one agent and the project's `lead_agent_id` names it. The new lead is a chat agent of the project, slug `<project slug>-pm` (numbered `-2`, `-3` when taken) and name `<project name> PM` within 60 characters, built from the `project-manager` template's current version (falling back to `Ontic.Projects.Lead.default_charter/0` and `Ontic.Projects.Lead.tools/0` when absent or when the slug belongs to anything except a projectless worker template on a profile allowed for projectless agents): it renders `{{project}}` (the project's name), `{{owner}}` (`Ontic.Identity.display_name()` when `identity.json` sets one, else `\"the owner\"`, via `Ontic.Identity.reference/0`) and `{{review_label}}` (`Ontic.Identity.board_label()`) in the template's instructions and takes the template's permission, its tool grants (by default `ontology.*`, `sources.*`, `bw.*`, `workers.*`, `status.*`, `projects.list`, `conversations.read`, `messages.*`, `helpers.*`, `thread.*`, `shared.*`, `watches.*` and `pr.*`, with no outbox tool) and `builtin_tools`. The runtime (`harness`, `model`, `profile`, `effort`) still comes from `Ontic.Domains.default_runtime/1` for the project's domain. A Home or Work-only host without the template makes it in Run free, a starter host in Ask me. On Home and Work-only hosts a work project manager starts with the default work mcpd mounts (`slack`, `jira`, `sentry`, `datadog`, then the host's `HostDefaults.work_mounts/0`) and skills (`HostDefaults.work_skills/0`), filtered to mounts installed and permitted for its runtime profile and non-broken skills when `Ontic.HostCatalog` has scanned cleanly; a personal project manager starts with no mcpd mounts and no skills. On starter hosts it starts with no mcpd mounts, no pinned skills and the same rendered charter (neutral because `{{owner}}` falls back to `\"the owner\"` and `{{review_label}}` resolves to `\"human\"`). `Ontic.Agents.insert_in_tx/3` writes it inside that change with the checks `create/2` runs. When the host has no allowed profile, the call answers `{:error, {:no_allowed_profile, domain}}` and writes nothing. While a linked machine leads the project by its pin, or has a lead of its own for it and the owner never picked this machine, the call answers `{:error, {:led_elsewhere, machine}}` and writes nothing, also while that machine is offline. A caller can cap the new lead's permission with `permission:`. `Ontic.Projects.Lead.outcome/1` says in one sentence how the call went. The owner's call opens no pending item. After the change commits, and only for the owner, a repo project whose catalog entry has a bw board at the project's working folder, classified in the project's domain, gets that board added with `watch_on_home: false`; any other project adds no board."
- id: ontic.agents.project_setup
  priority: must
  statement: "The owner sets a project of this machine up on a linked one in one step. `Ontic.Fleet.Remote.project_offer/2` asks `GET /peer/v1/operator/projects` whether it is there, can be set up or cannot, with one sentence that says why, and `set_up_project/2` sends `POST` once and never again by itself. `Ontic.Projects.Setup` answers there behind the operator key. It finds the project by its repository, or with none by the short name in the same domain, and makes it with the asking machine's name and short name when they are free, in the checkout the repo catalog lists in that same domain, or with no folder when it has no repository. A project with no shared repository can name the folder on that machine the owner picked, which is used only when it exists there, the link may see it and it is not of the other domain. For a link that serves one domain, unless it sees all of this machine (`OnticWeb.Peer.Scope.sees_all?/1`), the folder has to be known to be of that domain, with no folder of the other one inside (`Ontic.Projects.LinkedFolder`), and the offer refuses it before anything is made, and no folder or checkout is used that is the vault, lies in it or has it inside (`Ontic.Projects.VaultFolder`). A second or concurrent call finds the same project and the same lead. While another machine leads the project it makes no lead (ontic.agents.lead_pin). It makes none either when the asking machine says that the project has no PM. Else its new lead gets the permission the project's lead has on the asking machine. A ticket board is linked only when the repository already has one (`Ontic.Bw.Provision.attach/1`), or, for a project with no repository, when exactly one listed board of its domain sits in a folder with the project's short name. The answer then says that it is linked, that the project has a board already, or why none was linked, and a board of the other domain counts as none. No board, source list, routine or watch is made or copied. A lead or a board that did not work leaves the project and answers one sentence. It refuses in words a repository with no checkout there that it cannot clone (ontic.agents.project_clone), one in the other domain, a short name another project has, and an archived project. Who asks for the lead of a project (`Ontic.Projects.Setup.here/2`) hears of one in a domain their link does not serve what they hear of none. Neither machine asks for or answers about a domain the link does not serve, and what such a machine reads names no project, name or repository it did not send itself. An older Ontic answers 404, which reads as updating. With no linked machine nothing is asked or stored."
- id: ontic.agents.project_clone
  priority: must
  statement: "A project whose repository has no checkout on the machine it goes to can bring it along (`Ontic.Projects.Clones`). The machine that has the project says where it is cloned from and about how big it is: the address of origin without a login in it, only https or ssh, and the bytes of its objects and files. The other machine answers `clone` when a folder of its repos gives the repository the domain of the project, no folder of its name is there, it has an agent login for that domain, and 5 GB stay free after it. Else it says why, and for the disk both numbers. The clone uses that machine's own git login, asks for no password and copies no key. It lies in `.ontic-clones` in the folder of repos until it is whole and is the repository that was meant. Then it is renamed to its place and the project is made in it. A call meanwhile answers `cloning`, and the asking machine calls again. What a clone that failed, was stopped (`DELETE /peer/v1/operator/projects/clones/:id`) or was cut off by a restart had written is deleted, and no project is made. A clone that is whole when the stop comes stays, with its project."
- id: ontic.agents.project_repository
  priority: must
  statement: "`Ontic.Projects.Repository` says which repository a project is, for its match on linked machines and the snapshot, with nothing for the owner to set. A tracked project has it as repo_key. A project with only a folder takes the remote that folder's checkout names (origin, else the first), read from the Git files at most every 30 seconds and never written to repo_key, which is unique. One open project per machine stands for a repository: the tracked one, else the oldest whose folder is a checkout of it, and any other matches nothing. When neither side has a shared repository, the same slug in the same domain matches, and the snapshot says no_repo for that."
- id: ontic.agents.lead_pin
  priority: must
  statement: "Of the linked machines that have a project, one leads it, and all of them say the same one (`Ontic.Projects.LeadPin`, ontic.decision.one_lead). projects.lead_pin holds the machine, its conversation's handle and name, the time, and a number that only grows. `take/3`, on the owner's word, names this machine with the highest number it knows plus one, and makes a lead first when the project has none. Taking it again while no other machine holds that number changes nothing. `learn/4` copies a higher number from a linked machine. With the same number only the machine the pin names renews its conversation, and another machine is noted as tied: neither gives way until the owner's next tap. Setting a project up elsewhere takes the lead for this machine first when no machine has it, and sends the pin along, so the other machine makes no lead of its own. Nothing else writes a pin: no clock, no election, no other choice of a lead conversation and no field of a form or tool. The pin of this machine always names the conversation that leads there now, and a copy of another machine's pin is sent on without its conversation. The snapshot sends lead_pin with every project in leads, null when there is none. After a snapshot of a machine that sends it, the peer learns its newer pins and sends it the ones it lacks to `POST /peer/v1/operator/projects/lead`, each at most once in ten minutes, outside the peer's own process. That route is behind the operator key, answers the pin it then has, and refuses a domain the link does not serve. A machine whose snapshot has no lead_pin runs an older Ontic, is sent nothing and changes nothing. With one machine nothing is asked or stored."
- id: ontic.agents.lead_stands_down
  priority: must
  statement: "When another machine comes to lead a project (`Ontic.Projects.LeadPin.elsewhere/1`), the conversation that led it here stands down, whether it is a thread the owner chose or the lead agent's own chat. While it has a live session it gets one message, `Ontic.Watches.Deliver.if_live/4`, which starts no session. Each later prompt of that conversation carries in its context block who leads now, the conversation to write to in the form `messages.send` takes, and that it starts nothing on its own, does what the owner asks there and lets what runs finish (`Ontic.Context.LeadElsewhere`). A prompt that is a command goes out alone. The brief of the project says who leads it, and `status.project` answers `led_by` with `machine`, `to` and `name`, the last two null while not known here. All of it comes from the pin, so a machine that is off or never sent a snapshot counts too, as long as it is linked by the rule that messages follow (`Ontic.Messages.linked?/1`). A name another machine wrote stands in quotes, cut short and without angle brackets. When this machine takes the lead back from another one, the conversation that leads here gets one message in the same way for that number, that it leads again and that the earlier limit is over. One with no live session reads that sentence in its first prompt after that, once, and nothing is stored for it but `back_from` in the pin, which is never sent. A first pin says nothing. No call is refused, and no watch or routine is paused. A project that has no lead here gets none while another machine leads it: `Ontic.Projects.Lead.ensure/3` answers `{:error, {:led_elsewhere, machine}}`, and only the tap that takes the lead makes one. Home here, what linked machines get of it and the open asks of a prompt leave out the project's handover steps and runs to grade (`Ontic.Handover.asked_here/1`), since the machine that leads asks for them. They stay open and are asked here again once this machine leads. With no pin, with a pin that names this machine, also a tied one, and when the link is gone, prompt, brief and answer stay as they were, byte for byte."
- id: ontic.agents.lead_chat
  priority: must
  statement: "One conversation leads a project (`Ontic.Projects.Lead.chat/2`): the thread the owner made its lead (projects.lead_thread_id) while it is open and in the project, else its lead agent's own chat. A leading thread with a title goes by that title everywhere a page names the PM: on the project's page, in the list of projects, in Edit project, as the one who signs in the thread and in its message box, as a linked machine shows it. Another thread of the same agent keeps the agent's name there. The plain chat agent has no chat of its own, so a project it leads has none until the owner picks a thread. Make this thread the PM stands in a project thread's More, and in Session info of a linked machine's thread, and acts on the first tap through `Ontic.Projects.Lead.lead_with/1`: the thread leads its project on its machine with the conversation it holds. The conversation that led there before is told to stop. What the project's tabs send to the lead goes to that conversation, no second one starts, the project page's Chat button opens it, its row carries the lead's mark, `status.project` names it as `lead` in the form `messages.send` takes (null when there is none), and the snapshot marks it as `lead`. Another lead agent clears the thread. Commitments from the PM workspace still go to the lead agent's own chat."
- id: ontic.agents.lead_elsewhere
  priority: must
  statement: "With a linked machine that serves the session's domain, `status.project` answers `linked` (`Ontic.Projects.Lead.linked/1`): one row for each linked machine that has the project, in the same domain, with `machine`, `project` (its slug there), and the `name` and `to` of the conversation that leads it there, `to` in the form `messages.send` takes, both null without a lead. It reads what those machines last sent and asks none of them. A machine that sends nothing here is missing. With no such machine the field is left out. `status.threads` marks the row that leads its project with `lead` true, and `thread.open` answers the new thread's `to`."
- id: ontic.agents.seed_chief_of_staff
  priority: must
  statement: "Seeds create `chief-of-staff`: kind chat, no project, Claude on a personal profile, permission run_free, holding the status, projects and agents tool families, `messages.*`, `helpers.*`, `thread.*`, `shared.*`, `watches.*`, `pr.status`, `decisions.*`, `commitments.*`, `routines.*`, `conversations.read`, `look.set_tokens` and the read-only `ontology.search` and `ontology.explain`, with the five workers tools in `tools_off`. It and the Operator are the only seeded agents that hold `look.set_tokens`. Its instructions are `Ontic.Agents.ChiefCharter.text/1`, in a Home and a neutral Starter wording: it briefs across projects and machines, sends work to the conversation that leads a project, files its own follow-ups, looks after projects, agents, routines and the look, starts no project work itself and puts nothing personal where work can read it. They name only tools the seeded chief holds. A chief still at the seeded v1 from before the ontology reads gains them as v2 at the next seed run. A chief none of whose versions held `pr.status` gains it once at the next seed run, on Home, Work and Starter, whatever its text. A seed run never changes the permission, model, login or mounts of an agent that exists, so an install's chief and Triage PM keep theirs. Its text it changes once for each new charter: a chief on Home or Starter whose every version still holds a text that an earlier seed run wrote, under whatever name the owner had then, takes today's charter as one new version, and the workers tools join what is already switched off, unless an earlier version had them off, so one the owner switched on again stays on. The text decides, never who saved the version, so an edited text in any version, or a Restore of an older text, keeps the chief as it is. A chief on a Work host is left alone."
- id: ontic.agents.seed_triage_pm
  priority: must
  statement: "Seeds create `triage-pm`, named Triage PM: kind chat, project triage, Claude on the work profile, permission run_free, holding `archive.search`, `shared.*` and `projects.list`. A triage-pm none of whose versions held `archive.search`, or `projects.list`, gains it as a new version over its current definition at the next seed run, once. Its instructions require a `[[f-...]]` marker on every claim that comes from the ontology, tell it to apply the `needs-owner` label to bw tickets that need the owner, and treat \"you missed X\" as a task to search the sources for X, assert what was missing and report it."
- id: ontic.agents.seed_worker_template
  priority: must
  statement: "Seeds create `worker`, named Worker: kind worker_template, permission run_free, holding `shared.*`, with instructions to work directly in its Ontic worktree against the ticket's verification contract or ad-hoc brief (running targeted tests and fast static checks without forcing `/implement`), to call decisions_ask with a ticket that needs the owner and not only label it `needs-owner`, and on an ad-hoc brief (ontic.workers.prompt_workers) to ask with decisions_ask too and to end with what it did, what it verified and what is left, with no ticket to label or close. A deployed Worker template whose current instructions are still older unedited worker copy takes today's as one new version at the next seed run, once, on Starter too; one anyone changed, or put back to an older text, keeps its own."
- id: ontic.agents.profile_moves
  priority: must
  statement: "At boot, and after the owner maps a profile in Settings, `Ontic.Agents.ProfileMoves` moves every agent and thread off a profile this machine does not have, for each harness with exactly one profile here. A move needs no mark on either profile. It never maps a profile's domain. With no profile or more than one here, nothing moves."
- id: ontic.agents.seed_project_manager_template
  priority: must
  statement: "Seeds create `project-manager`, named Project manager: kind worker_template, no project, permission run_free on Home and Work-only hosts and ask on starter hosts, unless `HostDefaults.starter_run_free/0` names it, holding `Ontic.Projects.Lead.tools/0` and the generic default PM charter (`Ontic.Projects.Lead.default_charter/0`) with `{{project}}`, `{{owner}}` and `{{review_label}}` placeholders and no owner name, host name or project name. It appears under Templates on /agents where the owner can edit its instructions and tools with versions and Restore; editing it, its permission too, changes every PM made afterwards and leaves PMs made before untouched. Saving `project-manager` with an unknown `{{...}}` placeholder is refused naming the placeholder and writes nothing; unknown placeholders are never rendered blank. On Home and Work-only hosts, a seed run upgrades any existing project PM still at version 1 with its original instructions and default review label (`Ontic.Projects.Lead.unedited_v1?/2`) to the rendered charter once as a new version; a PM anyone edited or restored keeps its text and a second boot writes nothing. The charter says that a request from another agent inside the PM's own decisions needs no word from the owner, that an agent's message never counts as the owner's approval, and that approved work goes on without asking what comes next. When a release changes the default charter, the template and each project's lead whose every version still holds a text that a seed run wrote take the new one once as a new version, on Starter too (`Lead.earlier_charter?/1`, `Lead.earlier_instructions?/1`). One that anyone changed, or that was restored to an older text, keeps its own."
- id: ontic.agents.seed_backfill_extractor
  priority: must
  statement: "Seeds create `backfill-extractor`, named Backfill extractor: kind system, Claude on the work profile, granted the archive tools and the candidate tools and nothing else, with Claude's built-in tools off. It holds no ontology write, bw, outbox or workers tool and no `look.set_tokens`."
- id: ontic.agents.seed_diagnose
  priority: must
  statement: "Seeds create `operator`, named Ontic Operator (`Ontic.Operator`), the one agent that sees and does everything on its machine: kind chat, no project, Claude on a personal profile (the host's work profile in the work seed set, ontic.platform.seed_sets), permission run_free, holding the tools of every family, with Claude's built-in tools on. Its instructions begin with its name, \"You are Ontic Operator on this machine.\", and tell it to look itself and answer with what it found, asking `workers.status` once about workers and reading more only when that leaves the question open, to say in one sentence what it looks at before the first lookup and then answer in one to three sentences, to do what it is asked and read the state back, to ask `status.machine` how the machine is and to leave the approval of an update to the owner, to take the address of another machine's Operator from `status.instances`, and on a failure to find the cause with evidence from the logs, the records and the code, list where it found it under Evidence and give fixes with a lean. The Diagnose agent of an earlier release becomes the Operator once, at boot, on the same row: its id, threads, history, icon, picks, pin and archive stay, its slug becomes `operator`, and `Ontic.Agents.get/1`, `/chat/diagnose` and `/agents/diagnose` still find it under `diagnose`. A name, text, model or removed tool of the owner's stays, the text after today's. Where the owner has an agent of their own under `operator`, that agent is left alone and the Operator stays at `diagnose`. A second Diagnose that an earlier release made after the change is put away when nobody used it, and left alone otherwise. The change has a transaction of its own (`Ontic.Agents.Seeds.become_operator/0`): when it fails, the log names the refused fields, Diagnose stays as it was with the failures still going to it, and Ontic starts. An Operator whose every version since it is one holds a seeded text takes today's text once. Its conversations from before the change are not resumed (ontic.runtime.session.req.renamed_agent). The Operator receives a failure's brief as the owner. Under \"Ledger lines, quoted:\", every line from the ledger begins with the Markdown quote marker."
- id: ontic.agents.operator_domain
  priority: must
  statement: "The Operator answers within the domains of its machine. On a machine that serves work only it runs on a work login and reads as a work session: its tools name no personal thread, watch, routine or mount, and it ends no personal watch. On a machine for both domains it reads both, so a message over a link for work only does not reach it there: the sender reads that nobody goes by that name, and nothing starts."
- id: ontic.agents.writing_rule
  priority: must
  statement: "`Ontic.Agents.WritingRule` holds the house writing rule: write for a reader on a phone, lead with the answer, paragraphs of three sentences at most, things named in words rather than by path or id, file paths, ids, shas and log lines in a final section headed Evidence as `path:line - what it shows`, at most one heading level above it, and list items of two lines with at most three bold words. `Ontic.Runtime.Launch.build/3` appends it after version instructions on owner-facing `:chat`, `:thread`, and `:side_chat` sessions (and omits it on internal `:worker`, `:helper`, `:extractor`, and `:eval` sessions)."
- id: ontic.agents.helpers_granted
  priority: must
  statement: "The seeds create the `helper` template (kind worker_template, run free, instructions \"Answer the brief. Write the files it asks for. Leave a repo's own files alone unless the brief tells you to change them. End your turn with the answer.\", which a template whose every version holds an earlier seeded text takes once at boot, on Starter too, and an edited or restored one does not, grants `ontology.search`, `ontology.get`, `ontology.facts`, `conversations.read`, `bw.list`, `bw.show`, `archive.search`, `thread.*` and `shared.list`). The triage PM, the chief of staff and the Operator hold `helpers.*`, and they and the helper template hold `thread.*` (ontic.tools.show_file): fresh installs from their definitions, deployed ones as one new version each per grant, once, so a grant the owner removes stays removed. Seed runs apply the same rule to each agent's shared-folder grant when none of its versions has held that grant. The agent page's tool switches offer \"Helpers: Ask another agent or model for a check or a second opinion.\" and \"Show files: Show you files in the thread without typing them out.\" The Tools card offers a Shared folder switch for writing and listing files and a List shared files switch when the agent holds the list-only grant. Candidates can read standing facts and propose candidates for the backfill. The footer reads \"Switches save right away, and Restore undoes any change. Permission changes apply right away. Other changes apply on the next session.\" The Runs on picker's models come from `Ontic.Harness.Models`, the one list `helpers.ask` reads, gemini-4-neon included."
- id: ontic.agents.starter_activation
  priority: must
  statement: "`Ontic.Agents.Seeds.activate_starter/2` runs phase 2 on starter hosts only (returning `{:error, :not_starter}` on Home and Work-only hosts) and accepts only owner or system actors (refusing agent, remote or backfill actors with `{:error, {:unauthorized_actor, actor}}`). Given an enabled, installed harness profile (`Ontic.Runtime.Profiles.installed?/2`), a valid optional `extractor_model`, and an activation domain matching the host's projectless-agent domain rule (`:personal` on any starter host serving `:personal`, refusing `:work` on a dual-domain starter host upfront with `{:error, {:personal_domain_required, :work}}`; `:work` on a work-only starter host, defaulted automatically when omitted; refusing unserved domains with `{:error, {:domain_not_served, domain}}`), it atomically maps the profile in `profile_domains` only if absent (refusing a domain mismatch on an existing mapping with `{:error, {:profile_domain_mismatch, existing, domain}}` without overwriting it or creating partial agents) and creates each missing starter agent (`chief-of-staff`, `plain`, `worker`, `helper`, `project-manager`, `diagnose`) in `ask` permission by default, a template whose slug is in the host's `starter_run_free` (`HostDefaults.starter_run_free/0`, a list in host.json) in `run_free`, with empty `mcpd_mounts`, empty `skills` and neutral instructions containing no employer names or operator-specific labels (using the `human` bw label on the starter worker). It creates `backfill-extractor` (`builtin_tools: false`) only when `extractor_capable?: true` and `Ontic.Agents.Seeds.extractor_supported?(harness)` holds (currently Claude only). The first owner New thread can request activation on personal-only starters. So does the first worker start on a starter host without a `worker` template, also one from a linked machine, on a login that is ready. With no such login the start answers that the machine has no Worker agent yet. On an activated Starter missing `project-manager`, boot creates only that template, in the same permission as activation does, using the projectless chief’s runtime. A chief still on a seeded text takes the neutral charter once at boot (ontic.agents.seed_chief_of_staff). Once current, repeated activation or subsequent `Ontic.Ontology.Seeds.run!/0` runs write nothing, preserve owner edits and never run legacy Home/Work permission or grant upgrades over starter agents."
- id: ontic.agents.host
  priority: must
  statement: "The Host saved for an agent (`agent_versions.default_instance`) is where its new chats start when nobody picked a machine (`Ontic.Threads.Host`). It counts for New thread with an agent, in a project or with neither, on every page, and for `thread.open` without an instance. A machine picked by hand wins, this one too, and so does the machine that a project page names on its New thread. That page offers the PM's Host first while it can take a thread. The machine that the owner picked there as the PM's host comes before the Host saved for that agent, this machine too. Agents are not copied: the chat starts with the agent of the same address there, on the instructions, login and grants it has there, and only when it is of the same domain, not archived and, for an agent of a project, of the linked project. A project's PM is found by its project. A Host that is not linked, switched off, out of reach, does not share the domain, has no such agent or project, or refuses, does not lose the chat: it starts here, and a toast or the tool's answer says why in one line. New thread waits 4 seconds at most for the Host and then starts here. A `thread.open` whose request got no answer opens nothing here, since the thread may run there, and says so. A running thread never moves. A thread in a worktree of this machine, one opened from another, Ask, a snapped picture and a routine's own thread start here, and what another machine started here is not sent on. Routines and watches stay on the machine that has them. The agent's page says under the pick (#agent-host-says) what it does, or why chats start here for now."
- id: ontic.agents.blueprint_autonomy_loops
  priority: must
  statement: "`Ontic.Agents.Blueprints` offers starter role blueprints (`project_pm`, `slack_jira_monitor`, `pr_watchdog`, `research_analyst`, `worker_template`) selectable on `/agents/new` via `<.blueprint_picker>` to prefill role, instructions, tool grants, and default autonomy while remaining editable. `OnticWeb.AgentComponents` promotes `watches.*`, `pr.*`, `messages.*`, `decisions.*`, `commitments.*`, `routines.*`, `conversations.read`, and `logs.*` into categorized `<.switch>` groups. `/agents/new` and `/agents/:slug` provide `<.host_affinity_picker>` (`agent_versions.default_instance`) and `<.autonomy_grants_card>` (`Inherit | Allow | Ask` overrides and Slack/Jira allowlists persisted to `agent_versions.autonomy`). `/agents/:slug` provides `<.standing_loops_card>` listing linked routines and watches with `<.standing_loop_sheet>` to attach new routines. `OnticWeb.AgentLive.Diff` diffs `blueprint_role`, `default_instance`, and `autonomy` across immutable versions and Restore restores all three."
- id: ontic.agents.archive_lifecycle
  priority: must
  statement: "`agents.archived_at` is a nullable `system_only` timestamp managed through owner-only `Ontic.Agents.archive/2` and `Ontic.Agents.unarchive/2`, which broadcast `{:thread_changed, {:chat, slug}}` on `Ontic.Agents.Presence.topic()` so connected rails and Home's Your agents refresh immediately without navigation. Agents that code starts by name (`worker-template`, `worker`, `helper`, `project-manager`, `backfill-extractor`, and any `kind: :system` agent) are protected (`Ontic.Agents.protected?/1`) and return `{:error, :protected}` on archive. Every other agent archives, the chief of staff, the Operator and the plain agent included: Home then keeps what waits on the owner over an empty state with Restore, and `Ontic.Threads.default_agent/0` passes over an archived agent while another one can answer. `Ontic.Agents.list/1`, `of_project/1`, and `active_profiles/0` exclude archived agents by default (`include_archived: true` returns them), while `get/1` keeps resolving archived rows. `/agents/:slug` and `/agents` `<.row_menus>` offer `Archive agent` with an Undo `<.toast>` for non-protected agents. The toast says how many threads left the sidebar with the agent (`Ontic.Agents.Presence.thread_count/1`): those with a row until then, so not its own chat and no thread that is settled or snoozed, unless it waits or is stuck. And `/agents` provides a `Show archived` toggle with `Restore` buttons."
- id: ontic.agents.chief_rest
  priority: must
  statement: "The owner can use the chief of staff of a linked machine in place of the one here (`Ontic.Agents.Rest`). `/agents/chief-of-staff` offers 'Use the one on <machine>' for each linked machine whose last snapshot says `chief_here`, also while that machine is out of reach, and offers nothing without one. A machine that only connects here and lets no snapshot be read (ontic.platform.open_line) is asked instead and offered while it is connected, and an open page gets the button when it connects. While such a machine says nothing, the page of a resting chief does not say that it has none. The sheet names the active routines, watches, subscriptions and open promises of the chief here and the number of open questions to the owner, and says what becomes of each. On the owner's confirm, and for no other actor, the chief is archived in one change with `agents.rest`, which keeps the machine and the ids of what paused: its enabled routines and command routines with a time, and the active watches and subscriptions of its own chat and its threads. A running turn ends first, then its session. While it rests no chat of it starts, for a routine, a watch, a message or the owner. A message to it is refused with the address of the other chief. A due promise, a due watch that its last turn set and the owner's answer to one of its questions wait and reach it at once when it is back. Its question keeps its card, which says by the answer that it reads it when it is back, also on a linked machine. A run started by hand is skipped with the reason. Home links to the Operator in place of the chief and asks nothing about the watches that paused with it. Its chat stays readable, with a line in place of the message field. Its page lists the paused routines with Open and Copy text, says when the other machine has no chief at work any more, and offers 'Bring this one back'. That, or any other restore of the agent, starts again what the tap paused and is paused still, and nothing else. A timer that fell due meanwhile runs then. Nothing is sent to the other machine, and no agent tool does any of this."
```

```spec-scenarios
- id: ontic.agents.scenario.bad_kind_or_permission
  covers:
    - ontic.agents.definition_fields
  given:
    - "an empty agents table and the work project triage"
  when:
    - "`Agents.create` runs for slug `scout` with kind `bot`, then with kind chat and permission `always`, then with harness `gemini`"
  then:
    - "each call returns a changeset error, no `agents` or `agent_versions` row exists for scout, and `changes` gained no row"
- id: ontic.agents.scenario.save_appends_version
  covers:
    - ontic.agents.versions_append_only
  given:
    - "triage-pm at v3, whose v1 has model opus"
  when:
    - "the owner saves new instructions with expected_version 3, then a test runs a raw `UPDATE agent_versions SET model = 'haiku'` on v1 and a raw `DELETE` of v2"
  then:
    - "v4 holds the new instructions and the change id of that save, triage-pm points at v4, v1 to v3 are byte-for-byte unchanged, and both raw statements raise"
- id: ontic.agents.scenario.seeds_start_at_v1
  covers:
    - ontic.agents.versions_append_only
  given:
    - "an empty ontic_test database"
  when:
    - "`priv/repo/seeds.exs` runs"
  then:
    - "chief-of-staff, triage-pm, worker and backfill-extractor each have exactly one version, numbered 1, and each version carries a change id present in `changes`"
- id: ontic.agents.scenario.stale_save_shows_reload
  covers:
    - ontic.agents.stale_save_refused
  given:
    - "triage-pm at v7 open on the owner's /agents/triage-pm, and the chief of staff then saving v8 through `Agents.update` with expected_version 7"
  when:
    - "the owner edits the instructions and saves with expected_version 7"
  then:
    - "no v9 exists, the page shows \"Your change did not save. This agent became v8 while the page was open.\", and their edited instructions are still in the form"
- id: ontic.agents.scenario.fresh_save_receipt
  covers:
    - ontic.agents.stale_save_refused
  given:
    - "triage-pm at v8 loaded on /agents/triage-pm"
  when:
    - "the owner changes the model to sonnet and saves with expected_version 8"
  then:
    - "v9 has model sonnet and the page shows \"Saved as v9.\""
- id: ontic.agents.scenario.restore_v1_as_v4
  covers:
    - ontic.agents.restore_copies_old_version
  given:
    - "an agent `scout` whose v1 has model opus and permission ask, v2 has model sonnet, and v3 has permission run_free"
  when:
    - "the owner clicks Restore on v1 with expected_version 3, then another tab restores v2 with expected_version 3"
  then:
    - "v4 has model opus and permission ask and otherwise equals v1, v1 to v3 are unchanged and listed, and the second restore writes nothing and shows \"Your change did not save. This agent became v4 while the page was open.\""
- id: ontic.agents.scenario.diff_removed_then_added
  covers:
    - ontic.agents.sent_layers
    - ontic.agents.version_diffs
  given:
    - "an agent whose v1 instructions are the lines \"Cite facts.\" and \"Report after.\" and whose v2 instructions are \"Cite facts.\" and \"Ask before deleting.\", saved by the owner"
  when:
    - "the owner opens /agents/<slug> and selects Show changes on v2"
  then:
    - "v2 is listed above v1, v2's diff shows \"Report after.\" as removed before \"Ask before deleting.\" as added and does not mark \"Cite facts.\", v2 names the owner, and Restore shows on v1 and not on v2"
- id: ontic.agents.scenario.seeded_list_groups
  covers:
    - ontic.agents.list_groups
  given:
    - "the four seeded agents"
  when:
    - "the owner opens /agents"
  then:
    - "`#agent-row-chief-of-staff` and `#agent-row-triage-pm` come before the Templates group, Templates holds `#agent-row-worker` and `#agent-row-backfill-extractor`, no Templates row has a link to /chat/, and `#new-agent` is present"
- id: ontic.agents.scenario.empty_agent_list
  covers:
    - ontic.agents.list_groups
  given:
    - "no agents"
  when:
    - "the owner opens /agents"
  then:
    - "the page reads \"No agents yet.\" and `#new-agent` is present"
- id: ontic.agents.scenario.new_agent_new_project
  covers:
    - ontic.agents.new_agent_inline_project
  given:
    - "/agents/new open, with the seeded Support triage holding the short name triage"
  when:
    - "the owner picks \"+ Create a new project…\", names it Vendor desk in Work, picks Claude on work, names the agent Vendor lead and click Create agent"
    - "on a second try they pick Personal and force a submit on work, then name the project Triage, then force one with no name"
    - "on a third try they name the new project Support triage in Work and click Create agent"
  then:
    - "the first lands on /agents/vendor-lead with Vendor desk in the work domain led by Vendor lead"
    - "the forced submits show the rule, \"Support triage already uses /projects/triage. Pick another name.\" and \"Name the new project.\", and write no project, agent or change"
    - "the third shows \"A project named Support triage already exists. Pick another name.\" inside #agent-new-project, keeps the draft and writes no project, agent or change"
- id: ontic.agents.scenario.create_from_new_agent
  covers:
    - ontic.agents.new_agent_page
  given:
    - "the personal project agent-env and /agents open"
  when:
    - "the owner clicks `#new-agent`, names the agent Release manager, picks Claude on personal, and click Create agent"
  then:
    - "/agents/new showed the crumbs \"Agents / New agent\", the page lands on /agents/release-manager with crumbs \"Agents / Release manager\", the Agents place is lit, and release-manager has exactly v1"
- id: ontic.agents.scenario.any_login_for_any_agent
  covers:
    - ontic.agents.runs_on_domain_rule
  given:
    - "the personal project agent-env, Claude work, k3 and personal, and a Claude profile `scratch` with no mark"
  when:
    - "the owner opens the page of an agent of agent-env and picks k3, and moves the chief of staff to Claude work"
  then:
    - "all four Claude profiles can be picked with nothing in the way, and both saves write a new version"
- id: ontic.agents.scenario.pick_run_free
  covers:
    - ontic.agents.permission_picker
  given:
    - "triage-pm at v3 with permission ask"
  when:
    - "the owner opens /agents/triage-pm and picks run free"
  then:
    - "the picker offered exactly two choices, and v4 has permission run_free"
- id: ontic.agents.scenario.swap_with_no_turn_saves_at_once
  covers:
    - ontic.agents.first_tap
  given:
    - "triage-pm at v5 on Claude with no live session"
  when:
    - "the owner picks Codex on team in the Runs on grid"
  then:
    - "no confirm step shows and v6 has harness Codex and profile team"
- id: ontic.agents.scenario.restore_run_free_first_tap
  covers:
    - ontic.agents.first_tap
  given:
    - "a Codex agent at v5 in Ask on a starter host, whose v4 runs free"
  when:
    - "the owner taps Restore on v4"
  then:
    - "no question shows and v6 holds v4's definition with Run free"
- id: ontic.agents.scenario.chief_asks_for_permission_change
  covers:
    - ontic.agents.agent_actor_holds
  given:
    - "triage-pm at v2 with permission ask and the actor `{:agent, chief_id, session_id, 4}`"
  when:
    - "the chief calls `Agents.update` with permission run_free and expected_version 2, then the owner taps Restore on the `agent_changed` item"
  then:
    - "the first call writes v3 with permission run_free, opens no hold, and opens one `agent_changed` item naming triage-pm and permission; Restore writes v4 with permission ask"
- id: ontic.agents.scenario.owner_permission_change_saves
  covers:
    - ontic.agents.agent_actor_holds
  given:
    - "triage-pm at v2 with permission ask and the actor the owner"
  when:
    - "the owner sets permission to run_free with expected_version 2"
  then:
    - "v3 has permission run_free and no hold or pending item is opened"
- id: ontic.agents.scenario.chief_seed
  covers:
    - ontic.agents.seed_chief_of_staff
  given:
    - "the seeded database"
  when:
    - "the test reads chief-of-staff and every seeded agent's current version"
  then:
    - "chief-of-staff has kind chat, no project, harness Claude on a profile whose domain is personal, tools covering the status, projects and agents families plus `look.set_tokens`, and no other seeded agent but the Operator holds `look.set_tokens`"
- id: ontic.agents.scenario.triage_pm_seed
  covers:
    - ontic.agents.seed_triage_pm
  given:
    - "the seeded database"
  when:
    - "the test reads triage-pm's current version"
  then:
    - "it has kind chat, project triage, harness Claude on work, `archive.search` among its tools, and instructions that contain `[[f-`, `needs-owner` and `you missed`"
- id: ontic.agents.scenario.triage_pm_gains_archive_search
  covers:
    - ontic.agents.seed_triage_pm
  given:
    - "a deployed triage-pm at v2, the owner's model change over a v1 seeded without `archive.search`"
  when:
    - "the seeds run twice"
  then:
    - "triage-pm is at v3, holding `archive.search` beside every v2 tool and v2's model"
    - "a later version the owner saves without `archive.search` keeps it out at the next seed run"
- id: ontic.agents.scenario.worker_seed
  covers:
    - ontic.agents.seed_worker_template
  given:
    - "the seeded database"
  when:
    - "the test reads worker's current version"
  then:
    - "it has kind worker_template, permission run_free, and instructions that contain `/implement` and `needs-owner`"
- id: ontic.agents.scenario.extractor_seed
  covers:
    - ontic.agents.seed_backfill_extractor
  given:
    - "the seeded database"
  when:
    - "the test reads backfill-extractor's current version"
  then:
    - "it has kind system, harness Claude on work, every granted tool is in the archive or candidate family, Claude's built-in tools are off, and no ontology write, bw, outbox, workers or `look.set_tokens` tool is granted"
- id: ontic.agents.scenario.project_manager_template_seed_and_edit
  covers:
    - ontic.agents.seed_project_manager_template
    - ontic.agents.project_lead
  given:
    - "a seeded database with `project-manager` at v1"
  when:
    - "an owner edits `project-manager` with an unknown placeholder `{{host}}`, then saves valid instructions and tools, then creates a new PM for a project"
  then:
    - "the unknown placeholder save is refused naming `{{host}}` and writes nothing"
    - "the valid edit writes v2, the new PM renders `{{project}}`, `{{owner}}` and `{{review_label}}` with no placeholder left and takes v2's tools, and PMs made before the edit stay unchanged"
- id: ontic.agents.scenario.project_lead_v1_upgrade
  covers:
    - ontic.agents.seed_project_manager_template
  given:
    - "an existing project PM on unedited v1 instructions and another project PM with edited instructions"
  when:
    - "the seeds run twice"
  then:
    - "the unedited v1 PM gains the rendered charter once as a new version, the edited PM stays unchanged, and the second seed run writes nothing"
```

```spec-verification
- kind: tagged_tests
  covers:
    - ontic.agents.restart_outdated
    - ontic.agents.plain_reads
    - ontic.agents.watch_grants
    - ontic.agents.helpers_granted
    - ontic.agents.definition_fields
    - ontic.agents.effort
    - ontic.agents.follows_pick
    - ontic.agents.versions_append_only
    - ontic.agents.stale_save_refused
    - ontic.agents.restore_copies_old_version
    - ontic.agents.sent_layers
    - ontic.agents.version_diffs
    - ontic.agents.linked_pages
    - ontic.agents.linked_host
    - ontic.agents.linked_holds
    - ontic.agents.linked_autonomy
    - ontic.agents.host
    - ontic.agents.linked_loops
    - ontic.agents.linked_sent
    - ontic.agents.list_groups
    - ontic.agents.new_agent_page
    - ontic.agents.new_agent_inline_project
    - ontic.agents.skill_mount_pickers
    - ontic.agents.runs_on_domain_rule
    - ontic.agents.profile_moves
    - ontic.agents.permission_picker
    - ontic.agents.first_tap
    - ontic.agents.agent_actor_holds
    - ontic.agents.seed_chief_of_staff
    - ontic.agents.seed_triage_pm
    - ontic.agents.seed_worker_template
    - ontic.agents.seed_project_manager_template
    - ontic.agents.seed_backfill_extractor
    - ontic.agents.seed_diagnose
    - ontic.agents.operator_domain
    - ontic.agents.writing_rule
    - ontic.agents.project_lead
    - ontic.agents.project_repository
    - ontic.agents.project_setup
    - ontic.agents.project_clone
    - ontic.agents.lead_pin
    - ontic.agents.lead_stands_down
    - ontic.agents.lead_chat
    - ontic.agents.lead_elsewhere
    - ontic.agents.starter_activation
    - ontic.agents.blueprint_autonomy_loops
    - ontic.agents.archive_lifecycle
    - ontic.agents.chief_rest
```
