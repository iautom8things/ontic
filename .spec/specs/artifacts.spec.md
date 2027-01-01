# Artifacts: everything agents made, in one pane

Agents publish pages to Exoterm, claude.ai and Codex Sites, show widgets and charts in their replies, and write HTML pages and field notes to disk. Each stood only where its call ran, so finding last week's report meant scrolling a thread or remembering which service held it. Only Claude and Codex host pages themselves, and the other harnesses had no line telling them where a page for the owner goes.

ARTIFACTS1 records every publish on its artifact node with where it lives and the turn that made it, and opens them in one searchable pane from a thread, an agent or a project, with a live preview. The /artifacts page holds the ones of every session. ARTIFACTS1 also sends the harnesses that host nothing to the owner's own Exoterm service.

Out of scope: deleting or editing an Exoterm, Claude or Codex page from the pane.

```spec-meta
id: ontic.artifacts
kind: module
status: draft
summary: "Ontic.Artifacts.Capture reads what a completed tool call made (Exoterm through MCP or its CLI, a claude.ai Artifact, a Codex Site, a shown widget or chart, a written page or field note), and Ontic.Turns stores it on the artifact's one node at the turn's end. Ontic.Artifacts lists a thread's, an agent's or a project's artifacts from those nodes and from the parts older sessions showed, searches and filters them, reads every session's a page at a time for /artifacts (OnticWeb.ArtifactsLive), and reads a row's preview: an Exoterm page through Ontic.Artifacts.Exoterm, a local file through the parts' path guard, a widget from its session's storage. OnticWeb.ArtifactsDrawer is the pane: one counted button until opened, then a wide drawer or a tall phone sheet with the list beside the preview, every HTML page in PartComponents' one sandboxed frame. Ontic.Agents.HouseLines tells each harness where a page goes, and Ontic.Runtime.Launch.with_exoterm/3 mounts exoterm-artifacts for Codex, Antigravity and Grok when mcpd serves it."
surface:
  - lib/ontic/artifacts.ex
  - lib/ontic/artifacts/membership.ex
  - lib/ontic/artifacts/cache.ex
  - lib/ontic/artifacts/capture.ex
  - lib/ontic/artifacts/exoterm.ex
  - lib/ontic/artifacts/kept_inputs.ex
  - lib/ontic/artifacts/thumbs.ex
  - lib/ontic/artifacts/versions.ex
  - lib/ontic_web/live/artifacts_drawer.ex
  - lib/ontic_web/components/artifact_tiles.ex
  - lib/ontic_web/live/artifacts_live.ex
  - lib/ontic_web/components/artifact_components.ex
  - lib/ontic_web/linked_artifacts.ex
  - lib/ontic_web/peer/artifacts_controller.ex
decisions:
  - ontic.decision.artifact_facts_on_node
  - ontic.decision.one_launch_path
  - ontic.decision.pointers_not_copies
  - ontic.decision.mcpd_mount_policy
  - ontic.decision.test_tiers
```

