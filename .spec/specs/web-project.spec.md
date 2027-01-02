# Project page and fact panel

`OnticWeb.ProjectLive` serves /projects, /projects/:slug and
/projects/:slug/edit, and `OnticWeb.NewProjectLive` the wizard at /projects/new. A project page has three tabs: Overview, Timeline and
Handover, and Handover shows only when the project takes over from another
agent. Overview lists what is linked to the project in six sections, under a
stats row whose counts open review filters. The fact panel opens from a fact
row, a `?fact=` link or any citation chip. It shows each source with its
excerpt and an Open link, offers Confirm, Correct and Override, and keeps
History and Links. On the phone it is a medium-detent sheet. Uploads take Teams
transcripts, and `/files/:source_id` opens uploads and artifact files where they
live, read only, behind the login. Stage P adds the Timeline tab and the
one-hop map under Links.

Intent: The owner corrects a stale fact in the project view and sees the change in
History with their name (operator job step 4, spec Scenario 2). They review the
backfill through filters instead of scrolling 412 facts, and they open the
meeting transcript a fact came from (04d H3, H4). The spec asks that the project
view show everything linked to a project, and that every fact show its source
with confirm and correct controls. A thumbs up never confirms facts they did not
look at (reading 5), while a filtered review list they are looking at confirms in
one tap with one Undo (the owner's friction ruling, 2026-12-04), and no view draws
the whole graph (design.graph). Stages
B3a and P advance it; P runs off the acceptance path.

```spec-meta
id: ontic.web.project
kind: module
status: draft
summary: "The project page lives at /projects, /projects/new, /projects/:slug and /projects/:slug/edit, with tabs Overview, Timeline and Handover. Overview shows stats whose counts link to ?review=unreviewed|conflict|changed|gone and ?source=, then people, decisions, tickets, conversations, artifacts and sources with kind glyphs. The fact panel lists sources with excerpts and Open, offers Confirm, Correct (inline) and Override, a filtered review list offers Confirm these N with one Undo, keeps a History disclosure with names, and lists Links; on the phone it is a medium-detent sheet with 44 px actions. Chips render unreviewed (dashed), retired ('Changed to <value>'), replaced (struck), unknown ref and source gone. Correct writes a confirmed row and their name in history. Uploads take .vtt, .txt and .docx of any size with a sha256 and one upload source each. /files/:source_id is read-only behind the login, refuses paths outside its allowlist, sends a sandbox CSP and opens an upload at its offset. P adds the Timeline (month breaks, 'You were here') and the one-hop map capped at 12 with fold nodes; there is never a whole-graph view."
surface:
  - "lib/ontic_web/live/project_live/tickets.ex"
  - "lib/ontic_web/live/project_live/starter_board.ex"
  - "lib/ontic_web/live/project_tab_live.ex"
  - "lib/ontic_web/live/bw_workbench.ex"
  - "lib/ontic/bw/workbench.ex"
  - "lib/ontic/projects/board_links.ex"
  - "lib/ontic/projects/board_link.ex"
  - lib/mix/tasks/ontic.bench.project.ex
  - "lib/ontic_web/live/project_live.ex"
  - "lib/ontic_web/live/new_project_live.ex"
  - "lib/ontic_web/live/new_project_live/wizard.ex"
  - "lib/ontic_web/live/new_project_live/steps.ex"
  - "lib/ontic_web/live/new_project_live/places.ex"
  - "lib/ontic_web/live/new_project_live/launch.ex"
  - "lib/ontic_web/live/new_project_live/folders.ex"
  - "lib/ontic_web/live/new_project_live/folder_picker.ex"
  - "lib/ontic_web/live/project_live/facts.ex"
  - "lib/ontic_web/live/project_live/people.ex"
  - "lib/ontic_web/live/project_live/set_up.ex"
  - "lib/ontic_web/live/project_live/linked.ex"
  - "lib/ontic_web/live/project_live/machines.ex"
  - "lib/ontic_web/live/project_live/tabs.ex"
  - "lib/ontic_web/live/project_live/linked_board.ex"
  - "lib/ontic_web/live/project_live/linked_work.ex"
  - "lib/ontic_web/linked_projects.ex"
  - "lib/ontic_web/linked_project_edit.ex"
  - "lib/ontic_web/linked_autonomy.ex"
  - "lib/ontic/fleet/pins.ex"
  - "lib/ontic_web/live/project_live/linked_uploads.ex"
  - "lib/ontic_web/peer/body.ex"
  - "lib/ontic_web/components/linked_project_sheet.ex"
  - "lib/ontic_web/live/project_live/fields.ex"
  - "lib/ontic_web/linked_worktrees.ex"
  - "lib/ontic_web/linked_repos.ex"
  - "lib/ontic/repos/browser.ex"
  - "lib/ontic_web/linked_folders.ex"
  - "lib/ontic_web/peer/folder_controller.ex"
  - "lib/ontic_web/peer/repo_controller.ex"
  - "lib/ontic_web/live/project_live/repos_there.ex"
  - "lib/ontic_web/linked_sources.ex"
  - "lib/ontic_web/linked_inputs.ex"
  - "lib/ontic_web/linked_archive.ex"
  - "lib/ontic_web/linked_accounts.ex"
  - "lib/ontic_web/live/project_live/linked_sources.ex"
  - "lib/ontic_web/live/project_live/linked_accounts.ex"
  - "lib/ontic_web/live/project_live/linked_worktrees.ex"
  - "lib/ontic_web/live/project_live/worktrees_there.ex"
  - "lib/ontic_web/peer/project_controller.ex"
  - "lib/ontic_web/live/project_live/boards_there.ex"
  - "lib/ontic_web/live/project_live/ask_there.ex"
  - "lib/ontic_web/live/project_live/linked_handover.ex"
  - "lib/ontic_web/live/project_live/linked_backfill.ex"
  - "lib/ontic_web/live/project_live/truth.ex"
  - "lib/ontic_web/components/project_components.ex"
  - "lib/ontic_web/components/fact_components.ex"
  - "lib/ontic_web/components/fact_author_sheet.ex"
  - "lib/ontic_web/controllers/file_controller.ex"
  - "lib/ontic/files.ex"
  - "lib/ontic/uploads.ex"
decisions:
  - ontic.decision.ledger_transact
  - ontic.decision.split_endpoints
  - ontic.decision.facts_with_sources
  - ontic.decision.fact_confirmation
  - ontic.decision.pointers_not_copies
  - ontic.decision.domain_rule
  - ontic.decision.one_tap_target
  - ontic.decision.test_tiers
  - ontic.decision.friction_floor
```

```spec-requirements
- id: ontic.web.project.req.add_local_board
  priority: must
  statement: "A starter can review a local checkout without configuring scan roots. Before Add repo and local board the repo sheet explains the branch change and that existing local boards stay available offline. Only without a local board does a read-only checkout, missing identity or an unreachable remote with no other reachable board lead to a private board. The starter checks that Beadwork runs before creating a project. Only the active attachment request for the exact selected folder can show suggestions or errors or navigate, even when two clones share a repo key. On starter hosts Board keeps setup available after an interrupted attachment until the repo link is confirmed. Legacy hosts with a listed board need no starter confirmation. Discovery stays read only. After attaching the board the project offers up to three sourced decisions one at a time with Keep, Edit and Skip, then opens Board. Each action applies only to the suggestion currently displayed. New ticket selects that board. A board that could not be attached says the real reason (`Ontic.Repos.Starter.add/1`), such as a project that already works in the folder in the other domain, or a repo with no commit. Chat on a tracked repo opens its project whether or not the catalog still lists the repo, and with no login to run on it says what ontic.attention.no_agent says."
- id: ontic.web.project.req.machine_strip
  priority: must
  statement: "The head of a project's page says each thing once (`OnticWeb.ProjectLive.Machines.read/1`). The crumbs share their line with Artifacts, Pin and More, and More (#project-more) holds Edit project, Upload files, Reload project and Archive or Restore. Under the title and the line about the project one line (#project-pm) names the PM, its state, its machine and since when. As soon as a second machine has the project or can get it, one strip (#lead-place) shows every machine side by side, the linked ones by name and this one last, each with its state or Offline. A bar marks the host. A tap on a machine opens a menu with what it takes now: Make host, Open chat and New thread. The machines that do not have the project yet stand behind a last +N (#project-places). What the owner must decide or know stands in one line under the strip (#lead-notice) with its button: two machines that were both picked, a host out of reach, or no PM picked here. With one machine there is no strip. New thread (#new-thread) starts at once on the host, or here when no host was picked, with the login of the PM there (`Ontic.Threads.create/3` with no login named), and wears that machine's tag as soon as another one can take a thread. Its arrow (#new-thread-on) lists the other machines and, when more than one login fits the project's domain, every signed-in login of this machine, those of the domain first. With neither there is no arrow. When the host cannot take a thread there is only the list, which says why. A double click makes one thread. With no room for both, as on a phone with a long name, the tag gives way first and stays in the name of the button. With nothing to choose the phone's plus is in the bar. An archived project keeps Restore and has no strip."
- id: ontic.web.project.req.lead_place
  priority: must
  statement: "The strip of a project's page holds each linked machine that has a lead for the project too (`Ontic.Fleet.Remote.of_project/2`), as #lead-row-<machine>--<slug> with the machine's name, its state or Offline, its unread dot and its program's mark, and in its menu the lead's name, Open chat and New thread. New thread sends the project's short name there and the project's own domain, whatever the focus is, starts one thread per click, is off until the answer and is not drawn while that machine is out of reach. The machine is checked against the page's own rows. When no conversation leads here yet, #lead-pick says which thread to open and that Make this thread the PM picks it (ontic.agents.lead_chat). With neither it draws nothing."
- id: ontic.web.project.req.lead_pick
  priority: must
  statement: "On the page of a project that a linked machine has a lead for, or a part in its pin, #lead-pin says which machine leads it (ontic.agents.lead_pin) and since when, and #lead-notice since when that machine is out of reach. Make host in this machine's menu (#take-lead) makes this machine the lead, also while the other one is out of reach, and tells each online machine that has the project once. Make host stands in that machine's menu (#make-lead-<machine>--<slug>) when its Ontic knows pins and it is in reach, and runs `Ontic.Fleet.Remote.take_lead/2` in its own start_async, one call per click. The machine is checked against the page's own rows, and both are off until the answer, while #project-pm says that the PM moves. The machine that leads has no such item. After a timeout the page says that a second click is safe. When two machines were made the lead while apart, it names both and offers each. With no pin and a lead here it says that each machine keeps its own lead. A machine with an older Ontic says in its menu that it keeps its own PM until it is updated. A machine that this one cannot open but that holds the link open from its side is in reach (`Ontic.Fleet.Line.open?/1`). When this one is set to open it and cannot, #lead-notice says that this machine cannot open it, that it still reaches this one, and that this machine can take over, with the same button. Where only the other side opens the link, nothing is said. While a linked machine leads, or has the only PM, #lead-pin says on which machine it is led. Chat with the lead (#chat-lead-there) then opens the chat there while that machine is in reach, in place of the button to a lead here, or that would make one, and of the one in that machine's menu. Out of reach only Open chat in that menu is left. The conversation that led here stands in the list of threads. A row on /projects names the machine too, and its Chat opens the chat there and is not drawn while it is out of reach. Handover and Backfill ask the lead here nothing. While two machines were made the lead apart, the lead here stays the one that all of these open. A tap that would make a PM while a linked machine has one for the project, picked or not, opens that one, or says that the machine is offline and makes nothing. With no linked machine nothing is asked or drawn."
- id: ontic.web.project.req.set_up_there
  priority: must
  statement: "Once the project page connects it asks each online linked machine that serves the project's domain whether it has the project (`Ontic.Fleet.Remote.project_offer/2`), once per page and machine, each in its own start_async and never on a fleet refresh. It skips a machine whose snapshot names a lead for it. The last part of #lead-place, +N (#project-places), opens one row for each such machine (#project-place-<machine>): Set up on it (#set-up-<machine>) when it can, or one line with the reason. A machine that has a lead stands in the strip itself. A click runs `Ontic.Fleet.Remote.set_up_project/2` once and the button is off until the answer. After a timeout the line says that a second click is safe. A machine that has the project without a lead draws no row while this machine leads it (ontic.agents.lead_pin), since nothing is left to set up there, and right after the click its line says that it has the project now. A note about the lead or the board shows as sent. An offline machine draws no row, and with no linked machine the page asks and draws nothing."
- id: ontic.web.project.req.facts_line
  priority: must
  statement: "While fact sync is on (ontic.platform.fact_sync), #project-facts under the PM is one quiet line about the project's facts on the linked machines (`OnticWeb.ProjectLive.FactsLine`): with which machines they are up to date, when the one asked longest ago last was, and how many facts stayed home on either side, or with which machines they do not travel. A tap opens #facts-line, which names each machine with that time, each reason for facts that stayed home with its count, or why the project has no match there, or that the link lets no facts through and on which machine to look at it. Below that, #facts-kept links to each fact that the secret scan keeps on this machine and names the rule that stopped it, with no part of the fact (`Ontic.Ontology.Sync.kept/1`). A machine that does not have the project is left out, since Set up on it says so. The line follows `Ontic.Fleet.FactSync.topic/0` with no reload. A successful `Ontic.Fleet.Remote.set_up_project/2` or `Ontic.Fleet.Remote.take_lead/2`, and a PM taken here, asks for a run and neither waits for it nor fails with it. Only after such a tap does the line say that a run goes on, until it ends, because runs also follow each change of a fact. When facts are in conflict, #facts-conflicts beside it counts them and opens them in Review, on the machine that has the PM only. An archived project draws no line, and neither does the page while the sync is off or before any machine said something about the project."
- id: ontic.web.project.req.set_up_from_form
  priority: must
  statement: "On the last step of /projects/new each online linked machine that serves the picked domain is asked what it has of the project (`Ontic.Fleet.Remote.project_offer/3`), 400 ms after the last change and in its own start_async. An answer about an earlier draft is dropped. Each draws a row (#wizard-place-<machine>) that says what it has: a checkout, the project itself, the folder the project starts in, a PM for it, a repo it can clone, no copy, or the reason it cannot. A machine with a checkout starts switched on. Cloning is the owner's pick, so a machine that would clone first starts switched off. A machine that takes projects of the other domain alone is named with that reason. The PM runs on offers this machine and each machine that can run it, and is not drawn once a linked machine has a PM for the project. Create project makes the project here first. With another machine picked for the PM none is made here: that one is set up first and makes the PM, `Ontic.Fleet.Remote.take_lead/2` pins it there, and only then the switched-on machines follow, each asked once (`Ontic.Fleet.Remote.set_up_project/3`). The page lists each step while it runs and then lands on the project's page. When a machine failed the project here stays and the page says the reason. With no linked machine nothing is asked or drawn."
- id: ontic.web.project.req.page_budget
  priority: must
  statement: "The page budget records separate authenticated HTTP and connected mount costs for Overview, Review, Truth, Timeline, Handover and Archive. Truth loads at most 50 rows per snapshot and updates only the previous and selected rows when the panel changes. It also covers opening and closing a fact, opening a fact from Timeline, bulk confirmation, a new agent form change, and the high-data Agent and Look pages. Total SQL statements, statements per table and statements during connected renders stay within the checked-in ceilings, as do server renders, connected HTML bytes, main element counts, socket assign bytes and action diff bytes. Each initial ceiling allows 15 percent headroom, rounded down. Later work can lower a ceiling. Raising one requires a spec amendment. The artifact drawer reads artifact_memberships once in place of the graph lookup on connected mounts. Decisions stays within 47 statements with eight online peers that acknowledged their grants. The Sessions index allows 25,216 assign bytes with the live thread rail. Timeline keeps its row lookup outside socket assigns and stays within the existing assign limits. Handover allows up to three connected renders so Downloads and board checks can finish after the first render. Archive allows up to 1,050 connected main elements for folded blocks with a preview, a character count and an expand control. The project page measures bounded Overview and Review mounts, Show more, and bulk confirmation. Opening a fact only reads what the panel needs, and closing one runs zero project reads. Project edit validate reads no `threads` row: the open-thread check of `Projects.personal_refusal/2` runs only when a save reaches `Projects.update`, so its ceilings stay as they are. Every connected mount that reads presence allows one statement on `threads`, the open project threads (ontic.web.shell.req.thread_rows), and one more statement in all. The project page's connected mount allows one more statement on `threads`, and one more in all, for its Threads list (ontic.web.project.req.threads). Dead renders and actions read no `threads` row. Overview reads `project_boards` once for the project's hand-linked boards (ontic.web.project.req.board_links); the Board tab's mount and the quick drawer opened on a project page each read it once too, under their own ceilings. The Board tab's link adds two main elements to every project page, and the Accounts tab's link two more, so bulk confirmation allows 64. USAGE1's More entry beside BW-UI's drawer mount and Board tab let Timeline and its earlier page, Handover, bulk confirmation, the large archive and an Agent page allow 0.5 to 1 KB more connected HTML."
- id: ontic.web.project.req.routes
  priority: must
  statement: "Behind the login, OnticWeb.ProjectLive renders the project list at /projects, the project page at /projects/:slug and the edit form at /projects/:slug/edit, and OnticWeb.NewProjectLive renders the wizard at /projects/new. The project page renders the tabs Overview (#tab-overview) and Timeline (#tab-timeline), plus Handover for projects that have it, chosen by ?tab=overview|timeline|handover, with Overview when ?tab is absent. Exactly one tab carries aria-selected=true, and it is the tab whose content renders. The HTTP response for a project shows its header, lead action, Edit and tabs. The connection loads the active tab and any open fact. All that a tab loads, Overview's threads and review counts included, renders below the tabs (#project-tabs), so they stay in place while a tab loads and on every tab click."
- id: ontic.web.project.req.handover_tab_rule
  priority: must
  statement: "The project page renders #tab-handover only when the project's handover_from is set. On a project without it, no Handover tab renders and ?tab=handover renders Overview."
- id: ontic.web.project.req.index
  priority: must
  statement: "/projects lists every project as a row #project-row-<slug> that links to /projects/<slug>, in two groups. On other machines (#peer-projects) lists every project of the linked machines that their link may see and this one does not have, each by its name with its PM and domain. It reads their last snapshots. An older Ontic lists one once a worker, an agent or a waiting item names it. The filter strip narrows them too, by name, short name and machine, and counts what it hides. Projects holds the pinned projects and every project that tracks no repo. Repos holds the unpinned repo projects, then the local repos Ontic.Repos.Catalog found that no project tracks (#repo-row-<key>), most recently active first, at most 15 until 'Show all N repos'. A row with no lead agent reads its domain and kind, or its domain and 'repo', then 'no PM yet' ('Work unit, no PM yet.'). The lead agents of the listed projects load in one query. A filter strip narrows both groups by text over name, short name, repo key and folder (a size sm field, 16 px on the phone) and by domain (a segmented All, Work, Personal), with 'Clear filters' while either is set. When a set filter leaves nothing, the page says 'Nothing matches these filters.' and how many projects and repos it hides, and never says so when there is nothing to hide. An untracked repo's row patches to /projects?repo=<key>, which opens a read-only sheet with its folder, repo key, domain tag, bw board status and the facts already held about its repo node, and writes no row. The sheet offers two bordered buttons: 'Chat with <Name> PM' tracks the repo (Ontic.Repos.ensure_project/3), makes its PM (Ontic.Projects.Lead.ensure/3) and opens /chat/<pm-slug> with no session started; 'Track as project' tracks it, makes its PM and opens /projects/<slug>, with a message that says why when no PM was made. On the desktop each repo row also offers a bordered Chat; on the phone a row stays one tap target. The connected list asks the catalog to refresh when it is older than 30 seconds, follows 'repos:catalog' and offers Refresh. A folder the catalog could not finish reading shows a failure (OnticWeb.ProjectComponents.repo_scan_failure/1) with Retry and Ask Operator, and the repos it did read stay listed. /projects always renders #new-project, linking to /projects/new. With no projects and no local repos it reads 'No projects yet.'; when the list query fails it shows one line and a Retry control and no project rows."
- id: ontic.web.project.req.new_project
  priority: must
  statement: "/projects/new (`OnticWeb.NewProjectLive`) makes a project in three steps: where it lives, what it is, and who runs it on which machines. Step 1 takes an existing folder, a new folder or no folder. The list holds the repos found on this machine, filtered as the owner types, a typed path is read as a folder, and a folder that an open project has cannot be picked. A new folder names its parent, and can start with Git and a ticket board. The folder fills in the name, the address and the domain until the owner sets them. A folder of another domain sets the domain again, and one that no rule places leaves it open, so the owner picks it. Step 2 holds the name, the address, a description, the domain, and under More options the kind, Part of and Takes over from. An address another project holds is refused there. Step 3 holds the PM and the linked machines (ontic.web.project.req.inline_pm, ontic.web.project.req.set_up_from_form). Continue stays off until its step is complete, with one sentence beside it that says what is missing, and a step that can be reached is opened from the stepper too. Project summary shows what will be made and changes with each pick. Nothing is written before Create project, which writes as the owner, once. A new folder is made first. When it cannot be made no project is written and the wizard says why. When a later step fails what was made stays, and the project's page says what did not work. On the desktop the buttons stay in view at every height. On the phone they are pinned to the bottom, and the page never scrolls sideways."
- id: ontic.web.project.req.folder_picker
  priority: must
  statement: "Browse in the wizard opens the folder picker (`OnticWeb.NewProjectLive.FolderPicker`), a dialog on the desktop and a sheet on the phone. It shows the folders of this machine, or of a linked one that it can read, with the rules of ontic.web.project.req.folder_browser and ontic.web.project.req.linked_folders. The crumbs and Up go back, a path can be typed, a filter narrows the list, and hidden folders show only when asked. Each folder wears what it has: Git with its branch, a ticket board, a .spec folder, its domain, and In Ontic when an open project has it. New folder makes one where the owner stands and opens it. On the desktop a click selects a folder and a double click opens it, and the arrows, Enter and Backspace do the same by keyboard. The choice stands in full at the foot, and nothing in the wizard changes before Choose. A folder that an open project has can be opened but not chosen. A failed read says why and keeps the list that was there."
- id: ontic.web.project.req.project_form
  priority: must
  statement: "/projects/:slug/edit renders one form with Name, Short name, Kind (Unit, Initiative, Program), Domain (Work, Personal), PM, Part of, Working folder and Takes over from. Its submit, Save changes, stays disabled until a field changed. A save writes through Ontic.Projects as the owner and lands on /projects/<slug>. A short name another project holds is refused on the form and writes nothing. A new short name moves no file: `projects.folder` keeps the name of the project's folders below the state, archive and uploads roots (`Ontic.Projects.Project.folder/1`), and a later project that takes the old short name gets a folder name of its own. Takes over from can be set, changed or cleared at any time."
- id: ontic.web.project.req.form_domain_refusal
  priority: must
  statement: "The project form and the wizard save either domain whatever the project's lead runs on. They refuse the Work domain with a working folder the repo catalog files as a personal repo, unless a work project can have it (ontic.domains.req.repo_domain). The refusal names the repo, under the folder field on the form and under the domain in the wizard, and the submit or Continue stays off until the domain or the folder changes."
- id: ontic.web.project.req.inline_pm
  priority: must
  statement: "The last step of /projects/new starts on a new PM, ahead of an agent the owner already has and of no PM. /projects/:slug/edit does not offer a new one, and a submit that sends it on edit leaves the lead as it was. The wizard names the manager the project gets. Create project writes the project, then makes its manager through Ontic.Projects.Lead.ensure/3 as the owner, which names it '<Name> PM', puts it on the default login for the project (ontic.domains.req.default_runtime) and sets it as the lead, each a change of its own, and lands on /projects/<slug>. When the manager cannot be made, the project stays, and the page lands on it with a message that says the project was created, why the manager was not, and to pick a PM with Edit project. When a linked machine runs the project's PM, none is made here and the message says on which machine it runs. Making a PM starts no session."
- id: ontic.web.project.req.pm_machine
  priority: must
  statement: "/projects/:slug/edit shows \"The PM runs on\" (#project-pm-machine) once a linked machine that is in reach and knows pins has the project, or runs its PM. It lists the machine that runs the PM today first, then this one and the others. While this machine and a linked one each keep a PM and no pin settles it, or two were picked apart, it reads \"Not picked yet\", and any machine can be picked, this one too (`OnticWeb.ProjectLive.Leading.picked/1`). Picking another one names under the field what the save does, and counts as a change. Save writes the project's fields first, then moves the PM: here with `Ontic.Projects.LeadPin.take/1`, to another machine with `Ontic.Fleet.Remote.take_lead/2` in its own start_async, once, with the button off until the answer. A move that fails keeps the saved fields and says why. A machine the page does not list moves nothing. No PM is deleted or changed by a move."
- id: ontic.web.project.req.overview_sections
  priority: must
  statement: "Overview leads with Needs attention, Working now and up to five Active decisions with View all. Reference, People & machines, Agents, Artifacts, Conversations and Sources follow when present. Each row renders its kind glyph. Reference lists each entity once using its newest visible claim before pagination. The overview skips automatic pull request links, deployment receipts and structural links. An approved kind no section names, such as one approved from an agent's proposal, joins its family's section: people, decisions, work as Tickets, sources as Conversations, artifacts, agents as Agents. A section with no items does not render. Overview also offers one bordered Open <board> tickets button for each listed board configured for the project slug or matching the working folder. Each opens the Tickets browser filtered to that board, alongside the ontology's Tickets section. A project with no facts reads 'No facts yet. Upload a transcript, or ask <lead> to add what it knows.', or with no lead 'No facts yet. Upload a transcript, or chat with its PM.' The header's one filled button is Chat, whose name says with whom, linking to the lead's thread. The header overflow holds #edit-project, Upload files and Reload project at every width and closes after a pick or a tap outside it. Each reference section opens with at most 20 facts newest first, with Show 25 more to continue. Sources opens with at most 25 sources, ordered by when they were recorded, kind and locator, with Show 25 more to continue. On a project with no lead agent, the header's one filled button is 'Chat with <Name> PM' (#chat-lead), the submit of a one-button form (#start-pm-form) that makes the PM through Ontic.Projects.Lead.ensure/3 as the owner and opens its thread. Opening the page makes none, and the same tap twice makes one. An archived project has no such button. Pin to sidebar (#head-pin), beside the crumbs at every width, toggles the project's rail pin as the owner and shows a toast with Undo. Unpinned it reads 'Pin to sidebar' ('Pin' on the phone) with an outline bookmark; pinned it reads 'Pinned' with a solid bookmark and the ink fill. Overview offers Add board when the catalog finds a bw board in the working folder that is not on the list; it adds the folder the catalog read, in the domain Ontic.Repos.Domain classifies it, off Home, whatever the click sends. A listed board the owner added shows a Watch on Home switch (Ontic.Bw.set_watch_on_home/3). When that board is personal while a work repo project's lead runs on a work profile, Overview says that the lead cannot read its tickets, with 'Move project and PM to personal', which runs Ontic.Projects.align_personal/2: the project, the nodes it owns and its agents on work profiles move to personal in one change."
- id: ontic.web.project.req.source_names
  priority: must
  statement: "Git commits, Git files, GitHub reviews, pull requests and truth snapshots show their source type when untitled. A source reads by its name, never by a Slack conversation id (C, D or G followed by capitals and digits). `OnticWeb.ProjectLive.Facts.source_label/1` names a Slack source by its title, the channel's name from the approved source list such as '#support-triage'; without one, by the channel name its locator holds, 'Direct message' for a DM, else 'Slack message' or 'Slack thread'. A title that holds a Slack id is passed over the same way. Every place a source shows puts the source's own day beside its label, so one source reads the same day everywhere: a fact row, a Sources row and the fact panel read '<label>, <day>' (`Facts.dated_label/1`), as '#support-triage, Oct 19' or 'Direct message, Oct 29'. A fact row names each distinct source once, the first then how many more ('#support-triage, Oct 19 and 1 more'), and a fact citing no source shows its own day. The title of a list filtered to one source ends in the source as a sentence reads it (`Facts.sentence_label/1`): a name as written, '5 facts from #support-triage, Oct 19', and a label with no name of its own lower case with its article, '1 fact from a direct message, Oct 29'; its empty state reads the same way."
- id: ontic.web.project.req.conversation_names
  priority: must
  statement: "A fact about a session's conversation names it as the owner knows it: its thread's title ('Week two, for Ana made in Week two report'), or for a session with no titled thread its agent and when it started ('Triage PM, 16:37', through `Ontic.Stamp`). The node's stored name, which holds a UTC stamp and part of the session's id, never shows in an Overview row, a review list, the fact panel's statement, its Links or its History (`OnticWeb.ProjectLive.Facts.name_conversations/1`)."
- id: ontic.web.project.req.section_counts
  priority: must
  statement: "Overview omits counts on fact sections. Sources, whose title already names what it counts, reads the bare number, '7'. A review list's title leads with its count: '12 unreviewed facts', '1 fact in conflict', '3 facts an agent changed', '2 facts with a missing source', or '5 facts from #support-triage, Oct 19' for a list filtered to one source. An empty list says so in its title alone, 'No unreviewed facts' or 'No facts in conflict from a direct message, Oct 29', and nothing under the title repeats it. Section and Review totals count the whole matching list even when the page shows only the first rows."
- id: ontic.web.project.req.stats_links
  priority: must
  statement: "Truth Health and the review queues exclude personal facts, nodes and projects in Work. Work review rows, source filters and source lists omit citations from Personal projects. The folded review row shows how many of the project's facts are unreviewed, in an open conflict, changed by an agent after the owner confirmed or corrected them, and missing all visible origin sources, computed via CTE-joined subqueries without per-row correlated scans. Each count links to /projects/<slug>?review=unreviewed, conflict, changed or gone, and a zero count does not render. Each row in the Sources section shows how many of the project's facts cite it and links that count to ?source=<source id>. Every count equals the total matching rows available through its link."
- id: ontic.web.project.req.review_filters
  priority: must
  statement: "The unreviewed count and list omit quiet provisional agreements. Bulk confirmation skips all agreements. Otherwise ?review=unreviewed lists exactly the project's facts whose review is unreviewed and that are in no open conflict and no agent changed, since those two have their own filters; conflict lists those in an open conflict; changed lists those an agent changed after the owner confirmed or corrected them; gone lists facts with at least one visible origin and no visible origin still available. Agent turns do not count as origins. The filter ?source=<id> lists those citing that source. No filter lists a retired row. Each listed row opens its fact panel in place. A filter that matches nothing names itself in the list's title, such as 'No unreviewed facts'. Review starts with at most 50 rows ordered oldest first by recorded time and ref. Show 50 more continues the list."
- id: ontic.web.project.req.fact_panel
  priority: must
  statement: "The panel, conflict labels and button names, history and direct links respect the project domain, including when the person also belongs to a personal project. The fact panel opens from a fact row, from /projects/<slug>?fact=<ref> and from any citation chip. It shows the fact's statement and review state, then every source with its label, its date and its stored excerpt of at most 280 characters. Each source that is not gone has an Open link, and Open on an upload source or an artifact-path source links to /files/<source id>; a gone source shows the source-gone mark and no Open. For a fact about a decision it also shows who decided, why and what the decision supersedes, each only when recorded and each a link to its own fact, so one that takes no row can still be reviewed. While a standing supersedes link points at the decision from one that has a claim of its own, the panel names that decision in full under \"Superseded by\", and Links never lists an incoming supersedes. Those three take no row of their own in Current decisions or in Decisions on /memory unless they need review or the decision has no other claim, and a settled status counts as one. A decision another one supersedes reads \"Superseded by\" with that decision's name under its row. The panel renders a History disclosure and a Links section listing the fact's direct links, each linking to its item. A fact link opens the panel even when its row is outside the loaded page. Opening or closing the panel preserves the body and counts without reading them again. Saving a correction, overriding, resolving a conflict or undoing a change refreshes the open tab."
- id: ontic.web.project.req.confirm
  priority: must
  statement: "Confirm renders only on a fact whose review is unreviewed or that an agent changed after the owner confirmed or corrected it. One tap commits one change attributed to the owner that sets that fact's review to confirmed and touches no other fact, and every chip for it then renders solid. A review list filtered to `?review=unreviewed`, alone or with `?source=`, also offers \"Confirm these N\", with N the number of facts the list shows: one tap calls Ontic.Ontology.confirm_unreviewed/4 to confirm the shown IDs still in that project and filter at write time. A fact that left the bucket is skipped. The toast counts the rows actually confirmed and offers one Undo that returns each to its review before the tap in one change. The digest thumbs up still confirms no fact."
- id: ontic.web.project.req.correct
  priority: must
  statement: "Correct opens an inline field in the panel holding the fact's current value, with Cancel and Save correction. Saving a different, non-empty value calls Ontic.Ontology.correct/3 with the owner as the actor: the panel then shows the new value as confirmed, the old row is retired, and History gains an entry naming the owner with the old and the new value. Saving an unchanged or empty value, or Cancel, writes nothing."
- id: ontic.web.project.req.override
  priority: must
  statement: "Override renders only on a fact an agent changed after the owner confirmed or corrected it. One tap makes the value they confirmed the current, confirmed fact again through one change attributed to the owner, and History keeps the agent's value under the agent's name."
- id: ontic.web.project.req.fact_retract
  priority: must
  statement: "For a current agreement the owner can Change or Retire the revision shown. Change and Retire both require the open revision in the displayed project. A stale revision cannot replace or retire its successor. Retirement leaves older choices in History. The fact panel offers Retract, a quiet text button, on every fact agents still read. One tap retracts the value through `Ontic.Ontology.retract/3` and raises a toast 'Retracted <value>. Agents no longer read it.' whose Undo reverts it. The panel stays on the retracted fact, its review lamp reads Retracted and no Changed to line shows. A fact no longer read says why in its review lamp: Retracted, Merged (a merge folded it into another fact, which also replaces the Replaced lamp) or Corrected."
- id: ontic.web.project.req.fact_undo
  priority: must
  statement: "Confirm, Save correction and Override each show a toast with Undo. Undo commits a change that names the undone change and returns the fact to the value and review it held before the action, through Ontic.Ontology.undo/2, which refuses when a later change touched the same rows or when the change wrote no fact. When a correction made from unreviewed Review is undone, the restored row returns to that list and its Confirm these N count. History keeps both the action and its undo."
- id: ontic.web.project.req.history_names
  priority: must
  statement: "Fact history and the Changed by label resolve the same agent by a 16-byte slug or an uppercase UUID. The History disclosure lists every change to the fact in time order. Each entry shows when it happened, who made it by name (You for their own changes, the agent's name, or Backfill) and what changed, and no entry shows a bare id in place of a name. History describes only visible writes. A conflict with a hidden fact says Conflict opened. Other unrecognized updates say Changed because a ledger reason can include a private value. History loads automatically when its fact opens. The disclosure stays closed until opened. It shows a spinner while loading and offers Retry and Ask Operator if loading fails. Retry loads History again with the fact panel still open."
- id: ontic.web.project.req.phone_sheet
  priority: must
  statement: "Below 760 px of viewport width, the fact panel opens as a bottom sheet at 64 percent of the viewport height that drags up to 92 percent. Its header stays in place while the body scrolls, and its actions (Confirm, Correct and Override, where they apply) are pinned at the bottom in equal columns, each at least 44 px tall. Back closes the sheet before it changes the route, and a route change closes the sheet. From 761 px it slides over the page from the right edge with a scrim, and from the panel breakpoint (1248 px), where the rows beside it keep about 480 px, it renders inline, sticking below the project's tabs bar and no taller than the viewport under it (OnticWeb.Components.Surfaces.sheet/1 with desk :inline and detents :medium and :large)."
- id: ontic.web.project.req.chip_states
  priority: must
  statement: "A citation chip for a [[f-...]] marker reads its source's label, such as 'bw-7q2 comments', and opens the fact panel. Inside the pilot PM conversation the chip patches the scoped reader in place. It renders dashed while the fact is unreviewed and solid once it is confirmed or corrected. For a corrected fact it reads 'Changed to <current value>'; for a retracted fact it reads 'Retracted: <label>' struck; for a replaced fact it renders struck; for a fact with a gone source it carries the source-gone mark. For a ref that no fact holds it reads 'Unknown fact' with the ref muted after it, as a quiet graphite chip behind a slashed glyph, never in the stuck tint, and opens no panel. A chip is 24 px tall and sits in its line of text with its label truncating inside the column; a caller may give it its own label and kind glyph (\"Zuri Marlow: Owns REM-4127\" under a run that wrote the fact). On the phone a ring under each chip that takes no layout space makes its hit area at least 44 px tall."
- id: ontic.web.project.req.uploads
  priority: must
  statement: "Upload on the project page accepts any file of any size. Each file is stored by Ontic.Uploads.store/4 under the project's uploads directory from Ontic.Paths, gets one uploads row holding its sha256 and byte size, and gets exactly one source of kind upload that points at the stored file. The toast says when Ontic cannot read the file (`Ontic.Sources.readable?/1`: not UTF-8 text, or a .docx), so it finds no facts in it. An upload that fails partway, as on a full disk, leaves no file, row or source and says why. While files upload, each shows its own progress."
- id: ontic.web.project.req.upload_retention
  priority: must
  statement: "After a successful nightly backup, Ontic removes regular files under project upload directories whose modification time is more than seven days old and whose filename UUID has no uploads row or whose name has no upload UUID. A row protects the file even if the filesystem normalizes its Unicode name. The sweep skips symlinks and leaves the separate attachments store untouched."
- id: ontic.web.project.req.files_allowlist
  priority: must
  statement: "GET /files/<source id> serves a file only when its real path, after resolving symlinks and '..', lies inside the uploads directory, the vault or one of the project's repos. Any other path, including one under ~/.config/ontic or a symlink in the vault that points outside it, and an unknown source id, get 404 with none of the file's bytes. Ontic.Files.realpath/1 resolves the path and Ontic.Files.allowed?/2 checks it against the roots. Every look at the path goes through Ontic.Ops.Disk, since the vault sits where macOS can hold a read: a read that stalls answers 503 with the file's name and why, never a hang (ontic.platform.stalled_read_shown), and a file macOS refuses answers 403 with its name and why, never a 404 (ontic.platform.refused_read_shown)."
- id: ontic.web.project.req.files_login_read_only
  priority: must
  statement: "/files/<source id> and /files/artifacts/<id> are served only on the browser endpoint and only to a signed-in session. A request without one redirects to sign-in and gets none of the file's bytes, and the agent endpoint on 127.0.0.1:4849 does not serve the route. Both answer only GET and HEAD, and no request to them writes a file, a source or a database row. /files/artifacts/<id> resolves only an active, non-held artifact node's validated raster image through `Ontic.Artifacts.read_image/1` with `Cache-Control: private, no-cache`, returning 404 for unknown, retired, held, non-artifact, secret, missing or invalid files."
- id: ontic.web.project.req.files_sandbox
  priority: must
  statement: "Every /files response carries a Content-Security-Policy header with the sandbox directive and frame-ancestors set to 'self'. A text file renders as escaped text, never as markup, and an HTML file renders as HTML under that sandbox. Open on an upload source whose citation carries an offset lands at that offset: the link's fragment, from Ontic.Files.href/1, names an anchor that the served page places at the cited text. A file over 16 MB downloads from disk instead of rendering."
- id: ontic.web.project.req.live_updates
  priority: must
  statement: "An open project page subscribes to its project's topic. When a change to one of the project's facts commits anywhere else (an agent's assert, a correction made from a thread or another device), the stats row, the affected rows and an open fact panel re-render in that LiveView without a reload. Relevant project changes coalesce over 200 ms. Changes to Acceptance rehearsal questions and slides refresh Handover while that tab is open. The page skips its own change notice once it has refreshed from that write. Overview keeps its loaded page depths and puts recent facts first. A live refresh can remove facts that left unreviewed Review while keeping newly arrived facts out of the shown rows until a person requests more or refreshes."
- id: ontic.web.project.req.timeline
  priority: must
  statement: "The Timeline tab lists the project's visible decisions and fact changes from Ontic.Ontology.Timeline, newest first, with a month label before the first entry of each month and at most one 'You were here' line at the owner's previous visit to the project. Every entry above the line is newer than that visit and every entry below it is older. Timeline opens with at most 40 entries, including month and visit markers. Show earlier appends the next 40 from memory. An entry for a fact opens its fact panel in place and marks every shown entry for that fact as current, without rebuilding the Timeline. A project with no entries shows an empty state, and no entry from another project appears."
- id: ontic.web.project.req.one_hop_map
  priority: must
  statement: "Under Links, the fact panel draws an SVG with the fact's item at the center and one node for each entry Ontic.Ontology.neighbors/2 returns for the fact’s item, so at most 12 nodes around the center. A folded kind draws as one node holding its count, with accessible name '<kind plural>, folded'. Every other node shows its kind glyph and a label, cut with an ellipsis in a narrow panel with the full label as its accessible name, and opens its item on click. With 12 or fewer links, every link has its own node and no fold node draws."
- id: ontic.web.project.req.no_whole_graph
  priority: must
  statement: "The one-hop map never draws a node two links from its center or more than 12 nodes around it, and the project page, the fact panel and the Timeline offer no control that grows it into a larger graph or draws the project's or the ontology's whole graph."
- id: ontic.web.project.req.threads
  priority: must
  statement: "New thread takes the PM's permission on every harness, starter Codex too, and the owner can switch it. Behind the head's #chat-lead, which opens the PM's own chat, /projects/:slug lists the project's other open threads with its PM (Ontic.Threads) under a Threads heading (#project-threads), first on Overview below the tabs, each #project-thread-<id> linking to /chat/<id> and drawn by <.thread_row> as the sidebar draws it, with its state, age and count of what waits on the owner. A settled one says Settled. The open threads linked machines have for the same project stand among them as #project-thread-<instance>--<slug>, opening the live thread there, and then every row names its machine. Ontic.Fleet.Remote.of_project/2 finds them by the project's repository (ontic.agents.project_repository), and by slug only when neither side has one, and a machine sends its repository only to a key that serves the row's domain, and never a folder's path. What waits comes first, then what is stuck, then what runs, then the newest active; a fifth quiet one with no unread reply is the last before Show N more (#project-threads-more). The rows follow the threads and fleet topics with no reload. The list never repeats a lead's chat, nor a linked thread that leads, which is back in the list when it leads no more. With archived threads it adds a tertiary 'Show N archived' that lists them under it, muted, and with no thread at all it draws nothing. A project with a lead also shows a bordered New thread (#new-thread) beside #chat-lead. One click takes the PM's login, and the list behind its arrow has every signed-in harness and profile pair, the project's own domain first (OnticWeb.ThreadLive.Thread.picker/1, read once when the page connects), drawn as the thread's harness picker draws them. Either creates the thread (Ontic.Threads.create/3 as the owner), starts no session and opens /chat/<thread id>, where the first message starts its session. A pick of a disabled profile says so and writes nothing. The page reads its threads in one statement on threads, on the connected mount only."
- id: ontic.web.project.req.linked_page
  priority: must
  statement: "A project on a linked machine stands at /instances/:instance/projects/:slug (`OnticWeb.ProjectLive.Linked`), drawn by the parts a project here has. When this machine has the project too, by the same rule as Remote.of_project/2 (its repository, or the slug and the domain when neither side has one), every link there opens its own page /projects/:slug instead, which shows the leads and threads of every machine. Only a link to the Handover, Backfill or Decisions tab stays with the project there, since each machine has its own. Otherwise the head names the machine, the kind and the domain, with Chat with the lead (#remote-open-lead, also for a lead whose thread is settled) and New thread (#remote-new-thread, one thread for one click, only while the machine is online and shares the domain). Overview lists its open threads but the lead's as #project-threads does here, and Work its workers as cards of /workers, with Stop, Start now anyway and Retry sent to that machine: first those that have not ended, then the five newest that ended, and Show N more. Lead, threads and workers come from what the machine last sent, which wins over the one read of the project (GET /peer/v1/projects/:slug) that adds the older workers. The read runs again when the machine sends something new, at most once in three seconds. A machine out of reach keeps what is known, off, and with nothing known the page shows the calm offline state with Retry. A project the machine does not have, or that the link does not serve, says so. What cannot be done from here is not drawn."
- id: ontic.web.project.req.linked_work
  priority: must
  statement: "The Work tab of a project here also has what linked machines run for it, from their last snapshots: the queued, starting, running and waiting workers as cards of /workers with Stop and Start now anyway sent to their machine, and the pull requests they watch, each with its machine's name. `Ontic.Fleet.Remote.places/2` finds the project there by the rule of Remote.of_project/2, whatever its slug. The counts cover both. A pull request of a linked machine opens on /prs. One line names the machines whose watches, routines and commitments are not listed (`OnticWeb.ShellComponents.not_listed/1`)."
- id: ontic.web.project.req.linked_board
  priority: must
  statement: "The Board tab of a project on a linked machine (`OnticWeb.ProjectLive.LinkedBoard`) lists the open tickets of the boards that machine has for the project, 50 at a time with Show more, each board with how many are open and closed. GET /peer/v1/projects/:slug names those boards, only the ones of domains the key serves or of a project it shares as a whole (ontic.access.req.shared_project), and `Ontic.Fleet.Tickets` reads their tickets (ontic.web.shell.req.linked_tickets) when the tab opens and again when the machine sends something new. A ticket opens its page here at /tickets/<machine>--<board>/<id>, and Search and filter opens the board on /tickets. A machine that does not answer keeps the tickets as they last were, with one sentence that says why. A project with no board there says so, and a machine that does not name the boards has no such tab."
- id: ontic.web.project.req.framed_board
  priority: must
  statement: "The Board tab of a project on a linked machine that hands its setup pages over opens as that machine shows it, in the frame at /instances/:instance/setup/projects/:slug/board (ontic.web.shell.req.setup_page_frame). The tab on the project's page and ?tab=tickets there lead to it. That machine serves it to a frame alone, at /projects/:slug/board (`OnticWeb.ProjectTabLive`): its boards with Link, Add, Sync, Unlink and New ticket, the workbench with its tickets, and adding a first board, and nothing else of the project, not the boards of other machines either. It follows the tickets, the boards and the project as ontic.web.project.req.board_tab does. The page around it says the project and the machine and has the project's tabs. For a project that this machine has too it has a link to the board here in their place, and the boards of ontic.web.project.req.boards_there have a link to the frame. New ticket and Start worker open the forms here with the board of that machine. A project that is not there gets one sentence and a button to Projects. A link that gets no frame, and an Ontic there without this page, get the tab of ontic.web.project.req.linked_board (?tab=tickets&copy=true)."
- id: ontic.web.project.req.framed_backfill
  priority: must
  statement: "The Backfill tab of a project on a linked machine that hands its setup pages over opens as that machine shows it, in the frame at /instances/:instance/setup/projects/:slug/backfill (ontic.web.shell.req.setup_page_frame). The tab on the project's page leads to it, and so does ?tab=backfill or ?tab=handover there once that machine said that the project has no handover, at the step that the link names. That machine serves it to a frame alone, at /projects/:slug/backfill (`OnticWeb.ProjectTabLive`): the steps of ontic.repo_backfill.tab, with the run and what other pages change by itself, and nothing else of the project. The buttons that start an import, a run or the next pass name that machine, there and on the tab of ontic.web.project.req.linked_backfill. The digest links no list of facts, as on that tab. Ask PM for sources is there when that machine has the PM. A project with a handover gets one sentence and a button to its Handover tab here. The page around it says the project and the machine and has the project's tabs, and for a project that this machine has too a link to the backfill here in their place. A link that gets no frame, and an Ontic there without this page, get the tab of ontic.web.project.req.linked_backfill (?tab=backfill&copy=true)."
- id: ontic.web.project.req.linked_project_work
  priority: must
  statement: "Beside workers and tickets, the Work and Board tabs of a project on a linked machine have what they have on that machine (`OnticWeb.ProjectLive.LinkedWork`), drawn by the same parts. Work lists the pull requests it watches for the project from its last snapshot, and Watch PR starts a watch there that wakes the PM. It lists the open commitments with Undo, Retry and Mark done, the PM's proposals, and the watches and routines, which come from ontic.web.shell.req.linked_schedules. Each board has New ticket, Sync, and Unlink when the owner linked it by hand, and above them stand Link board and Add for a board in the project's folder. GET and POST /peer/v1/operator/projects/:slug/work (`OnticWeb.LinkedProjects`) answer and act for a project of a domain the link serves. Another project reads as one that is not here, and a board of another domain is left out with no word about it. A tap is sent once, and a second one meanwhile does nothing. A machine out of reach keeps what it said last. What a machine does not show any more leaves the page. An older Ontic there is named in one sentence and the rest of the page works. A project that is only shared (ontic.access.req.shared_project), and not as a whole, shows and asks nothing of this. One shared as a whole has it, and a sentence that its watches and routines are on that machine."
- id: ontic.web.project.req.linked_facts
  priority: must
  statement: "The page of a project on a linked machine has the project's facts on Overview, below its threads, and its decisions on the Decisions tab (?tab=truth), each with a search. `OnticWeb.MemoryLive.Linked` draws them as /memory does for a linked machine (ontic.web.shell.req.linked_memory), with the same taps, and asks GET /peer/v1/operator/projects/:slug/facts, which answers one project of a domain the link serves. Show N archived lists the project's archived threads from GET /peer/v1/operator/projects/:slug/archived, each opening there. An Ontic that does not say it can answer for one project is never asked for the facts of all of them. The page names it in one sentence. A project that is only shared (ontic.access.req.shared_project), and not as a whole, shows and asks nothing of this. The page of one shared as a whole shows its facts and decisions of either domain, also over a link for one. Another project reads as one that is not here."
- id: ontic.web.project.req.linked_sources
  priority: must
  statement: "Overview of a project on a linked machine lists its sources below its facts (`OnticWeb.ProjectLive.LinkedSources`), a page at a time, read when Overview opens and not with every change there. Open shows a file, the archive or the source's own address. GET /instances/:instance/projects/:slug/files/:source_id reads the file from that machine in pieces, keeps no copy and serves it as /files/:source_id serves one of this machine, with the same headers (`Ontic.Files.page/1`). A file over 16 MB is not read, and the answer says to open it on that machine. /instances/:instance/projects/:slug/archive is the archive reader (`OnticWeb.ArchiveLive`), a page of records at a time. `OnticWeb.LinkedSources` and `OnticWeb.LinkedArchive` answer at /peer/v1/operator/projects/:slug/sources, /sources/:id and /archive for a project of a domain the link serves. A link for one domain gets no source and no file of a project of the other domain, also when this project cites it, and no file in a folder it may not read. A file crosses only when its real path lies in the folders or the uploads of its source's own project, or in the vault for a link with both domains, and never when `Ontic.Tools.Thread.secret?/1` says it can hold secrets. A source whose path, or whose name as an upload, shows that it would be refused has no Open. No path crosses the link. An older Ontic is named in one sentence, and a project that is only shared (ontic.access.req.shared_project), and not as a whole, shows and asks nothing of this."
- id: ontic.web.project.req.linked_accounts
  priority: must
  statement: "The Accounts tab of a project on a linked machine (`OnticWeb.ProjectLive.LinkedAccounts`) is the tab of ontic.web.project.req.account_linking, drawn by the same part, and links an account there to a person the tab offers or to a new one, as the owner. GET and POST /peer/v1/operator/projects/:slug/accounts (`OnticWeb.LinkedAccounts`) answer for a project of a domain the link serves. A link for one domain gets no person of the other domain. An account that also wrote in the other domain is refused with a sentence that does not say so. A tap is sent once, and a second one meanwhile does nothing. A machine out of reach keeps what it said last, an older Ontic is named in one sentence, and a project that is only shared (ontic.access.req.shared_project) has no such tab."
- id: ontic.web.project.req.linked_timeline
  priority: must
  statement: "The page of a project on a linked machine has a Timeline tab (?tab=timeline), drawn as the one of a project here (`OnticWeb.ProjectLive.Timeline`, ontic.web.project.req.timeline) with the months in this machine's time zone. GET /peer/v1/operator/projects/:slug/timeline (`OnticWeb.LinkedTimeline`) answers the newest `count` changes of a project of a domain the link serves, 40 at first and 40 more with each Show earlier, at most 400. Then a line says that the older ones are on that machine. 'You were here' stands at the newest visit to a conversation of the project, which that machine keeps also for a visit from a linked page. Over a link for one domain it holds only facts of that domain's projects about things of that domain (`Ontic.Ontology.of_domain/2`), narrowed before the page is cut so that no gap shows, names no agent, and counts only visits to conversations of that domain. An entry whose fact this machine has too opens it in Memory, and another opens as in ontic.web.project.req.linked_truth. It is asked only while the tab is open. A refusal clears it, an older Ontic is named in one sentence, and a machine that does not answer leaves what stands there. A project that is only shared, and not as a whole, has no such tab and asks nothing."
- id: ontic.web.project.req.linked_truth
  priority: must
  statement: "The Decisions tab of a project on a linked machine has the brief, the map of the direct links, Show facts and What changed? of a project here, drawn by the same parts (`OnticWeb.ProjectLive.Truth.compare/1`), at ?tab=truth&date=&view=. Without a day the decisions of today stand below them (ontic.web.project.req.linked_facts), and with one its facts or changes do. GET /peer/v1/operator/projects/:slug/truth (`OnticWeb.LinkedTruth`) answers for a project of a domain the link serves. Over a link for one domain it holds only facts of that domain's projects about things of that domain (`Ontic.Ontology.of_domain/2`), narrowed before each list is cut. A fact that this machine has too opens in Memory. One that only the other machine has opens over the tab at ?fact=<ref> in the panel of ontic.web.threads.req.linked_facts, also from the Timeline, from GET /peer/v1/operator/projects/:slug/fact, and closing it leads back to the same tab and day. Over a link for one domain a hidden fact reads as one that is not there. The tab is asked only while it is open. A refusal clears it, an older Ontic is named in one sentence, and a machine that does not answer leaves what stands there. A project that is only shared, and not as a whole, asks nothing of this."
- id: ontic.web.project.req.linked_truth_lists
  priority: must
  statement: "Decisions of a project on a linked machine has Truth Health with its four counts and the filter Current, Needs attention and History, as a project here (`OnticWeb.ProjectLive.Truth`). A count opens Overview at ?review= with the facts it counts and nothing else, and the filter lists at ?view=attention or ?view=history why a decision needs attention or what replaced it. `OnticWeb.MemoryLive.Linked` draws each list, with its search and its taps, from GET /peer/v1/operator/projects/:slug/list (`OnticWeb.LinkedMemory.answer_list/3`), a page at a time. The counts come with ontic.web.project.req.linked_truth. Over a link for one domain the counts and the lists hold only facts of that domain's projects about things of that domain (`Ontic.Ontology.of_domain/2`), narrowed before they are counted. An Ontic that does not know a list is not asked for it and is named in one sentence. A project that is only shared, and not as a whole, shows and asks nothing of this."
- id: ontic.web.project.req.linked_decide
  priority: must
  statement: "Decisions of a project on a linked machine has Add decision (`OnticWeb.ProjectLive.LinkedDecision`), with a topic and the decision, and Check impact of a changed decision, drawn as for a project here. POST /peer/v1/operator/projects/:slug/decisions adds it there as the owner, as `OnticWeb.Components.FactAuthorSheet` does, and the list says so with Undo. GET /peer/v1/operator/projects/:slug/impact answers what `Ontic.Ontology.ImpactScan` finds there. The panel of one fact has Confirm, Correct and Retract, as that machine allows them, with Undo, by the taps of ontic.web.shell.req.linked_memory. Each write is sent once, a second one meanwhile does nothing, and typed text stays until that machine took it. Over a link for one domain the check leaves out decisions, conversations and a folder that the link may not see, and does not say so. No folder of that machine is named. An Ontic that takes no decision from here has a line that says where they are, and no Add decision."
- id: ontic.web.project.req.linked_repos
  priority: must
  statement: "Below the projects of other machines /projects lists the repositories there that no project there tracks (#peer-repos, `OnticWeb.ProjectLive.ReposThere`), most recently active first, at most 15 until 'Show all N repos', and the filters of the page narrow and count them. One that this machine has too, tracked or not, is not listed twice. Each machine is asked in its own task when the page opens and on Refresh (`OnticWeb.LinkedRepos`, GET /peer/v1/operator/repos). A row opens the sheet of a repository here at /projects?repo=<id>&on=<machine>, with the machine in place of the folder and with what that machine knows about it. An answer for a sheet that is not open any more opens none. Chat with its PM, also on the row on the desktop, and Track as project make the project and its PM there and open the chat or the project's page there, and a message says why when no PM was made. A second tap meanwhile does nothing. A repository goes by a hash of its key, its key crosses only when another machine can have it too, and no path crosses. A link for one domain gets those of its domain alone, by the rules for every checkout, not one whose folder a project of the other domain has, and only facts of which all they name is of the domain. One that it may not see reads as one that is not there. An older Ontic and a machine out of reach have one line, and one that refuses takes its rows with it."
- id: ontic.web.project.req.folder_browser
  priority: must
  statement: "`Ontic.Repos.Browser` reads the folders of this machine for the owner who picks one for a project. It opens the home folder, the configured folders of repos and what lies in them. The folders that the repo catalog does not scan and those that can hold secrets (`Ontic.Tools.Thread.secret?/1`) stay closed, and a folder behind a link is none. A list gives the folder, the way down to it, the places where browsing starts and the folders in it by name, hidden ones only when asked. Each has its path, whether it is a Git repo with its branch and its remote, whether it has a ticket board and a .spec folder, its domain and whether an open project has the folder or its repo. The domain is the one of `Ontic.Repos.Domain`, and a folder that no board and no rule places has none, so the owner is asked. Among the work folders a plain folder and a repo with no remote at all are work, so a new work project can begin there, and a remote of another owner makes a repo personal. What lies in a repo with a ticket board has the board's domain. A list stops after 500 folders or 3 seconds and says that it was cut, and when files took all the time a sentence says to type the path. A new folder takes one plain name that is not hidden, and a name that is taken is refused. Git and the ticket board are set up in it on request, with the name as one argument and no shell. When one of them fails the folder stays and a sentence says so."
- id: ontic.web.project.req.linked_folders
  priority: must
  statement: "The folders of a linked machine are read and made from here (`OnticWeb.LinkedFolders`, GET and POST /peer/v1/operator/folders), with the rules and limits of ontic.web.project.req.folder_browser there. Paths cross, since the owner picks by them. A link that does not see all of that machine gets the folders known to be of its domain, and of a folder on the way to them, or one with a folder of the other domain inside, the name alone. Such a one opens, and no project can start in it. Names are compared without letter case. One of the other domain, one without a domain, one in a repo of the other domain and one where a project of the other domain works read as folders that are not there, and no new folder is made in them or outside the link's domain. A machine that only connects here is read over its open line, and a sentence says that a new folder is made there. An older Ontic is named in one sentence that says to update it."
- id: ontic.web.project.req.linked_worktrees
  priority: must
  statement: "The Worktrees tab of a project on a linked machine (`OnticWeb.ProjectLive.LinkedWorktrees`) is the tab of ontic.worktrees.project_tab, drawn by the same part, and does there what that tab does: New thread here, New worktree, Remove, End session and remove, Remove and lose its changes, and Archive thread for a setup that failed. A thread it opens is on that machine and opens at once. GET and POST /peer/v1/operator/projects/:slug/worktrees (`OnticWeb.LinkedWorktrees`) answer and act for a project of a domain the link serves, when the link may read the repo's folder. No path crosses the link: a worktree goes by an id and by its folder beside the main checkout. A worker of another domain is left out with its pull requests, and a worktree where a session of another domain runs has no Remove. A thread whose login the link may not use is not made. A tap is sent once, and a second one meanwhile does nothing. Git looks into every worktree there for one answer, so the tab asks again at most every 15 seconds when that machine sends something new, every 3 seconds while it sets up a worktree, and never while a question is out. A machine out of reach keeps what it said last, an older Ontic is named in one sentence, and a project that is only shared (ontic.access.req.shared_project) has no such tab."
- id: ontic.web.project.req.linked_edit
  priority: must
  statement: "The page of a project on a linked machine shows its description and has More actions with Edit project, Reload project, Archive project or Restore project; an archived one says Archived and has Restore in its head. Edit project (?edit=true, also from its row in the sidebar) opens `OnticWeb.Components.LinkedProjectSheet`, with the fields of the project form (`OnticWeb.ProjectLive.Fields`) but the machine its PM runs on. GET and POST /peer/v1/operator/projects/:slug/edit (`OnticWeb.LinkedProjectEdit`) answer with the form and save, archive or restore as the owner, with the owner's key alone, for a project of a domain the link serves. A save sends only the changed fields, each with what it was. When one of them changed there meanwhile, nothing is saved, the sheet names it and what was typed stays until the owner loads the new one. A refusal keeps the text too, and the page reads the project again, so one that is gone clears the page and its sheet. A close with an edit that is not saved asks first, and a new short name opens the page under it. A link for one domain reads that domain's projects, PMs and folders alone: a PM, a parent project or a folder outside it reads as none and stays as it is until another is picked, and none of them can be picked by its id. Unless it sees all of that machine (`OnticWeb.Peer.Scope.sees_all?/1`), such a link picks a working folder only when a repo or a project of its domain has it, or the folder picker gives it that domain (ontic.web.project.req.linked_folders), and no folder of the other domain lies in it (`Ontic.Projects.LinkedFolder`). A folder that is not there yet goes by its nearest parent, unless a rule or a project of the other domain has its path, and is looked at only at the save. Every other folder is refused with one sentence, which says that it can be set on the machine itself. Nor can such a link pick one that is the vault, lies in it or has it inside, whatever path names it (`Ontic.Projects.VaultFolder`), nor one that cannot be read. An older Ontic is named in one sentence, and a project that is only shared (ontic.access.req.shared_project) has Reload alone."
- id: ontic.web.project.req.linked_autonomy
  priority: must
  statement: "The Overview of a project on a linked machine has its autonomy settings, in the card of a project here (`OnticWeb.ProjectLive.AutonomyCard`): the switches for Slack, Jira and coordination, Share with work-only or personal-only machines among them, and the two allowlists. GET and POST /peer/v1/operator/projects/:slug/autonomy (`OnticWeb.LinkedAutonomy`) answer with them and save as the owner, with the owner's key alone, for a project of a domain the link serves. The page asks with the Overview. A tap sends that one setting with what it was and is saved there, one at a time. One that is something else by then saves nothing, and the card says so and shows what holds. What was typed into an allowlist stays in its field until it is saved, also when the save fails, with what the other machine has under it. Only a link that sees the whole machine (ontic.access.req.manages_machine) changes them. Over another one the card is there to read, and says so. Over a link for one domain nothing tells of the other: Cross domains without asking and Share with machines of the other domain are left out and cannot be changed by name. An older Ontic is named in one sentence, and a project that is only shared (ontic.access.req.shared_project) has no such card."
- id: ontic.web.project.req.linked_pin
  priority: must
  statement: "A project of a linked machine stands in the sidebar when it is pinned there (rail_pinned in that machine's list of leads), and a change there shows here at once, until the owner unpins it here, with the bookmark in the head of its page or Unpin from sidebar in its row's menu. The bookmark also pins one that is not pinned there, and its toast has Undo. What the owner chose here is this machine's own (`Ontic.Fleet.Pins`, a row for each) and nothing of it crosses the link. Every open page draws its sidebar again. Projects goes on listing an unpinned one. An older Ontic does not say what is pinned there, and each project it lists stands in the sidebar until unpinned here."
- id: ontic.web.project.req.linked_upload
  priority: must
  statement: "More actions on the page of a project on a linked machine has Upload files, which takes any files, as ontic.web.project.req.uploads does. The browser gives each to this machine, and `OnticWeb.ProjectLive.LinkedUploads` sends it on from the disk, one at a time, to POST /peer/v1/operator/projects/:slug/uploads, which stores it for that project as an upload there. A row says Sending to the machine meanwhile. Removing one on its way stops it, and a file that did not arrive whole is not stored. This machine keeps no copy: the file is the upload's temporary one and goes with it. The words of that machine say how it ended. A machine out of reach, one that gave no answer and an older Ontic are named with the file that was not saved. The route takes the owner's key alone and a project of a domain the link serves. A project that is only shared (ontic.access.req.shared_project) has no Upload files."
- id: ontic.web.project.req.linked_inputs
  priority: must
  statement: "What a backfill on a linked machine reads is chosen from here, by the steps of the tabs here and over the address of ontic.web.project.req.linked_backfill (`OnticWeb.LinkedInputs`). On the Backfill tab, step 1 has that machine look for the sessions of the project's repo, picks and filters them as its own tab does, imports the picked ones there and says how far the import is, which the tab reads again every 5 seconds, and what it left out and why. A session of that machine opens as a thread there. Step 2 adds and removes sources on the list there and asks the PM there for a list, when that machine has the PM. On the Handover tab the owner asks the PM for sources and adds a question Ontic missed, which that machine's PM hears of. A link for one domain gets that machine's own sessions of logins known to be of its domain alone, and always reads that sessions of other machines are listed there. It hears no count of what is left out, a repo of the other domain as one that is not there, and another project where a project holds a session already. It imports nothing that it is not shown, and adds no folder or board that is not known to be of its domain, with the same words when there is none. A link for personal projects alone does not add Slack channels, since the Slack login has no domain. No path comes back, only the last name of a folder. What was typed or picked goes once it arrived there and stays when it did not. An older Ontic sends its run without them, and the tab says that it needs an update."
- id: ontic.web.project.req.linked_backfill
  priority: must
  statement: "The run and the digest of a backfill on a linked machine are done from here (`OnticWeb.ProjectLive.LinkedBackfill`), drawn by the steps of the tabs here: as steps 4 and 5 of the Handover tab, and on a Backfill tab (?tab=backfill) for a project without a handover. The page there opens for both tabs also when this machine has the project too, and a link to either tab opens the one that the project there has. The Backfill tab of a project here names the linked machines that have the project and send their backfill, each with a link to it. The owner starts the run, which approves a waiting list of sources, starts the next pass, retries a failed part or a stopped merge, adds a board and retries, merges a proposed pair of things, people or facts, keeps a pair of things separate, gives the digest a thumbs up and takes each of these last back. The toast of an act that has an Undo says what Undo takes back. GET and POST /peer/v1/operator/projects/:slug/backfill (`OnticWeb.LinkedBackfill`) answer for a project of a domain the link serves and do what the tab there does. A step takes only a part, a digest and a proposed pair of that project's own backfill, and an Undo goes by an encrypted reference that counts for that project and a day. No path crosses: a folder and a board are their last name. A link for one domain gets a pair of facts only when their project and all they name are of that domain, and a pair of things only when it may also see every fact that names one of them, in the digest of the Handover tab too. It always reads that some merges can only be reviewed on that machine, so the line tells nothing. It reads another project for a project of the other domain that holds the slots, and adds no board of it. A step is sent once, and a second one meanwhile does nothing. While the run goes on the tab reads again every 5 seconds. A machine that refuses has its backfill leave the page, one that does not answer keeps what it said last with Retry, and an older Ontic has no such tab. What a first run would read is counted there once, when nothing ran yet."
- id: ontic.web.project.req.linked_handover
  priority: must
  statement: "The Handover tab of a project on a linked machine (`OnticWeb.ProjectLive.LinkedHandover`) does the owner's steps there: the questions, the archive from the .jsonl files in Downloads there, approving the proposed sources, and the acceptance runs. `Ontic.Fleet.Handover` reads them when the tab opens and sends one step per click to /peer/v1/operator/projects/:slug/handover (`OnticWeb.Peer.HandoverController`), which takes the operator key, refuses a domain the link does not serve, does what the tab there does, starts the backfill when nothing is missing and answers the new state. It imports only files Downloads lists there, by name, and sends no path. The questions stay out of the request log. A step that is refused or gets no answer says why, and what was typed stays. Step 6, Acceptance, is there when that machine sends its runs (`OnticWeb.ProjectLive.Acceptance.report/1`, worded there as on its own tab, without the rehearsal): a row per harness with Run, Retry or Run again, its answers with their text and what they cite, and Wrong and Right for each, which marks only an answer of that project. An answer the harness gives no text for in 4 seconds reads as still being read. While a run asks its questions the tab reads again every 10 seconds, and that read holds no button back. Step 5, Review what it added, is there when that machine sends the digest of its backfill (`OnticWeb.ProjectLive.Handover.report/1`): its counts by state and by source, at most 8 sources named, the merges it proposes and what it left out, as on that machine's own tab but as plain text. It says the digest's card on Home has the thumbs up, or that they gave it, and before the backfill is done that the digest comes later. Step 4 and the buttons of step 5 come from ontic.web.project.req.linked_backfill, and Ask PM for sources and step 7, Questions Ontic missed, from ontic.web.project.req.linked_inputs. An older Ontic keeps the backfill and its merges there, and an even older one the review and the acceptance run, and the tab says so. ?tab=handover opens this page also when this machine has the project too. GET /peer/v1/projects/:slug says whether the project has a handover, and without that word there is no such tab."
- id: ontic.web.project.req.nav
  priority: must
  statement: "OnticWeb.Nav declares /projects/:slug under Projects via #project-row-<slug>, /projects/new via #new-project, /projects/:slug/edit via #edit-project and /files/:source_id via the source's Open link, and each parent page renders that element. On every ProjectLive action and in the wizard the Projects place is lit, and with it the project that is shown, and the crumbs read 'Projects / <name>', 'Projects / <name> / Edit' and 'Projects / New project'."
- id: ontic.web.project.req.board_links
  priority: must
  statement: "`Ontic.Projects.BoardLinks.for_project/1` lists a project's listed bw boards once each: the `project_boards` rows the owner linked with no `unlinked_at` first, tagged explicit, then the board in its working folder, its repo's catalog checkouts and the boards `config :ontic, Ontic.Workers, boards:` names for its slug. A project with none of these reads no board list. `link/3` refuses a board off the list and a personal board on a work project; a personal project may link a work board. `unlink/3` stamps `unlinked_at`, since the audited table keeps every row, and a later link clears it. `unlisted_for_project/1` names the boards the repo catalog found in the project's folder or repo that the list lacks, with no disk read. The board list (`Ontic.Bw.Boards.entries/0`) decides which boards there are and their names, domains and Watch on Home, each with its load state, labels and counts from `Ontic.Bw.Store`, so an Add or a Watch on Home switch shows at once; `with_state/1` reads that state again for a refresh. A change announces on the project's topic only."
- id: ontic.web.project.req.bw_workbench
  priority: must
  statement: "`Ontic.Bw.Workbench` is the one ticket query behind /tickets, a project's Board tab and the quick drawer. `snapshot/1` reads each board once from `Ontic.Bw.Store`, computes every ticket's open blockers from that board's by-id map (a blocker no row holds counts as open) and reports loading and failed boards. `query/2` serves On this screen, Recent (1h, 4h, 24h, 7d or All, newest first), In progress, Ready to start (open, no open blocker, no deferral past today), Blocked (not closed with an open blocker, the rule /tickets reads) and All (active tickets, or a picked status), with search over id, title, snippet, labels and assignee, priority, label and board filters, priority, updated or title sorts, and each view's count under the same filters. `summary/2` counts in progress, ready, blocked, changed in 24 hours and active tickets, overall and per board, in one pass. `resolve_refs/2` keeps up to 60 refs that name real tickets, scoped boards first, in the order seen. Times parse with DateTime.from_iso8601 and a deferral's first ten characters with Date.from_iso8601 against `Ontic.Stamp.today/0`."
- id: ontic.web.project.req.account_linking
  priority: must
  statement: "The project page carries an Accounts tab (#tab-accounts, ?tab=accounts) after Worktrees that loads only when opened, so Overview reads no accounts. It lists the Slack, Jira and GitHub accounts that wrote the project's sources (`Ontic.People.accounts_for_project/2`), bots left out. Each account not linked yet (#account-<id>, under Not linked yet with its count) shows its system, its handle, how many of the project's sources it wrote by kind and when it was last seen, and a bordered Link to person menu (#link-<id>) of the standing people of the project's domain that the project owns, that a standing fact of the project names or that its accounts already link to, then Create new person, which opens a sheet anchored to the menu whose name field and Create and link make a person node in the project and link the account to it. Every link runs `Ontic.People.link_account/3` as the owner. An account seen in another domain or in both is refused inside its row (#account-refused-<id>) with the domain rule, before any person is made. Under Linked each person reads with its initials and name beside each linked account's system and id (`Ontic.People.accounts_by_node/1`). A project with no accounts reads 'No accounts yet.' with what comes next, and one whose accounts are all linked says so in one line. Account changes broadcast on the accounts topic, and an open Accounts tab reloads on one, as on a node change, within the page's 200 ms refresh. The page follows the accounts topic only while the tab is open, and a change it carries for another project reloads no other tab. With no observed accounts the tab reads \"No accounts yet.\" through `Controls.empty_state/1` (#accounts-empty), with no box."
- id: ontic.web.project.req.worktrees_there
  priority: must
  statement: "The Worktrees tab of a project here also has the worktrees that linked machines have for it (`OnticWeb.ProjectLive.WorktreesThere`), one section for each machine below this one's, under its name. A section is drawn by ontic.web.project.req.linked_worktrees and does what it does, and what the owner taps goes to its machine alone. Each machine is asked on its own, as often as that requirement says. One out of reach, on an older Ontic or late has a line that says why. A project that is only shared with this machine shows no worktrees there, and nothing says so."
- id: ontic.web.project.req.board_tab
  priority: must
  statement: "The project page carries a Board tab (#tab-tickets, ?tab=tickets) right after Overview, and its tab bar scrolls sideways behind an edge fade, with the current tab scrolled into view, when its tabs outgrow 390 px. The tab lists the project's boards (#bwt-board-<slug>) with their counts, Sync, and Unlink on the boards the owner linked; Link board (#bwt-link), a bordered menu of the other listed boards, each with its mark and domain, whose note says work projects only link work boards and names the boards it leaves out; Add <board> for each board `unlisted_for_project/1` finds, picked by index from the server's list; and `OnticWeb.BwWorkbench` over those boards, whose views strip, Recent window, filters with Clear filters (the Board filter a menu that wears each board's mark and domain), rows (#ticket-row-<board>-<id>) and inline detail panel (#ticket-panel) send their events to the component alone. The detail shows the ticket's metadata, description and comments with their ticket ids as links, its comments' authors with their marks, its Blocked by, Blocks and Subtasks rows, each with its status lamp and a chevron, that open in the same panel, Start worker and Open full ticket, and loads a closed ticket's body in start_async, dropping a reply for a ticket no longer open and keeping the loaded body through later refreshes. Overview keeps #add-board, #watch-on-home and #align-card, shows each board as its mark and name, a link to its tickets on /tickets (#project-board-<slug>), beside #project-board-summary-<slug> with its counts, and adds one Open board button (#project-board-view-tickets) to the tab. The page follows bw:tickets and redraws the counts, each board's load state and labels, and the workbench once per 200 ms burst, and a project_boards change on the project's topic reloads it."
- id: ontic.web.project.req.boards_there
  priority: must
  statement: "The Board tab of a project here also has the boards that linked machines have for it (`OnticWeb.ProjectLive.BoardsThere`), below this machine's own and drawn as ontic.web.project.req.linked_board says, each with its machine's name. A line above the own boards leads to them. Each machine that `Ontic.Fleet.Remote.places/2` finds is asked on its own when the tab opens, and again when a machine sends something new, at most once in three seconds. A machine out of reach, on an older Ontic or late has a line that says why its boards are missing, and tickets that came before stay. One that refuses the project or a board has that line too, and what came before goes. A project that is only shared with this machine shows no board there, and nothing says so."
- id: ontic.web.project.req.ask_pm_there
  priority: must
  statement: "While the PM of a project here runs on another machine in reach, Handover and Backfill ask that one (`OnticWeb.ProjectLive.AskThere`). A missed question is saved here and goes into the PM's thread there as the owner's message, once, also after a second click while it is on its way, with the machine that has the question and the archive. Ask PM for sources on Backfill asks for an answer in that thread, since a list proposed there would not reach the backfill here, and one sentence under the sources says so. Ask on a proposed list and on the digest opens its chat there. The page says which machine was asked, or why the PM did not get it, and after a late answer that it may have arrived. An imported archive cannot be searched from there, so Handover says to make this machine the host instead of offering Ask PM for sources. With that machine out of reach nothing is offered, and a missed question is saved and the page says that nobody was told."
- id: ontic.web.project.req.fact_authoring_and_autonomy
  priority: must
  statement: "Project pages (`/projects/:slug`) and `/memory` share `OnticWeb.Components.FactAuthorSheet` (`<.sheet width={:panel} detents={[:large]}>`) so the owner can author confirmed facts and decisions directly as `:owner` with an Undo toast, including from Overview (`#project-add-fact`, `#project-add-decision`) and the Decisions tab (`#truth-add-decision` in `OnticWeb.ProjectLive.Truth`). A decision without a topic and a note without a subject are kept as one plain sentence (ontic.ontology.req.remember). `OnticWeb.FactComponents.fact_panel/1` displays a quiet `#fact-session-context` provenance cue showing whether a fact is actively carried into fresh sessions, and `OnticWeb.FactComponents.qualifier_rows/1` capitalizes role values such as `Owner`. Project Overview places `#project-autonomy` prominently above the fact sections with `<.switch>` toggles and optional Slack channel ID and Jira project key allowlists wired to `Ontic.Projects.update_autonomy/2`, showing an `Autonomy active` indicator counting both external write and coordination grants."
```

```spec-scenarios
- id: ontic.web.project.scn.new_thread
  covers:
    - ontic.web.project.req.boards_there
    - ontic.web.project.req.threads
    - ontic.web.project.req.linked_page
    - ontic.web.project.req.linked_board
    - ontic.web.project.req.framed_board
    - ontic.web.project.req.framed_backfill
    - ontic.web.project.req.linked_inputs
    - ontic.web.project.req.linked_project_work
    - ontic.web.project.req.linked_facts
    - ontic.web.project.req.linked_sources
    - ontic.web.project.req.linked_accounts
    - ontic.web.project.req.linked_worktrees
    - ontic.web.project.req.linked_repos
    - ontic.web.project.req.folder_browser
    - ontic.web.project.req.linked_folders
    - ontic.web.project.req.linked_edit
    - ontic.web.project.req.linked_pin
    - ontic.web.project.req.linked_autonomy
    - ontic.web.project.req.linked_upload
    - ontic.web.project.req.linked_handover
    - ontic.web.project.req.linked_backfill
  given:
    - "Support triage with its PM and no project thread"
  when:
    - "the owner taps New thread on /projects/triage and picks Claude, then does the same and picks Codex, then archives the first"
  then:
    - "each pick opens /chat/<thread id> with no session started, the project page lists both threads apart from #chat-lead, and after the archive it lists one and offers Show 1 archived"
- id: ontic.web.project.scn.routes_render
  covers:
    - ontic.web.project.req.ask_pm_there
    - ontic.web.project.req.worktrees_there
    - ontic.web.project.req.routes
  given:
    - "a signed-in session and the project Support triage with slug triage"
  when:
    - "/projects, /projects/new and /projects/triage/edit each mount"
  then:
    - "they render the project list, step 1 of the wizard with nothing picked and the project form holding Support triage's values"
- id: ontic.web.project.scn.tab_param
  covers:
    - ontic.web.project.req.routes
  given:
    - "Support triage with handover_from triage-chief"
  when:
    - "/projects/triage mounts, then /projects/triage?tab=timeline mounts"
  then:
    - "the first renders #tab-overview with aria-selected=true and the Overview sections; the second renders #tab-timeline with aria-selected=true and the Timeline list, and #tab-overview is not selected"
- id: ontic.web.project.scn.handover_tab_rule
  covers:
    - ontic.web.project.req.handover_tab_rule
  given:
    - "Support triage with handover_from triage-chief, and Cedar UI redesign (slug cedar-ui) with no handover_from"
  when:
    - "/projects/triage mounts, then /projects/cedar-ui?tab=handover mounts"
  then:
    - "the triage page renders #tab-handover; the cedar-ui page renders no #tab-handover and shows Overview with #tab-overview selected"
- id: ontic.web.project.scn.index_rows
  covers:
    - ontic.web.project.req.index
  given:
    - "Support triage led by Triage PM, and Vendor audit (slug vendor-audit) with no lead agent"
  when:
    - "/projects mounts"
  then:
    - "#project-row-triage links to /projects/triage, #project-row-vendor-audit reads 'no lead agent yet', and #new-project links to /projects/new"
- id: ontic.web.project.scn.index_empty_and_error
  covers:
    - ontic.web.project.req.index
  given:
    - "a database with no projects, and in a second run a list query that raises"
  when:
    - "/projects mounts in each run"
  then:
    - "the first reads 'No projects yet.' with #new-project; the second shows one error line and a Retry control and no #project-row element"
- id: ontic.web.project.scn.repo_sheet_read_only
  covers:
    - ontic.web.project.req.index
  given:
    - "a local repo in the catalog that no project tracks, whose repo node holds the fact 'Deploys from main'"
  when:
    - "/projects mounts and the owner taps the repo's row, then taps Track as project or Chat with <Name> PM"
  then:
    - "the repo lists under Repos with 'no lead agent yet', /projects?repo=<key> opens the sheet with its folder, key, domain tag, board status and the fact, and no projects, agents or changes row is written"
    - "Track as project opens /projects/<slug>; Chat with <Name> PM makes the project and its PM and opens /chat/<pm-slug> with no session started, and a second Chat writes nothing"
- id: ontic.web.project.scn.repo_filters_and_cap
  covers:
    - ontic.web.project.req.index
  given:
    - "17 personal local repos and one work repo, and a folder the catalog could not finish reading"
  when:
    - "/projects mounts, the owner taps Show all, picks Work, types a filter and taps Clear filters"
  then:
    - "Repos shows 15 rows and 'Show all 18 repos', then 18; Work shows the work repo alone with Clear filters; Clear filters brings both groups back"
    - "the folder's failure shows Retry and Ask Operator, and a repo the catalog read still opens its sheet"
- id: ontic.web.project.scn.create_project
  covers:
    - ontic.web.project.req.new_project
  given:
    - "/projects/new with nothing picked"
  when:
    - "the owner picks no folder, enters Name 'Vendor audit' and Domain Work, and goes on to Create project"
  then:
    - "Continue was disabled until each step was complete; the project vendor-audit exists, written by a change attributed to the owner; the page lands on /projects/vendor-audit"
- id: ontic.web.project.scn.pick_folder
  covers:
    - ontic.web.project.req.folder_picker
  given:
    - "step 1 of /projects/new, and a folder that holds a repo and a plain folder"
  when:
    - "the owner taps Browse, opens the folder, makes a new one in it and chooses that"
  then:
    - "the folder is on disk, step 1 shows it as picked, and the name on step 2 comes from it"
- id: ontic.web.project.scn.short_name_taken
  covers:
    - ontic.web.project.req.new_project
  given:
    - "Support triage holds the short name triage"
  when:
    - "step 2 of /projects/new holds Name 'Triage again' and address triage"
  then:
    - "the step names the project that has the address, Continue stays off, and no projects row and no changes row is written"
- id: ontic.web.project.scn.edit_keeps_short_name
  covers:
    - ontic.web.project.req.project_form
  given:
    - "/projects/triage/edit for Support triage with handover_from triage-chief"
  when:
    - "the form renders, and the owner changes Short name to triage-desk and saves"
  then:
    - "Save changes was disabled until the short name changed; after the save the page is /projects/triage-desk, and the shared folder, the uploads and the archive are the ones the project had before"
- id: ontic.web.project.scn.lead_on_a_work_login
  covers:
    - ontic.web.project.req.form_domain_refusal
  given:
    - "Support triage in the work domain, led by Triage PM, which runs on Claude work"
  when:
    - "the owner picks Personal on /projects/triage/edit and saves"
  then:
    - "Support triage is personal, and Triage PM still leads it on Claude work"
- id: ontic.web.project.scn.create_with_new_pm
  covers:
    - ontic.web.project.req.inline_pm
  given:
    - "/projects/new, and a second time a host whose only profile is a work one"
  when:
    - "the owner names the project Vendor desk, picks Work or Personal, keeps the new PM, and submits Create project"
  then:
    - "the project lands with Vendor desk PM as its lead, a chat agent of the project on a profile of its domain"
    - "on the host with one work profile the Personal project's PM runs on it"
- id: ontic.web.project.scn.overview_sections
  covers:
    - ontic.web.project.req.overview_sections
  given:
    - "Support triage, led by Triage PM, linked to two person facts about Zuri Yale, one agent fact about Triage PM, decisions, tickets, artifacts and sources, and to no conversation"
  when:
    - "Overview renders at 1280 px and again at 390 px"
  then:
    - "Working now, Active decisions, People & machines, Agents, Artifacts and Sources render in that order, each row with its kind's glyph. People shows Zuri Yale once with their most recent visible role. Agents lists Triage PM with the agent glyph. No Conversations section renders and nothing scrolls sideways at 390 px"
    - "the header's only filled button reads 'Chat with Triage PM' and links to /chat/triage-pm; at 1280 px #edit-project sits beside the crumb, and at 390 px the header overflow holds Upload, Refresh and #edit-project"
- id: ontic.web.project.scn.repo_project_actions
  covers:
    - ontic.web.project.req.overview_sections
  given:
    - "a repo project with no lead and a bw board off the list, and a work repo project whose PM runs on a work profile and whose board the owner made personal"
  when:
    - "the owner taps Chat with <Name> PM, Pin to sidebar and Undo, Add board with a forged path and domain, Watch on Home, and Move project and PM to personal"
  then:
    - "the PM is made and its thread opens with no session; the rail pin flips and Undo puts it back; the catalog's folder joins the list in its classified domain, off Home, and the forged path does not; Watch on Home turns it on"
    - "the project, its nodes and its PM move to personal in one tap and the refusal leaves"
- id: ontic.web.project.scn.overview_empty
  covers:
    - ontic.web.project.req.overview_sections
  given:
    - "Vendor audit, led by Audit PM, with no facts"
  when:
    - "/projects/vendor-audit renders"
  then:
    - "it reads 'No facts yet. Upload a transcript, or ask Audit PM to add what it knows.' and renders no section"
- id: ontic.web.project.scn.slack_source_names
  covers:
    - ontic.web.project.req.source_names
  given:
    - "Support triage with a fact valid from Oct 18 citing a message in C0BJ5MW8Y3Z, titled #support-triage, from Oct 19; a fact citing two messages from one DM in D0C77KN4DR8 with no title, both from Oct 29; and a fact citing both the channel message and the DM"
  when:
    - "Overview renders, then the channel fact's panel, then the list filtered to the DM source"
  then:
    - "the channel fact's row reads '#support-triage, Oct 19', the DM fact's row reads 'Direct message, Oct 29' once, the fact citing both reads one of them and 'and 1 more', and the Sources rows read '#support-triage, Oct 19' and 'Direct message, Oct 29'"
    - "the panel shows '#support-triage' with Oct 19, and the filtered list's title reads '2 facts from a direct message, Oct 29'"
    - "no page shows C0BJ5MW8Y3Z or D0C77KN4DR8"
- id: ontic.web.project.scn.section_counts
  covers:
    - ontic.web.project.req.section_counts
  given:
    - "Support triage with two people facts, one decision fact and two Slack sources, all unreviewed"
  when:
    - "Overview renders, then ?review=unreviewed, then Confirm these 3"
  then:
    - "the People and Active decisions headings omit fact totals and Sources reads '2'"
    - "the review list's title reads '3 unreviewed facts', then 'No unreviewed facts' with nothing under it saying so again"
- id: ontic.web.project.scn.stats_counts_link
  covers:
    - ontic.web.project.req.stats_links
  given:
    - "Support triage with 5 unreviewed facts, 1 fact in an open conflict, 2 facts Triage PM changed after the owner confirmed them, no gone source, and the Slack channel source #triage-ops cited by 3 facts"
  when:
    - "Overview renders and each count's link is followed"
  then:
    - "the stats row shows 5 linking to ?review=unreviewed, 1 linking to ?review=conflict and 2 linking to ?review=changed, and no gone count"
    - "the #triage-ops row in Sources shows 3 linking to ?source=<its id>"
    - "each link lists exactly as many rows as its count"
- id: ontic.web.project.scn.review_filters_list
  covers:
    - ontic.web.project.req.review_filters
  given:
    - "Support triage with f-7k2q9mx unreviewed citing #triage-ops, f-3h8z2wd confirmed citing bw-7q2 whose source is gone, and a retired row citing #triage-ops that an earlier correction replaced"
  when:
    - "the project page mounts with ?review=unreviewed, then ?review=gone, then ?source=<the #triage-ops id>"
  then:
    - "?review=unreviewed lists f-7k2q9mx only; ?review=gone lists f-3h8z2wd only; ?source= lists f-7k2q9mx only; the retired row is in no list"
    - "tapping the f-7k2q9mx row opens its fact panel in place"
- id: ontic.web.project.scn.review_filter_empty
  covers:
    - ontic.web.project.req.review_filters
  given:
    - "Support triage where every fact is confirmed"
  when:
    - "/projects/triage?review=unreviewed mounts"
  then:
    - "it shows 'No unreviewed facts' and lists no fact row"
- id: ontic.web.project.scn.fact_panel_sources
  covers:
    - ontic.web.project.req.fact_panel
  given:
    - "f-7k2q9mx 'The Salesforce poller polls every 45 seconds', citing a Slack message in #triage-ops from Nov 20 with the excerpt 'poller runs every 45s for now', the upload teams-2026-11-18.vtt at offset 1840, and a bw-7q2 comment whose source is gone"
  when:
    - "/projects/triage?fact=f-7k2q9mx mounts"
  then:
    - "the panel shows the statement as unreviewed and three sources, each with its label, date and excerpt, none over 280 characters"
    - "the Slack and upload sources have Open, and the upload's Open links to /files/<the upload source id>; the bw-7q2 source shows the source-gone mark and no Open"
    - "a History disclosure and a Links section render, and each link opens its item"
- id: ontic.web.project.scn.confirm_one_fact
  covers:
    - ontic.web.project.req.confirm
  given:
    - "unreviewed facts f-7k2q9mx and f-3h8z2wd in Support triage, a thread answer citing [[f-7k2q9mx]], and a confirmed fact f-9p4c1nb no agent changed"
  when:
    - "the owner taps Confirm in f-7k2q9mx's panel, and opens f-9p4c1nb's panel"
  then:
    - "one changes row attributed to the owner sets f-7k2q9mx's review to confirmed, f-3h8z2wd stays unreviewed, and the chip in the thread renders solid"
    - "f-9p4c1nb's panel renders no Confirm"
- id: ontic.web.project.scn.confirm_these_n
  covers:
    - ontic.web.project.req.confirm
  given:
    - "Support triage after the backfill with 12 unreviewed facts, 5 of them from the Slack source s-slack-1, and the digest pending item already settled by a thumbs up"
  when:
    - "/projects/triage?review=unreviewed&source=s-slack-1 renders and the owner taps \"Confirm these 5\", then Undo in its toast, then opens /projects/triage?review=unreviewed"
  then:
    - "the tap committed one change attributed to the owner that set exactly those 5 facts to confirmed, and the other 7 stayed unreviewed"
    - "Undo committed one change that returned the 5 facts to unreviewed"
    - "the list without the source filter then reads \"Confirm these 12\" and the settled digest confirmed none"
- id: ontic.web.project.scn.correct_writes_history
  covers:
    - ontic.web.project.req.correct
    - ontic.web.project.req.history_names
  given:
    - "f-5m2r8tq 'Salesforce poller stakeholder: Zuri Yale', unreviewed, written by Backfill"
  when:
    - "the owner opens its panel from /projects/triage?fact=f-5m2r8tq, taps Correct, types 'Priya Shah' and taps Save correction"
  then:
    - "the panel shows Priya Shah as confirmed, the Zuri Yale row has retired_at set, and History's last entry names the owner with 'Zuri Yale' and 'Priya Shah'"
- id: ontic.web.project.scn.scenario_two_chip
  covers:
    - ontic.web.project.req.correct
    - ontic.web.project.req.chip_states
  given:
    - "a Triage PM answer about the last meeting that cites [[f-5m2r8tq]] for 'Salesforce poller stakeholder: Zuri Yale'"
  when:
    - "the owner taps the chip, taps Correct, saves 'Priya Shah', and the answer re-renders"
  then:
    - "the chip opened the fact panel; the correction is in History with their name; the chip now reads 'Changed to Priya Shah'"
- id: ontic.web.project.scn.correct_no_op
  covers:
    - ontic.web.project.req.correct
  given:
    - "f-7k2q9mx holding 45 seconds"
  when:
    - "the owner saves a correction of 45 seconds, then one of an empty value, then taps Correct and Cancel"
  then:
    - "no changes row is written and f-7k2q9mx still holds 45 seconds with its review unchanged"
- id: ontic.web.project.scn.override_restores
  covers:
    - ontic.web.project.req.override
  given:
    - "f-7k2q9mx confirmed by the owner at 60 seconds, then replaced by Triage PM with 90 seconds citing a Slack message as evidence, and f-9p4c1nb confirmed and never changed by an agent"
  when:
    - "the owner taps Override in the panel of the current 90-second fact, and opens f-9p4c1nb's panel"
  then:
    - "the current fact holds 60 seconds with review confirmed, through one changes row attributed to the owner, and History keeps the 90-second value under the name Triage PM"
    - "f-9p4c1nb's panel renders no Override"
- id: ontic.web.project.scn.undo_fact_actions
  covers:
    - ontic.web.project.req.fact_undo
  given:
    - "f-7k2q9mx unreviewed at 45 seconds and f-3h8z2wd unreviewed"
  when:
    - "the owner corrects f-7k2q9mx to 60 seconds and taps Undo on the toast, then confirms f-3h8z2wd and taps Undo on that toast"
  then:
    - "each Undo commits a changes row whose undoes_change_id names the action's change"
    - "the fact holds 45 seconds and is unreviewed again, f-3h8z2wd is unreviewed again, and each History lists the action and its undo"
- id: ontic.web.project.scn.history_actor_names
  covers:
    - ontic.web.project.req.history_names
  given:
    - "a fact asserted by Backfill on Dec 1, replaced by Triage PM on Dec 3 and corrected by the owner on Dec 4"
  when:
    - "its History disclosure opens"
  then:
    - "three entries list in time order, reading Backfill, Triage PM and the owner with their dates and what changed, and no entry shows a UUID or a session id in place of a name"
- id: ontic.web.project.scn.phone_sheet
  covers:
    - ontic.web.project.req.phone_sheet
  given:
    - "a 390 x 844 viewport on /projects/triage with the fact f-7k2q9mx, which Triage PM changed after the owner confirmed it, so Confirm, Correct and Override all apply"
  when:
    - "the owner taps its row, drags the sheet up, scrolls the body, presses Back, opens the sheet again and follows a Links item to another page; then the viewport widens to 1024 px and they open the fact again"
  then:
    - "the sheet opens about 540 px tall and drags to about 777 px; the header stays in place while the body scrolls; Confirm, Correct and Override sit pinned at the bottom in equal columns, each at least 44 px tall"
    - "Back closes the sheet and leaves the route at /projects/triage; the route change also closes it; at 1024 px the panel renders inline"
- id: ontic.web.project.scn.chip_states
  covers:
    - ontic.web.project.req.chip_states
  given:
    - "a thread answer citing [[f-7k2q9mx]] (unreviewed, source bw-7q2 comments), [[f-9p4c1nb]] (confirmed), [[f-5m2r8tq]] (corrected to Priya Shah), [[f-2w6j7kv]] (replaced), [[f-3h8z2wd]] (source gone) and [[f-zz9q4kq]], which no fact holds"
  when:
    - "the answer renders at 390 px and the owner taps each chip"
  then:
    - "the first chip reads 'bw-7q2 comments' and is dashed; f-9p4c1nb's is solid; f-5m2r8tq's reads 'Changed to Priya Shah'; f-2w6j7kv's is struck; f-3h8z2wd's carries the source-gone mark; the last reads 'Unknown fact f-zz9q4kq', quiet graphite behind a slashed glyph"
    - "every chip but the unknown one opens a fact panel, and each chip's hit area is at least 44 px tall"
- id: ontic.web.project.scn.upload_accepts
  covers:
    - ontic.web.project.req.uploads
  given:
    - "Support triage, with Ontic.Paths rooted in a tmp dir"
  when:
    - "the owner uploads teams-2026-11-18.vtt (3.2 MB) and notes.docx (400 KB) on the project page"
  then:
    - "each file shows its own progress, then lands under the uploads directory for triage as <uuid>-teams-2026-11-18.vtt and <uuid>-notes.docx"
    - "each has one uploads row whose sha256 and size match the stored bytes, and exactly one source of kind upload pointing at it"
- id: ontic.web.project.scn.upload_unreadable
  covers:
    - ontic.web.project.req.uploads
  given:
    - "Support triage, with Ontic.Paths rooted in a tmp dir"
  when:
    - "the owner picks deck.pdf (1 MB) and allhands.vtt (21 MB)"
  then:
    - "both are stored, and the toast for deck.pdf says that Ontic cannot read this kind of file"
- id: ontic.web.project.scn.upload_retention
  covers:
    - ontic.web.project.req.upload_retention
  given:
    - "an old upload with a row, an old orphan, a fresh orphan and a transcript image in the attachments store"
  when:
    - "the nightly backup succeeds"
  then:
    - "only the old orphan is removed, even if a symlink under uploads points into the attachments store"
- id: ontic.web.project.scn.files_allowlist
  covers:
    - ontic.web.project.req.files_allowlist
  given:
    - "a tmp home with the vault, the uploads directory and ~/.config/ontic, and sources pointing at vault/field-notes/triage.html, ~/.config/ontic/ops.key, vault/../../.config/ontic/ops.key, and vault/link.txt, a symlink to ~/.config/ontic/ops.key"
  when:
    - "a signed-in session GETs /files/<id> for each source, and for an id no source has"
  then:
    - "the triage.html request gets 200; the other four get 404, and no response body holds any byte of ops.key"
- id: ontic.web.project.scn.files_login_read_only
  covers:
    - ontic.web.project.req.files_login_read_only
  given:
    - "the upload source for teams-2026-11-18.vtt"
  when:
    - "a request with no session GETs /files/<its id>; a signed-in session sends POST and DELETE to it; a request with the ops bearer GETs it on 127.0.0.1:4849"
  then:
    - "the first redirects to sign-in with no file bytes; POST and DELETE are refused and the file's bytes and mtime and every table stay as they were; the agent endpoint does not serve the route"
- id: ontic.web.project.scn.files_sandbox_offset
  covers:
    - ontic.web.project.req.files_sandbox
  given:
    - "notes.txt holding '<script>alert(1)</script>', vault/field-notes/triage.html holding a script tag, and a fact citing teams-2026-11-18.vtt at offset 1840"
  when:
    - "a signed-in session opens each through /files, the vtt through the fact panel's Open link"
  then:
    - "every response carries Content-Security-Policy with sandbox; notes.txt shows '<script>alert(1)</script>' as text; triage.html renders as HTML under the sandbox"
    - "the Open link's fragment names an anchor that the served page places at the text starting at offset 1840"
- id: ontic.web.project.scn.live_update
  covers:
    - ontic.web.project.req.live_updates
  given:
    - "/projects/triage open with the stats row at 5 unreviewed and f-7k2q9mx's panel open at 45 seconds"
  when:
    - "Triage PM's session asserts a new unreviewed fact for Support triage, and the owner corrects f-7k2q9mx to 60 seconds from a chip in their phone's thread"
  then:
    - "without a reload, the open page's stats row reads 6 unreviewed, the new fact's row appears in its section, and the open panel shows 60 seconds as confirmed"
- id: ontic.web.project.scn.timeline_order
  covers:
    - ontic.web.project.req.timeline
  given:
    - "Support triage with the decision 'Poll every 60 seconds' on Dec 4 09:10, a fact change on Dec 2 14:00 and a decision on Nov 28; the owner's previous visit at Dec 3 18:40; and an Cedar UI redesign decision on Dec 4"
  when:
    - "/projects/triage?tab=timeline renders and the owner taps the Dec 2 entry"
  then:
    - "the list reads: December, the Dec 4 decision, You were here, the Dec 2 change, November, the Nov 28 decision; no Cedar UI redesign entry appears"
    - "unreviewed entries use the same dashed kind mark as the fact panel"
    - "the Dec 2 entry opens its fact panel in place"
- id: ontic.web.project.scn.timeline_earlier
  covers:
    - ontic.web.project.req.timeline
  given:
    - "A project Timeline with more than 40 entries, and a fact with several shown entries"
  when:
    - "the owner taps Show earlier and opens that fact"
  then:
    - "the next page appends to the first and every shown entry about the open fact is current"
- id: ontic.web.project.scn.timeline_empty
  covers:
    - ontic.web.project.req.timeline
  given:
    - "Vendor audit with no decisions and no fact changes"
  when:
    - "/projects/vendor-audit?tab=timeline renders"
  then:
    - "it shows the Timeline empty state and no You were here line"
- id: ontic.web.project.scn.one_hop_fold
  covers:
    - ontic.web.project.req.one_hop_map
  given:
    - "the decision 'Poll every 60 seconds' with 15 direct links: 9 tickets, 4 people and 2 artifacts"
  when:
    - "its fact panel's Links section renders"
  then:
    - "the Links heading counts all 15 links and the map shows the decision connected to 4 people, 2 artifacts and one fold node showing 9 labeled 'tickets, folded'"
- id: ontic.web.project.scn.one_hop_small
  covers:
    - ontic.web.project.req.one_hop_map
  given:
    - "one fact whose item has exactly 12 direct links and another whose item has 3, one of them the artifact 'Salesforce poller migration plan and rollback runbook for Q1'"
  when:
    - "each fact panel's Links section renders in a 360 px panel and the owner clicks the artifact node"
  then:
    - "the first draws 12 nodes and no fold node; the second draws 3; the artifact label is cut with an ellipsis while its accessible name holds the full title, and the click opens the artifact"
- id: ontic.web.project.scn.no_whole_graph
  covers:
    - ontic.web.project.req.no_whole_graph
  given:
    - "ticket bw-9k1 linked to decision D, and D linked to 20 other items"
  when:
    - "bw-9k1's fact panel draws its map, and the project page, the panel and the Timeline render"
  then:
    - "the map draws D and none of D's other links, with at most 12 nodes around bw-9k1"
    - "no element on those views expands the map or opens a view of the project's or the ontology's whole graph"
- id: ontic.web.project.scn.nav_discoverability
  covers:
    - ontic.web.project.req.nav
  given:
    - "Support triage with an upload source on f-7k2q9mx"
  when:
    - "the nav test mounts /projects, /projects/triage and /projects/triage?fact=f-7k2q9mx, then /projects/triage/edit and /projects/new"
  then:
    - "it finds #project-row-triage and #new-project on /projects, #edit-project and #tab-handover on /projects/triage, and the upload's Open link to /files/<id> in the panel"
    - "on each ProjectLive page the Projects place and Support triage are lit, and the crumbs read 'Projects / Support triage', 'Projects / Support triage / Edit' and 'Projects / New project'"
```

```spec-verification
- kind: tagged_tests
  covers:
    - ontic.web.project.req.add_local_board
    - ontic.web.project.req.board_links
    - ontic.web.project.req.machine_strip
    - ontic.web.project.req.lead_place
    - ontic.web.project.req.lead_pick
    - ontic.web.project.req.facts_line
    - ontic.web.project.req.bw_workbench
    - ontic.web.project.req.board_tab
    - ontic.web.project.req.account_linking
    - ontic.web.project.req.page_budget
    - ontic.web.project.req.fact_retract
    - ontic.web.project.req.routes
    - ontic.web.project.req.handover_tab_rule
    - ontic.web.project.req.index
    - ontic.web.project.req.new_project
    - ontic.web.project.req.folder_picker
    - ontic.web.project.req.project_form
    - ontic.web.project.req.form_domain_refusal
    - ontic.web.project.req.inline_pm
    - ontic.web.project.req.pm_machine
    - ontic.web.project.req.overview_sections
    - ontic.web.project.req.source_names
    - ontic.web.project.req.conversation_names
    - ontic.web.project.req.section_counts
    - ontic.web.project.req.stats_links
    - ontic.web.project.req.review_filters
    - ontic.web.project.req.fact_panel
    - ontic.web.project.req.confirm
    - ontic.web.project.req.correct
    - ontic.web.project.req.override
    - ontic.web.project.req.fact_undo
    - ontic.web.project.req.history_names
    - ontic.web.project.req.phone_sheet
    - ontic.web.project.req.chip_states
    - ontic.web.project.req.uploads
    - ontic.web.project.req.upload_retention
    - ontic.web.project.req.files_allowlist
    - ontic.web.project.req.files_login_read_only
    - ontic.web.project.req.files_sandbox
    - ontic.web.project.req.live_updates
    - ontic.web.project.req.timeline
    - ontic.web.project.req.one_hop_map
    - ontic.web.project.req.no_whole_graph
    - ontic.web.project.req.nav
    - ontic.web.project.req.fact_authoring_and_autonomy
```