```spec-requirements
- id: ontic.artifacts.capture
  priority: must
  statement: "`Ontic.Artifacts.Capture.from_call/3` reads the artifacts a completed call made from its events and its raw input and output, under any harness's name for the tool: an Exoterm `artifact_publish` or `artifact_update` (its JSON answer's id, title, version and URL, made absolute on Exoterm's host), `exoterm artifacts publish` or `update` in a shell (the page URLs it printed, and its file, where a relative path starts in the folder the session works in and follows each `cd` the command ran before that publish), a claude.ai `Artifact` publish or update (its URL with the share token when the output gave one), a Codex Sites `save_site_version`, `save_version_and_deploy_private` or `deploy_site_version` (its site's URL, id, title and version or sha, wherever the answer nests them), a `thread.show_part` widget or chart with its call id and part reference, an .html, .htm or vault .md file written whole by the harness's own tool (Claude's `Write`, Grok's `write`, Antigravity's `write_to_file` or `write_file`) or added by a patch (Codex's `apply_patch`, each added path of its changes) with up to 280 characters of its words, and an image `media.generate_image` made (storing content_type image for raster image extensions .png, .jpg, .jpeg, .gif and .webp, and file otherwise). A read, a list, a draft, an edit, a failed publish and a command that only names a page make none. `Ontic.Turns.artifacts/2` keeps an artifact made twice in a turn once, with the last call's facts."
- id: ontic.artifacts.linked_facts
  priority: must
  statement: "At a turn's end `Ontic.Turns` stores an artifact's facts in its node's props: provider (exoterm, claude_artifact, codex_site, widget, chart, file or field_note), content_type, path, url, external_id, title, version, summary, call_id, part_ref and source for a part, and the thread_id, session_id, turn_seq and last_published_at of the call, with the first turn beside them (ontic.artifacts.origin). One made again keeps its one node, found by its URL, its id at its host, its part or its path, and takes the new call's facts through `Ontic.Ontology.put_props/3`, a change of its own; a version the new call does not name is cleared. One a later turn made again also holds updated. So is a page or Markdown file on disk that is an artifact already when a turn only changes a part of it (`Ontic.Artifacts.Capture.changed/3`: Claude's `Edit`, a patch's update and the like): it keeps its facts and takes the turn, the time and its new first words. A plain write or a widget of a file that is already published keeps the publish as it was, and a widget's file that is published becomes the page, keeping its part reference and dropping the call it was drawn from. A page published from a relative path joins the file it came from: when no file is there from the session's folder, the one page this session wrote whose path ends as it was typed, and with none or several the page stands without a file. One file published at two URLs is two artifacts, and at any number of URLs as many: a new artifact takes its title as its name only when no standing artifact answers to it by name or alias, else the title with its part reference or its id at its host, so no publish ever lands on another artifact's node."
- id: ontic.artifacts.scratch
  priority: must
  statement: "An HTML page an agent only writes to disk is no artifact when it lies in a temporary folder (/tmp, /var/folders and the like), in a folder named for scratch or temporary work, or among a repository's test fixtures or build output (`Ontic.Artifacts.Versions.scratch?/1`). `Ontic.Turns` links no such page at the turn's end. It is an artifact once an agent publishes it, shows it with `thread.show_part`, relates it to something with `ontology.link_artifact`, or links to it, or to a place in it, in a Markdown link of its answer, also in a later turn than the one that wrote it, which stores `linked` on its node. A path that only stands in the answer's text links nothing. A page anywhere else on disk stays an artifact, published or not. A scratch page stored before this rule keeps its node, and every list, search and count leaves it out."
- id: ontic.artifacts.versions
  priority: must
  statement: "Every list and count shows one artifact once, at its newest version. `Ontic.Artifacts.Versions.fold/1` tells versions as they are read and changes no node. What the reader may not see is left out before anything is joined, so it never stands for what shows, joins two artifacts or is counted. A page reads only the facts that tell versions apart of the whole library, and whole rows for itself alone. One artifact asked by its id is told apart in its own conversation, and its picture reads no other artifact. Versions are always of one domain and one conversation (a thread, an agent's own chat over all of its sessions, or a worker). A later artifact is the next version of the last one before it whose title it repeats with a mark of revision in brackets, as (corrected), (totals corrected), (final) or (v2), or whose file name in the same folder it repeats with such a mark, as plan-v2.html beside plan.html. Artifacts with the same title and no such mark stay apart. A page shown twice with the same bytes folds away and counts as no version, and so does the file a published page names as its own. A page Exoterm's command line published before its path was kept has the file's name for a title, no path and no version. The one file of the conversation with that name, written before it, is its own. No other page without a path claims a file. Two charts drawn from one data file are two charts. A plain file never stands for a published page. A row of an artifact with more than one version holds a row for each as `versions`, the newest first. Its tile and its row in the pane say how many, and its preview names each by its time, the first as Newest, and opens it. `get/2` and the address of an older version still open it, with the others beside it. A linked machine sends the versions with their row."
- id: ontic.artifacts.scopes
  priority: must
  statement: "`Ontic.Artifacts.list/1` answers a scope's artifacts newest first: a thread's are those made in its own sessions' conversations, an agent's those made in any session it ever ran or credited to it, and a project's those that belong to it or were made in its sessions. `count/1` counts the same rows. Each row carries its thread's page and name, and `turn_path/1` opens its turn at `/chat/<thread>?turn=<n>&session=<id>`. A file or URL keeps separate nodes in each domain. Only matching domains contribute to membership, and what a session on any login made in a personal project is personal. Over a link, a thread's rows leave out what it made in a project of a domain the link does not serve, the widgets of `past_parts/2` too. Publishing sessions and migrated credits determine membership independently of graph links. Drafts never appear."
- id: ontic.artifacts.backfill
  priority: must
  statement: "Work from before this stage lists too. A node that holds a path or a URL alone reads its provider from where it lives and its session and turn from its migrated publishing session. A migration stored the provider, content type and publish time (the time it was added) such a node lacked, in one ledgered change that keeps every fact a node held, and `Ontic.Ontology.create_node/2` stores the three on each new artifact node (`Ontic.Artifacts.stored/1`), so `library/1` can filter and sort by them in the database. A hold's receipt gets none. `past_parts/2` reads the widgets and charts the scope's 16 newest sessions showed from the harness's own storage, at most 4 seconds each, leaving out drafts and any part a node already holds."
- id: ontic.artifacts.origin
  priority: must
  statement: "An artifact node a turn makes keeps that session and turn as created_session_id and created_turn_seq, and no later turn changes them, while session_id and turn_seq name the turn that made it last. A row carries the first turn as `origin` once a later one made the artifact again. A node from before the two were kept has no origin, and none is worked out for it."
- id: ontic.artifacts.library
  priority: must
  statement: "`Ontic.Artifacts.library/1` answers a page (48 rows) of the standing artifacts of every session, newest first by publish time and then by name, with a cursor for the next page and, on the first page, the count of all the filters keep. The filters and the order run in the database, over the partial index nodes_active_artifacts_published_idx, and no harness storage is read. A focus on a domain keeps nodes of that domain whose project, when they have one, is of it too; a focus on a space keeps its projects' and its domain's rows of no project. Every word of `q`, up to 12, is in the name, title, URL, path, summary or project, or in the title, ticket or agent of a thread that made it, in any letter case (ASCII letters alone on SQLite), and % and _ are plain characters. `kind` is page, widget, chart, image, note or site, `source` is exoterm, claude, codex, widgets or disk, and `project` and `agent` are a slug or an id read as the project and agent scopes. An unknown kind or source filters nothing, and an unknown project or agent shows nothing, nor does an agent the focus hides. `library_makers/1` lists the projects and agents of the focus with an artifact it shows. Under a focus a row, its search and its first turn name a thread only when the session (on any login in a personal project), its project, its thread's project and its agent are all of the focus now, so nothing that moved to the other domain is named. An agent of no project goes by its login's domain, where a login with no mark is work, and Ontic's own agents belong to every focus. `get/2` reads one standing artifact by its key: one the focus hides reads whole, and one it shows follows the same rule. A name that is a URL shows without its query and fragment, which may hold a share token, and a new node is named without them; the link itself opens whole. Put away artifacts and hold receipts never appear."
- id: ontic.artifacts.library_page
  priority: must
  statement: "/artifacts (`OnticWeb.ArtifactsLive`, the place :artifacts, chord g f, fourth in the dock and second in More) shows `library/1` under the shell's focus. The first paint reads nothing. Search, kind, source, project, agent, the view and the open item live in the address, and Clear filters clears every filter at once. The address may also name a shown part by the reference its agent got (`p-...`): it opens the part's row, here and over a link, and says that it is listed once the turn has ended while it is not. Rows stand under Today, Yesterday and Earlier, with Show more for the next page, and a committed change to a node reads the loaded rows again, once per burst of 500 ms, with no polling. The desk shows a grid of tiles or a list, and the phone always flat rows. A tile says its kind, up to four lines of its summary, else the first words of its page or note, else its host or its name, and below them its host or short path, never a link's query. Its picture covers them once there is one (ontic.artifacts.thumbs), and no tile is empty. A tile says when it was made as people do (`Ontic.Stamp.ago/2`), kept true once a minute while the page is open, with the exact time on hover, for screen readers and in its menu, which a long press opens on the phone. It names the agent by the name its thread has in the sidebar, with its mark, adds updated once a later turn made it again, and leads to the turn without naming it. A tile opens the artifact in a drawer over the page (a 92 percent sheet on the phone) without moving the page, and Back or Close closes it. Back or Forward from another page lands on the row that was at the top of the view, with as many rows loaded as before, whichever machine made them, unless they scroll or type first. A new visit starts at the top. The preview is the pane's (`OnticWeb.ArtifactComponents.preview/1`), led by Go to turn, with the first turn beside the last when they differ. An item opens from its address whatever the focus or the filters hide, one that is gone says so, and a change of focus clears the rows, the menu and the open item at once, so a read that then fails leaves nothing of the other domain. An open artifact that is made again goes on to its new version by itself, here and in the pane (`Ontic.Artifacts.newer/2`): the old one stands until the new one is read, the scroll stays and the marks of the old one go. An older version somebody chose stays. A page or widget in a frame in which somebody typed stays as it is, under a New version button. A right click offers Open preview, Open in the browser, Go to its turn and Copy. At the end of the list a line says that some older widgets show only in their own thread."
- id: ontic.artifacts.thumbs
  priority: must
  statement: "`Ontic.Artifacts.Thumbs` makes the small pictures the tiles of /artifacts and of a thread's Artifacts tab show (`OnticWeb.ArtifactTiles`): of an Exoterm HTML page, a local HTML page (also one beside a Claude or Codex page), a widget, a chart, a note (a local or an Exoterm Markdown page), and a local raster image over 300 KB, drawn smaller at its own shape within 960 by 600. A smaller image shows itself from `/files/artifacts/:id`, and a link and a site stay words. A chart and a note are drawn as a page of Ontic's own look (`OnticWeb.ArtifactPicture`). Pictures are drawn before someone looks: a round one minute after the start and every hour takes the 400 newest artifacts, and one 20 seconds after a change to a node, at most every two minutes, the 48 newest, and draws those without a picture, the newest first, in the theme the owner looked in last. A round adds nothing once the pictures take three quarters of their room. What someone looks at goes before a round: the page's hook names the tiles on screen and the theme the page wears, `find/4` answers the ready ones and queues the others, the last asked for first and at most 200, and a finished one reaches every open page as a message. `Ontic.Parts.Snap.capture/2` draws each in one pass at a fixed height, in the frame, policy and dead proxy of every capture, in the one place of `Ontic.Artifacts.ThumbTasks`, so it never takes one of the two slots agents and Snap and draw use. The load (`Ontic.Ops.HostLoad`, its one-minute load by cores) decides when: a round waits at 1 or more, and what is on a screen only at 3 or more, so a machine that is never calm still draws what the owner looks at. The queue goes on once the load falls. A picture that fails, or a machine with no browser, leaves the tile in words with no spinner and no error. It is not tried again for 10 minutes when someone looks, and a round tries it twice before it leaves it alone for a day. The files lie in `artifact-thumbs/<domain>` under `Ontic.Paths.cache_dir/0`, at most 256 MB with the least recently used deleted first. A name holds the node, the theme and a digest of the domain and the publish time with the page's version, the widget's call, source and look, or the file's time and size, so a change or a move to the other domain draws a new one at a new address. A queued picture is drawn from the artifact as it is by then, into the folder of its domain by then, and one whose artifact moved, changed or was put away while it was drawn is dropped. The page shows a picture only on a row whose `stamp/1` (the artifact, its domain and its publish) it was made for, so a late answer shows nothing. `GET /files/artifacts/:id/thumb?theme=&v=` serves one behind the login with the headers of `/files/artifacts/:id` and `Cache-Control: private, max-age=86400`, only for an active, non-held artifact node and only from the folder of the domain the node is in now; anything else is a 404. No peer or agent route serves one."
- id: ontic.artifacts.linked_library
  priority: must
  statement: "/artifacts shows what agents on linked machines made beside its own rows (`OnticWeb.LinkedArtifacts`). The rows of this machine show without waiting. Each linked machine is asked for its own page at the same moment with a 2.5 second limit, so a slow one holds up no other, and nothing polls. When something agents made there changes, that machine says so on its event stream, once per burst of 500 ms and with no word on what (`event: artifacts`), and a page that shows its rows reads the first page again. It does so too when the stream opens again. Older rows that are loaded stay, an open artifact goes on to its new version as one of this machine does, and a read that fails changes nothing. A linked row carries its machine's name, opens its preview here and its thread there at the turn that made it (ontic.web.threads.req.linked_turn), with the mark of its agent when that machine sends it. A row of an older Ontic names no turn and opens its thread. All rows stand in one list by time. A machine with more to read has said nothing yet about the time before its last row, so older rows of the others wait until Show more has asked it. Machine (`?machine=`) keeps one machine's rows, the other filters go to each machine, and the count in the head is this machine's alone and names the machines whose rows stand beside them. A focus on a domain asks only the machines whose link has it, for that domain alone, and those that opened a whole project of it to this machine, and a space asks none. A machine out of reach, a late one, one this machine cannot connect to and one whose Ontic is too old (ontic.access.req.peer_protocol_version) each say so in one line, #library-linked-<name>. GET /peer/v1/artifacts (q, kind, source, project, agent, domain, limit up to 48, cursor), /peer/v1/artifacts/:key /peer/v1/artifacts/:key/image and /peer/v1/artifacts/:key/thumb (theme) answer the operator key alone, and all four read through one rule. For a link with one domain that rule is `OnticWeb.Peer.Scope.artifacts/2`: the artifact's project and every session, project or agent that made it are of that domain, whatever login they ran on. One made in both domains, one of Ontic's own agents and one whose maker nothing tells are left out. A link that gets all of the projects the owner opened to it (`full`, ontic.access.req.shared_project) sees what those made too, each row marked `shared`, when the other machine asks with `shared=1`: every maker is then of the link's domain or of an opened project, so what a closed project made too is left out. At the other levels it sees nothing of them. A page is filled up past what it leaves out, sends no count, and its cursor names only a row it sent. A search or a filter by something of the other domain answers as one that finds nothing, and the key of a hidden artifact answers the same 404 as an unknown one. A link with both domains reads all, and a machine with none known reads nothing. A row crosses with its name, time, provider, content type, link, path, summary and domain and, when that domain may name it, its thread and the turn that made it. The machine that has the file reads and checks it as for a preview of its own. It also draws the picture of a tile (ontic.artifacts.thumbs), and a small image goes as it is. An image itself comes and is kept as one of a linked thread does (ontic.web.threads.req.linked_artifacts). A picture that is not drawn yet answers 404 and is queued. Its tile stays in words and asks again after 5, 15, 45 and 120 seconds, each time only once it is on screen, and shows the picture when one of them brings it. When that machine is back or made something, a tile that gave up asks once more. Each try adds `r`, 1 and up, to the address, since WebKit gives back the failure it has for an address it knows. This machine sends the other one the theme alone, never `r`, and a page update neither starts the tries again nor loads a picture a second time. After the last it stays in words until the page is opened again, and a tile of this machine never asks again."
- id: ontic.artifacts.search
  priority: must
  statement: "`Ontic.Artifacts.filter/3` keeps the rows where every word of the query is in the title, URL, path, summary, kind or thread name, in any letter case, within one provider filter: All, Exoterm, Claude, Codex sites, Widgets (widgets and charts) or Files (pages and field notes on disk)."
- id: ontic.artifacts.exoterm_preview
  priority: must
  statement: "`Ontic.Artifacts.Exoterm.read/2` reads a page's source, type and version from Exoterm's API with the harness token, else through mcpd's `artifact_read` where mcpd serves `exoterm-artifacts`, with a 10 second limit, and only reads. An answer is kept in memory for two minutes, by the page's version or, when a publish named none, by its time, so a page published again is read again; an error never is. A refused token, a missing page, no answer, a page too large and a machine with neither way each read as words with what to do, and no error names the token. An id that is not letters, digits and dashes sends no request."
- id: ontic.artifacts.file_preview
  priority: must
  statement: "A local page or Markdown file previews from its own text through `Ontic.Parts.Source.read/3` with bounded reads, so a path that can hold credentials is refused as given and through a link, and at most 2 MB is read. A local raster image (.png, .jpg, .jpeg, .gif or .webp) reads through `Ontic.Parts.Source.read/3` up to 8 MB (`Ontic.Attachments.max_bytes/0`), validates its magic bytes, dimensions and complete container framing through `Ontic.Attachments.inspect_image/1` and format checks against its extension (refusing SVG, truncated, corrupt, mismatched and oversized files), and previews through the authenticated read-only `GET /files/artifacts/:id` route keyed strictly by the active, non-held artifact node id with a `?v=` content digest, `Content-Security-Policy: sandbox; frame-ancestors 'self'`, `X-Content-Type-Options: nosniff` and `Cache-Control: private, no-cache`; raw .svg files never render inline and fall back to facts alone with no local-file notice. A missing file says so. A Claude or Codex page whose file still lies beside it shows that file and says the published page may differ; when the file is gone or has no preview it shows its facts alone, with no failure."
- id: ontic.artifacts.part_preview
  priority: must
  statement: "A row whose provider is widget or chart previews from its call's input, read from the live session or from the harness's own storage, and its file source through the same check the thread uses. When the program no longer keeps the call's input, the one Ontic kept (ontic.artifacts.kept_inputs) takes its place. With or without it, a widget drawn from a file previews from that file through `Ontic.Parts.Source.read/3`, as usual while its SHA-256 is the one the reply recorded and with the mark that the file changed since when it is another. Without a kept input it wears Ontic's look when the file uses the look's variables. A file that is gone is named by its path, and a part with neither says that the program no longer keeps what it was drawn from. A widget whose file was published since previews as the published page, whatever session published it."
- id: ontic.artifacts.kept_inputs
  priority: must
  statement: "At a turn's end `Ontic.Artifacts.KeptInputs` keeps the input of each widget and chart the turn showed, as one JSON file below `Ontic.Paths.part_inputs_dir/1` of its session that the owner alone can read. It is written in a task, so no turn waits for the scan for secrets. An input that the live session cut is read whole from the program's own storage first. One over 512 KB, one that may hold a secret and one the scan gave no answer for are not kept, and the log says why without the text."
- id: ontic.artifacts.page_frame
  priority: must
  statement: "Every HTML page the pane shows, from Exoterm or from disk, runs in the widget's frame (`OnticWeb.PartComponents.page/3`): an iframe with sandbox allow-scripts alone over `Ontic.Parts.Html.document/2`, whose policy comes first and loads nothing from the network, with Light and Dark, Desktop and Phone, and Expand. The preview uses the artifact node’s domain or the historical session’s domain, with the same exemption for projectless own agents as the thread. Switching or clearing a preview revokes its registration without affecting the thread. Claude and Codex pages are never framed."
- id: ontic.artifacts.button
  priority: must
  statement: "Closed, the pane is one button with a quiet count when something was made, read off the page and again when a turn makes something, and it holds no row. It sits in a thread's header on the desk and in Session info as Open Artifacts on the phone."
- id: ontic.artifacts.project_there
  priority: must
  statement: "The pane of a project here also lists what linked machines hold of it (`OnticWeb.LinkedArtifacts.of_project/2`), among this machine's rows by time, each with its machine's name. This machine's rows come first onto the page and each other machine's once it answers. It is asked for the project by the slug it has there and for the project's domain alone, so what the link may not see is not there and nothing says so. Search, the provider filter, the preview, Copy and the link to the turn work on both, and the count on the button is of all of them. Until the pane opens a linked machine is asked for its first page only, and the count ends in a plus when more follow there. A machine out of reach, on an older Ontic or late has a line that says why its artifacts are missing."
- id: ontic.artifacts.drawer
  priority: must
  statement: "Open on an agent's or a project's page, `OnticWeb.ArtifactsDrawer` is a wide sheet from the right on the desk, the list beside the preview, and a 92 percent sheet on the phone, where a picked row takes the list's place under a head that goes back to Artifacts and closes the pane. In a thread it is the tab Artifacts (ontic.web.threads.req.panel_artifacts). It searches as they type and filters by provider, with toggles that wrap onto more rows when narrow. A set search carries its own clear control and Clear filters shows while a search or a provider is set. A pick the search or a filter hides clears its pick and preview. A row shows its title, its provider's mark and word, its time as /artifacts says it, its turn as a link, which outside This thread reads as the agent, Copy and Open in the browser, which a tile in a thread leaves to its menu and to the open artifact, and opens its own right-click menu. When a title is a file path, the row shows the filename first and its folder beneath it. Search, the tooltip and screen readers keep the full path. A picked HTML page or widget runs in the frame, Markdown reads as prose, a raster image loads asynchronously from `/files/artifacts/:id` inside a bordered well with its dimensions (with browser decode failures turning into `<.failure>` with Retry and Ask Operator, and no raw image bytes held in LiveView assigns), and a Claude or Codex page shows its facts with Open and Copy. The facts say its kind, when it was made, or updated once a later turn or version made it again, and the turn it came from, and never a version number. Claude and Codex sites wear their harness's mark and color in the filter, the rows and the facts. A read that fails draws `<.failure>` with Retry and Ask Operator, and an empty list `<.empty_state>`. A move to another thread closes it. On thread, project and agent pages the shell hosts the sheet and scrim outside the scrolling main column so they cover the rail."
- id: ontic.artifacts.entries
  priority: must
  statement: "An agent's page and a project's page carry an Artifacts button that opens the pane on all of theirs. Cmd K lists Open Artifacts on a thread, on one of a linked machine that sends its artifacts, on an agent's page and on a project's page, and on no other. An agent's menu on /agents and a thread opened with `?artifacts=1` land with the pane open."
- id: ontic.artifacts.house_lines
  priority: must
  statement: "`Ontic.Agents.HouseLines.text/2` with a `harness:` says where a page, report, dashboard or mockup for the owner goes, and that Ontic collects it in the Artifacts pane by itself: Antigravity and Grok publish it to their Exoterm service, Codex does too for one HTML or Markdown page and uses Codex Sites only for a whole app, and Claude uses its own Artifact tool, or Exoterm when they ask for it. With `exoterm?: true` the line names `mcp__exoterm_artifacts__artifact_publish` before the CLI. A launch passes the harness unless the definition's built-in tools are off or the session is an eval or an extractor."
- id: ontic.artifacts.exoterm_mount
  priority: must
  statement: "`Ontic.Runtime.Launch.with_exoterm/3` skips automatic mounts under native harness policy, including starter Codex with a named profile. Otherwise it adds `exoterm-artifacts` to the mounts a Codex, Antigravity or Grok session launches with when the last look at this machine shows mcpd serving it to the profile Ontic signs for the session (`Ontic.Mcpd.Keys.profile_header/2`), so the session's credentials, gate and MCP check all count it. It never changes the stored definition, adds nothing on a machine without the mount or with mcpd off, nothing twice, and nothing to Claude, to a definition with its built-in tools off, or to an eval or an extractor."
```

```spec-scenarios
- id: ontic.artifacts.scenario.published_again
  covers:
    - ontic.artifacts.linked_facts
  given:
    - "a turn that writes report.html, a later turn that publishes it to Exoterm as Poller report at version 1"
  when:
    - "a third turn updates the page to version 2 with a new title, and a fourth writes report.html again"
  then:
    - "one artifact node exists, with the file's path and the page's URL, the new title, version 2 and the third turn as its turn"
- id: ontic.artifacts.scenario.test_copies
  covers:
    - ontic.artifacts.scratch
    - ontic.artifacts.versions
  given:
    - "a worker wrote report.html in its repository and copies of it as light.html, dark.html and m.html in /tmp/shot to look at them"
    - "an agent showed The review as a widget, then The review (corrected)"
  when:
    - "the owner opens /artifacts, then the older version from the preview"
  then:
    - "one tile stands for the report and one for the review, which says 2 versions, and the older one opens beside the newest"
- id: ontic.artifacts.scenario.every_session
  covers:
    - ontic.artifacts.scopes
    - ontic.artifacts.drawer
    - ontic.artifacts.project_there
  given:
    - "the Triage PM published a page in each of two threads of Support triage, and the chief of staff one in the same project"
  when:
    - "the owner opens Artifacts in the first thread, then picks All for Triage PM, then Project"
  then:
    - "they see one page, then both of the PM's, each with a link to its turn, then all three"
- id: ontic.artifacts.scenario.work_link
  covers:
    - ontic.artifacts.linked_library
  given:
    - "a link for work alone, a work project and a personal project whose sessions all ran on the work login, each with an artifact, and one made in both"
  when:
    - "the other machine lists the artifacts, searches for the personal project's name and asks for the personal artifact by its key"
  then:
    - "the list holds the work project's artifact alone and no count, the search answers as one for a word nobody wrote, and the key answers the 404 of an unknown one"
- id: ontic.artifacts.scenario.image_preview
  covers:
    - ontic.artifacts.file_preview
    - ontic.artifacts.drawer
  given:
    - "an agent generated or linked a local PNG image in a thread, alongside an SVG file and a truncated PNG"
  when:
    - "the owner opens Artifacts and picks the PNG, then picks the SVG and the truncated PNG"
  then:
    - "the PNG renders inline from the authenticated `/files/artifacts/:id` route with its dimensions and no elsewhere fallback, the SVG stays unrendered and shows its facts alone, and the truncated PNG shows a failure with Retry and Ask Operator"
```

```spec-verification
- kind: tagged_tests
  covers:
    - ontic.artifacts.capture
    - ontic.artifacts.linked_facts
    - ontic.artifacts.scratch
    - ontic.artifacts.versions
    - ontic.artifacts.scopes
    - ontic.artifacts.backfill
    - ontic.artifacts.origin
    - ontic.artifacts.library
    - ontic.artifacts.library_page
    - ontic.artifacts.thumbs
    - ontic.artifacts.search
    - ontic.artifacts.exoterm_preview
    - ontic.artifacts.file_preview
    - ontic.artifacts.part_preview
    - ontic.artifacts.kept_inputs
    - ontic.artifacts.page_frame
    - ontic.artifacts.button
    - ontic.artifacts.drawer
    - ontic.artifacts.entries
    - ontic.artifacts.house_lines
    - ontic.artifacts.exoterm_mount
```
