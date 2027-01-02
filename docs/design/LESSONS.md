# Ontic style lessons

History, not required reading. docs/design/STYLE.md holds the rules to follow. A few rules about one screen stand only here, so search this file by component before you change one.

## Lessons log

Each entry records one nit from the owner: the date, what went wrong, the rule, the component and the check that now prevent it. Every future nit from the owner adds an entry in the same shape, in the PR that fixes it. test/lint/style_lessons_test.exs fails when an entry lacks a part or names a check file that does not exist.

### 2026-12-06. The harness dropdown is a native select of plain words
- What went wrong: next to Definition, the thread header's harness picker was a `<select>`. Nothing but the words told Claude from Codex.
- Rule: a picker of things that have a mark shows the mark in the control and in every option (Identity marks, Placement).
- Component: `harness_picker/1` in ThreadComponents, which B4 generalizes into `<.picker>`.
- Check: the thread header test in test/ontic_web/live/thread_live_test.exs asserts every option draws its harness mark; the native_select rule of the controls lint (test/lint/controls_lint_test.exs) turns on in B4, when the last selects of marked things are gone.

### 2026-12-06. Harness and profile names need color or a mark
- What went wrong: harness and profile showed as gray words, so you read the whole label to tell them apart.
- Rule: render a harness, profile, domain or agent only through its mark component, and give each harness its own color token.
- Component: `<.harness_mark>`, `<.harness_name>`, `<.runs_on>`, `<.profile_tag>` and `<.domain_tag>` in Marks, on the harness-* and domain-* tokens.
- Check: test/ontic_web/components/marks_test.exs gives each harness its own mark and color and draws runs_on, the profile tag and the domain tag in their tints; test/ontic/look/contrast_pairs_test.exs holds the harness colors and domain tints at 4.5:1 and the harness colors apart from the kind tints and agent hues; the harness_label rule of the controls lint (test/lint/controls_lint_test.exs) is on.

### 2026-12-06. Session info opens out of view and the chat shifts
- What went wrong: the header's i button rendered Session info in page flow at the top of the thread. At the bottom of a long thread nothing seemed to happen, and the chat moved.
- Rule: what opens appears where the user is and never shifts content (Placement).
- Component: `overlay/1` in ThreadComponents, which B5 promoted to `<.anchored_panel>` and B7 to `<.sheet>` in Surfaces.
- Check: test/ontic_web/live/thread_live_test.exs asserts Session info opens over the thread, outside its body; scripts/phone_check.sh gains the in-view and no-shift probes in B5.

### 2026-12-06. A failure shows its message and nothing to find the cause
- What went wrong: the Backfill row read "The backfill did not start. The archive could not be read ..." with Retry alone. Finding why took an agent outside Ontic reading code and logs by hand.
- Rule: every failure state offers Diagnose, which lands the owner in the Diagnose agent's thread with the agent already working (State).
- Component: `<.failure>` and `<.diagnose>` in Controls, taken on every page by OnticWeb.Live.Diagnose; the seeded Diagnose agent reads the logs through `logs.*`.
- Check: test/ontic_web/components/failure_test.exs renders the message, Retry and Diagnose; test/ontic_web/live/diagnose_test.exs taps Diagnose on a failed backfill start and finds the brief in the agent's thread, once.

### 2026-12-06. Tool switches cannot be told on from off in dark mode
- What went wrong: on /agents/:slug at night the off track was invisible (ink mixed with transparent at mix-track), and the on track was dark brown with a dark knob.
- Rule: every state reads at a glance in both themes; non-text pairs keep 3:1 (Tokens and the look, State).
- Component: `<.switch>` in Controls, on switch-on, switch-edge and knob.
- Check: test/ontic/look/contrast_pairs_test.exs holds the switch's track, outline and knob at 3:1 on the seed; Ontic.Look warns when a change breaks one (test/ontic/look/look_test.exs); the role_switch rule of the controls lint (test/lint/controls_lint_test.exs) is on.

### 2026-12-06. What floats lands on what they are using
- What went wrong: the Approved and Undo toast sat at a fixed bottom offset over the desk's composer for up to 30 seconds; the "2 calls wait on you" pill was turn-wash, see-through at night, so thread text read through it; the mid-turn switch confirm and a followed ?item= opened above the thread, out of view; a call's detail took a grid column and moved the thread left under the line they clicked; the fact panel left the rows a sliver between 761 and 1100 px; banners covered the sticky header; the Look nav hid History off-screen at 390 px.
- Rule: what opens lands where they are, never moves what they read, and anything that floats is opaque; toasts sit above the page's dock (Placement; Tokens and the look).
- Component: `<.toasts dock>`, `<.toast>`, `<.ask_pill>`, `<.sheet>` (B5's anchored and side panels), `<.refusal>` and `<.reveal>` in Surfaces, and Layouts.app's top stack.
- Check: test/ontic_web/components/surfaces_test.exs renders each surface's states; test/ontic_web/live/thread_live_test.exs finds the thread's toasts on the top layer outside #composer-dock, placed above it and the ask pill, agent_live_test.exs finds /agents/new's save bar marked as its dock, ?item= on the Reveal hook and the thread's columns unchanged when a call opens; the alpha_fill_floating, toast_undo_copy and toasts_fixed_bottom rules of the controls lint (test/lint/controls_lint_test.exs) are on; scripts/phone_check.sh probes overlap, in-view, a toast tap over Session info, no-shift and phone tap targets.

### 2026-12-07. Selection reads as hover
- What went wrong: the rail's current row was canvas on shelf with a faint ring, and a place lit the same as its child; the lit theme segment was raised on a 6% ink track, about 1.03:1 at night; the tab bar changed only ink against graphite; the call open in the drawer took the well a hovered row takes, with no aria-current, and the selected fact row a faint ring. The B5 design review carried it as "selection reads as hover".
- Rule: current, selected and open states use a leading ink bar or an ink fill, never a fill a hover could match or a text color alone; a parent of the current page gets bold ink text and no bar (State).
- Component: `<.nav_row>` and `<.tab_item>` in ShellComponents, `<.segmented>` and `current_bar/1` in Controls, app.css's `current` variant.
- Check: the current_by_hand rule of the controls lint (test/lint/controls_lint_test.exs) is on; test/ontic_web/nav_test.exs finds exactly one rail entry drawn current, the aria-current one; test/ontic_web/components/shell_components_test.exs and test/ontic_web/components/controls_test.exs render each state; test/ontic/look/contrast_pairs_test.exs holds canvas on ink and the current tab's pill to their floors.

### 2026-12-07. Orange everywhere, waiting in red, ids and bare clocks
- What went wrong: one backfill report showed three orange marks on Home (the index row's Thumbs up, the object's and an orange lamp); Changed and Conflict lit as orange pills; a worker waiting on the owner read "Stuck 6 min, waiting on you" in red and counted as stuck; a quiet "Not run" lamp beside a disabled "Run on Grok" read as two outlined buttons; action titles cut to a few words; citations read "f-qg5pmtd", holds led with "Hold h-31" and an unknown ref was a red chip; days-old events read a bare "09:13". The B8 audit batch carried them.
- Rule: one orange action per item per screen, waiting is never red, a lamp is a pill or colored text and quiet is never boxed, titles they act on wrap to two lines, ids go after meaning, and every time goes through the one stamp helper (State, Placement, Identity marks, Copy).
- Component: `<.lamp kind variant>` and `<.badge tone>` in ShellComponents, `Ontic.Stamp`, and the object trays in ObjectComponents.
- Check: the clock_only and waiting_as_stuck rules of the controls lint (test/lint/controls_lint_test.exs) are on; test/ontic_web/components/shell_components_test.exs renders the lamp's variants; test/ontic/stamp_test.exs reads the stamps; test/ontic_web/live/home_test.exs counts one turn button per thumbs-up item; test/ontic_web/live/workers_live_test.exs finds no stuck-ink on a waiting worker.

### 2026-12-07. Copy explains how Ontic is built
- What went wrong: the owner called four strings "gross ai slop". /look read "How Ontic looks is data: 171 tokens, each with a day and a night value where they differ. Agents change them, and every open page updates live with no release. Undo and Restore write new versions, so History only grows." Its History read v1 as "The seed / v1 / The seed look, from tokens.json v5 / From the seed this build shipped with. / Applied". /sessions read "A small record of every session. Conversations stay in each harness's own storage, and each record points to its session there." /agents read "Each agent is a definition: instructions, tools, where it runs and whether it asks you. Every change is a version you can restore." An audit of every screen found 362 strings like them: aphorism openers, colon reveals, ids where names exist, and build, storage and tool talk.
- Rule: a page title stands alone; say what they can do or what happened, never how Ontic is built; names before ids; say a thing once per view (Copy).
- Component: none, since copy lives where it renders. `Ontic.Look.title/1` and `OnticWeb.Live.Look.who/1` word the look's History rows and toast from code, so rows stored with older wording read plainly without a data migration.
- Check: the copy lint, lib/mix/tasks/ontic.lint.copy.ex, which test/lint/copy_lint_test.exs runs with a planted failure per rule; test/ontic_web/live/plain_copy_test.exs finds no description under the /look, /projects, /sessions and /workers titles and reads v1 as "Starting look"; and the review checklist's copy pass reads every visible string aloud. Plain copy part 1 (stage CP1) fixed /look, /sessions and every screen B8 did not hold; part 2 (stage CP2) fixed /agents and B8's screens, emptied the lint's allowlist, and test/ontic_web/live/plain_copy_test.exs finds no description under /agents and /agents/new.

### 2026-12-07. The thread reads busy and condensed
- What went wrong: Diagnose's 06:25 reply on the Support triage backfill read like a log. Paths, UUIDs, shas and log lines sat inline as filled code chips, some wrapping mid-name; list items, paragraphs and turns were spaced about the same; prose ran at the body size to 66 characters, indented behind the agent's mark on every message; a fact was a box in mid-sentence; and the file and line list came between the cause and the fix.
- Rule: one text edge, gaps that grow with the break they mark, prose at 17 px to the measure (31em then, 44em since 2026-12-11), references that show they open, nothing inline that grows the line box, and one evidence row per finished turn (Threads and prose).
- Component: `OnticWeb.Markdown` (references, the path sheet, the Evidence section), `ThreadComponents.entry/1` and its head line, `work_row/1`, `evidence_row/1` and `evidence_drawer/1`, the gap-* and prose tokens, and `Ontic.Agents.WritingRule`.
- Check: test/ontic/look/rhythm_test.exs holds the seed's rhythm and the warning a break returns; the prose_literal_gap rule of the literals lint (test/lint/literals_lint_test.exs); test/ontic_web/markdown_test.exs renders the dense Diagnose fixture with no path or id as code; test/ontic_web/components/thread_components_test.exs finds the hung mark and no entry indent; test/ontic/agents/seeds_test.exs finds the rule in every launch; test/ontic_web/live/thread_live/entries_test.exs finds one run per finished turn, after its last message, with its evidence row's counts, the same from storage as live; and scripts/phone_check.sh holds line boxes, measure, left edges and one evidence row per turn on the dense fixture.

### 2026-12-07. A conflict asks them to pick between fact ids
- What went wrong: two conflict cards on Home read "/expense-policy status: Live since 10-17 ... (f-hn1zhs0) or Shipped to prod on Cedar 0.98.0 ... (f-2zmxqb3)?" with Keep f-hn1zhs0, Keep f-2zmxqb3 and Keep both. Both sides said the same thing in different detail, and no button gave them one value with the detail and sources of both. The owner: "How do I reconcile these?"
- Rule: a fact id never names a choice they make; each side reads by its source and date, and the title names the subject and link kind once (Copy). Combine leads the conflict's actions with its icon and stays :secondary, since Home can hold several conflicts and :primary is one per page. In the fact panel the conflict's title heads the panel, and the open fact's side carries the current bar instead of repeating its value and review state.
- Component: `conflict_sides/1` and `conflict_actions/1` in ObjectComponents, drawn by Home's conflict object and the project's fact panel, on `Ontic.Attention.conflict/1` and `Ontic.Ontology.combine/3`.
- Check: test/ontic_web/live/home_test.exs finds no f- id on the conflict object, the sides by source and date, and Combine saving one value; test/ontic_web/live/project_live_test.exs does the same in the fact panel; test/ontic/ontology/conflicts_test.exs holds combine's sources, replacements and Undo.

### 2026-12-07. Showing files took 97 seconds of retyping
- What went wrong: the owner asked the Triage PM for the first 100 lines of ten files and asked "I don't understand why this is sooooo slow". The model typed 27,391 characters that already sat on disk, 97 s after they asked, and each block showed only once it closed.
- Rule: a file an agent shows reads as a fence where its call ran, through `thread.show_file`, at once and never pasted (Threads and prose).
- Component: `Ontic.Tools.Thread` (the tool and `excerpt/3`), the `:files` entry in `OnticWeb.ThreadLive.Entries` and its block in `ThreadComponents.entry/1`, and the house line in `Ontic.Agents.HouseLines`.
- Check: test/ontic/tools/thread_tools_test.exs answers ten files with counts and no text; test/ontic_web/live/thread_show_file_test.exs finds the blocks inline with path, range, language, Copy and the fold; test/ontic/harness/show_file_probe_test.exs replays a real Claude reply that calls the tool and pastes nothing.

### 2026-12-07. An agent the PM started is nowhere to be seen
- What went wrong: the owner asked the Triage PM for a Gemini Neon critique on prod and said "I don't see anything anywhere [of] the neon session ... I would have thought I could switch to it and see it, and the list somewhere would show an agent was launched." The ask's line linked to the helper only after a reload, the PM's thread read Idle while the helper worked, the rail and /sessions had no row for it, and its page was a static record.
- Rule: anything an agent starts for the owner shows where they already look, live: a row under its parent in the rail and on /threads , a work row in the parent's thread that says what it waits on and opens it, a thread of its own that streams like any thread with a way back to the parent, and a row on /sessions that names whose it is (Threads and prose; Identity marks: a helper wears its parent's mark). Once there it is a session like any other: its thread and its page end with the composer, it has its own Run free switch, and it resumes in place (the owner, 19:38: "it should be possible to treat it like a first class session").
- Component: `OnticWeb.Rail.helper_row/1` on `Ontic.Agents.Presence.helpers/0`, drawn by the rail and /threads, ThreadLive's `helper_wait/1`, `OnticWeb.ThreadLive.Thread.load/1` for /chat/<helper id> with the shared composer and `permission_toggle/1`, and the session page's `#helper-of` line.
- Check: test/ontic_web/live/thread_helpers_test.exs finds the helper's rail row under its parent and its leaving, the chief's helper under Home and on /threads, the parent's waiting row and its link before and after a reattach, the helper's live thread with its link back, their composer and its own switch, its ended thread with its record and no End session, and its /sessions row and page with its parent.

### 2026-12-07. Copy extends past a shared file's bar on the phone

- What went wrong: the Copy button's extra touch area extended six pixels past the bar at 390 px.
- Rule: keep the path and the full Copy touch area inside the file bar at 390 px.
- Component: the shared tertiary button in the shown-file block in `OnticWeb.ThreadComponents`.
- Check: test/ontic_web/live/thread_show_file_test.exs checks that a shared file uses the tertiary Copy button. The browser proof checks that the document, file bar and code block fit at 390 px in both themes.

### 2026-12-07. Asking for a chart produced a PNG

- What went wrong: the owner wanted charts in replies. Agents drew PNGs or pasted the numbers as text.
- Rule: show charts where the agent calls them, with Chart and Table views. Keep both segments at their standard size and center them beside the title. Show the first 20 table rows in the thread flow. When the source changes, use a quiet lamp that says whether the chart shows current values. Draw a PNG when the owner asks for an image file.
- Component: `OnticWeb.PartComponents` draws charts in the reply and uses the shared `<.segmented>` for Chart and Table.
- Check: test/ontic_web/live/thread_show_part_test.exs holds the chart's place between messages and checks the Table view and the changed-file note.

### 2026-12-08. Review marks and disclosure on Home and threads

- What went wrong: The harness picker hid profile domains, the rail repeated its waiting count, and a Handover card offered to open an empty body.
- Rule: A picker profile wears its domain mark and tint. When a badge carries the waiting count, the state line reads Waiting on you. A card with no detail has no disclosure.
- Component: The picker uses the shared `<.profile_tag>`. The rail uses `<.thread_row>` with a separate badge, and the Home object frame renders the Handover title as text.
- Check: test/ontic_web/live/thread_live_test.exs checks work and personal profile marks. test/ontic_web/live/live_rail_test.exs checks the badge and the state line. test/ontic_web/live/home_test.exs checks that the Handover card links to its tab and has no disclosure.

### 2026-12-09. The thread has no command menu, and a menu would steal the field

- What went wrong: a thread's composer gave no way to find a harness command or a pinned skill, so the owner had to remember each name. The one list Surfaces had, `<.menu>`, moves focus into its items and closes on Tab, so as a typeahead it would take the text they are typing away from the field. Session info and /sessions/:id said nothing about the session's MCP servers or its pinned skills.
- Rule: a list that filters as they type keeps focus in the field, moves with the arrows, picks with Tab or Enter, and closes on Escape or an outside tap through the one .Overlay hook; it never measures layout on a keystroke (Placement, Component catalog). A status a session reports reads as a text lamp in the signal's kind: live for connected, turn for what waits on their sign-in, stuck with Diagnose for what failed, and quiet for a rule's outcome (State).
- Component: `<.combobox>` in Surfaces, the composer's #slash-menu in ThreadComponents, and `mcp_servers/1` and `skills/1` in SessionComponents.
- Check: test/ontic_web/components/surfaces_test.exs renders the combobox's ARIA, data, empty and loading lines and holds its hooks to the field's focus, the keys and no layout read while filtering; test/ontic_web/live/thread_slash_menu_test.exs finds the menu's catalog, pinned first, upgraded once the live session reports and never re-sent unchanged, and Ran /compact; test/ontic_web/live/session_mcp_status_test.exs reads each server's lamp in Session info and on /sessions/:id.

### 2026-12-09. Related threads sit apart, and a fold could hide what waits

- What went wrong: the owner's references showed one coordinator thread keeping threads on several harnesses in one collapsible tree. Ontic's rail listed related threads apart, by state alone, and a group that folds could put a stuck or waiting thread out of sight.
- Rule: grouping never hides what needs the owner. A group sits in its most urgent row's section; folded, its heading carries that row's mark and ring and the summed waiting count, and the open thread's row stays under it (State).
- Component: `OnticWeb.Rail.group_tree/1`, `OnticWeb.Rail.grouped/3` and `thread_block/1`, drawn by the rail and /threads, and Session info's `group_picker/1` in ThreadComponents.
- Check: test/ontic_web/live/thread_groups_live_test.exs folds a group holding a stuck row and a waiting one and finds it under Needs you with the red ring and the orange count on its heading, the open thread's row as the one current entry under a folded heading, and a group hidden under the other domain's focus.

### 2026-12-09. Edit agent sits across the header from the name it edits

- What went wrong: a thread's header put Edit agent as a text button at its far right, beside the harness picker and the Run free switch. It read as one more control in that row, far from the agent's name it edits.
- Rule: an edit control sits beside the name it edits as an icon button, never as a detached text button across the header (Placement).
- Component: `<.icon_button>` in Controls, drawn by ThreadComponents' `edit_agent/1` with the adjustments icon right after #thread-title on an agent's own chat and right after #thread-agent on a project or standalone thread, at every width, the way #thread-rename's pencil follows a thread's title.
- Check: test/ontic_web/live/standalone_threads_live_test.exs finds #thread-definition right after the agent's name on an agent's chat, a project thread and a standalone thread, no link or button in #thread-header that reads Edit as text, Rename's pencil right after the title and Edit agent's adjustments icon with no pencil-square in the header, and neither hidden on the phone; test/ontic_web/live/thread_live_test.exs finds it after #thread-title.

### 2026-12-09. The rail's footer stacks every setting

- What went wrong: the bottom of the rail stacked the domain focus, the theme segment and a Log out icon in three rows, so the corner of every page carried settings the owner rarely touches.
- Rule: settings that are not part of the work live behind one row with a caret (Placement). The desktop Settings popover holds quick preferences and All settings. It scrolls below the rail head on short windows so the focus strip stays reachable.
- Component: `OnticWeb.Rail.settings_footer/1`, the #rail-settings row and its #rail-settings-sheet popover on `<.sheet>`, holding `OnticWeb.Preferences` and All settings. `OnticWeb.DomainFocus` draws #domain-switch at the rail head and #more-domain-focus in the phone More sheet. Places skips the settings pages, and the row lights from aria-expanded and aria-current.
- Check: test/ontic_web/live/standalone_threads_live_test.exs opens the footer row and finds preferences and All settings, the row's bar and down caret while open, and the row as the current entry on /look. test/ontic_web/live/settings_live_test.exs changes focus from the rail head and More and finds it on both strips. scripts/phone_check.sh checks that the desktop focus strip stays reachable on a short window. test/ontic_web/live/live_rail_test.exs finds the footer row last in the rail.

- Follow-up (cold design review). The open Settings popover repeated the rail head's focus strip, and a proof captured after scrolling the rail cut off the top thread. Rule (Placement). The desktop focus strip stays at the rail head, and opening Settings keeps the rail's scroll position. Component. `OnticWeb.Rail.settings_footer/1` uses `<.sheet>` for preferences and All settings. Check. test/ontic_web/live/standalone_threads_live_test.exs checks that the popover has no focus strip. scripts/phone_check.sh checks the rail's position before opening, while open and after closing, at full and short desktop heights.

### 2026-12-10. The thread's chrome competes with its prose

- What went wrong: a cold craft audit of build 3af4879c found the thread busy around the text. On the phone the composer sat between two round buttons, one a second way to Threads, so it stacked into three rows; the ask pill floated over the last bubble and half a hung mark showed through the dock's fade. A bold Copy reply row followed every reply. Switch dividers were bordered capsules that read as buttons, and the spine's card broke "Sol · High" across lines and said "Switched to" again. The Jump to a turn sheet let rows show behind its title, clipped its last row, and repeated an M circle on every prompt. The model menu mixed two grammars with no group, the effort note named Antigravity under a Gemini chip, ", runs free" wrapped with an orphan comma, and a new thread was a bordered box pinned over an empty page.
- Rule: chrome that repeats stays quiet, what floats never covers what they read, one control per destination on the phone too, and an empty thread is calm and centered (Placement; Threads and prose).
- Component: `composer/1`, `entry/1` (the switch divider and Copy reply), `since_card/1`'s `#thread-empty`, `turn_index/1`, `thread_rail/1` and `model_switch/1` in ThreadComponents; `menu/1`'s `heading`, `chevron` and edge in Surfaces; `runs_on/1` in Marks; app.css's `.o-switch-line`, `.o-copy-row` reveal and the phone composer rows.
- Check: test/ontic_web/live/thread_craft_test.exs holds the empty thread, the opaque dock and its in-flow pill, the grouped model menu, the divider and Copy reply; test/ontic_web/live/thread_rail_test.exs holds the index's mark column, opaque title and padding and the spine card; test/ontic_web/components/surfaces_test.exs and test/ontic_web/components/marks_test.exs hold the menu's groups and the unbroken comma.

### 2026-12-10. The desk's composer menus cover what they type

- What went wrong: a second cold craft audit of build 530cf362 found the desk's model and effort menus opening from their trigger on the card's bottom row, so each list crossed the card's top border and hid the field ("Message the Garde|" cut under the effort menu), while the phone's cleared the card. The same pass found your own messages as solid black slabs by day beside a soft grey by night, a dock fade too short to cover a line, a switch divider's second dot set off by a wider gap, a raw "opus" under the agent's name, "Off" before anything had run, and Home's header reading Off beside the rail's Waiting on you count.
- Rule: a menu from the composer's card stands above the whole card and never covers the field; the dock's fade runs a full line; your messages read calm in both themes; a model reads as the composer's switch names it; the header's presence agrees with the rail (Placement; Tokens and the look; Identity marks; State).
- Component: `#composer-card` holds `#composer-switch`'s `<.menu up>` lists at every width in app.css; `composer/1`, `entry/1`'s switch divider, `since_card/1`'s `#thread-empty` and `thread_header/1` in ThreadComponents; `runs_on/1` in Marks; the bubble and on-bubble seed tokens and their migration.
- Check: test/ontic_web/live/thread_craft_pass2_test.exs holds the menus' app.css, the dock's fade, the Enter hint, the divider's dots, the empty thread's model and effort, the header with no session and Home's Waiting on you; test/ontic_web/components/marks_test.exs reads runs_on's model words; test/ontic/look/bubble_migration_test.exs moves the old day bubble and keeps a changed one; test/ontic/look/contrast_pairs_test.exs holds on-bubble on bubble at 4.5:1; scripts/phone_check.sh probes the menus against #composer-field and Home's dock band.

### 2026-12-10. Brand logos, menu width floor, stale stylesheet reloads, and empty-thread switches

- What went wrong: the owner opened `Ontic.app` after six overnight releases and saw three things at once. LiveView reconnected over the socket without reloading the old digested stylesheet, crushing the composer onto one row and the model menu to the trigger's width ("Claude ...", "Antigravity G.."). The four harnesses still wore generic line-art shapes instead of their real brand logos. Picking another model on an empty new thread wrote an orphan switch divider at the top of the screen and hid the centered empty state.
- Rule: harnesses wear their real monochrome brand logos tinted by their look token; composer menus clear `inset-inline`, hold a wide floor, and keep desktop model labels on one unbroken line; a long-lived window reloads when a deploy changes static assets once no draft is dirty; and a brand-new empty thread keeps its centered empty state when its model changes before the first message (Identity marks; Placement; State).
- Component: `OnticWeb.Components.Marks.harness_mark/1` (24-unit monochrome brand logos), `OnticWeb.Components.ThreadComponents.composer/1` (`data-controls`) and `model_switch/1` (`whitespace-nowrap`), `assets/css/app.css` (`#composer-card[data-controls]`, `#composer-switch .o-menu` `inset-inline: auto` and 60-step floor), `OnticWeb.Live.Shell` (`static:changed`) with `assets/js/app.js`, and `OnticWeb.ThreadLive.switched/2`.
- Check: test/ontic_web/components/marks_test.exs checks the 24-unit filled brand logos; test/ontic_web/live/thread_craft_pass2_test.exs checks the 60-step menu floor, `inset-inline: auto`, `data-controls`, nowrap model labels, and that switching models on an empty thread keeps `#thread-empty` visible with no orphan switch divider.

### 2026-12-10. Unsent model and harness switches must not pile up dividers in history

- What went wrong: switching models, efforts or harnesses back and forth before sending a message appended a brand-new switch divider on every click, piling up noisy dividers in the thread history even when returning to the starting model.
- Rule: before a message is sent, a thread keeps at most one pending switch divider, updating it in place on subsequent picks and removing it if the owner returns to the starting pick; another open tab follows the same rule (State; Threads and prose).
- Component: `OnticWeb.ThreadLive` (`pending_switch` in `reset_entries/1`, `put_switch/4`, `drop_pending_switch/2`, `on_thread/2`, and `put_entries/2`).
- Check: test/ontic_web/live/thread_switch_test.exs verifies that switching back and forth before sending replaces the single pending divider in place and returning to the starting pick removes it in both the active and sibling tabs.

### 2026-12-10. Picker comboboxes must open on focus and click

- What went wrong: clicking into the Skills or mcpd mounts input on an agent page left the option list closed, forcing the owner to guess-type mount names or notice the separate chevron button beside the field.
- Rule: every non-prefix combobox opens its option list immediately when its field receives focus or a click; only prefix-triggered menus (such as `/` in the composer) wait for their prefix (Controls).
- Component: `OnticWeb.Components.Surfaces.combobox/1` (`.Combobox` hook `focus` and `click` listeners gated on `!this.prefix`, with a `this.picking` guard during option selection).
- Check: test/ontic_web/components/surfaces_test.exs verifies that `.Combobox` opens on `focus` and `click` for non-prefix comboboxes, guards `pick()` refocuses, cleans up listeners on `destroyed()`, and keeps prefixed comboboxes closed until their prefix is typed.

### 2026-12-10. Sending a message must scroll to the bottom, never push prior conversation off screen

- What went wrong: sending a message triggered `.ThreadScroll.pin()`, which inflated `#thread-end` to a full viewport of empty space and scrolled the owner's newly sent bubble all the way up under the header, hiding the entire preceding conversation.
- Rule: sending a message scrolls cleanly to the newest entry at the bottom of the viewport and stays in follow mode so the conversation above remains visible; `#thread-end` stays at 0 px and never inflates an artificial blank void (Threads and prose).
- Component: `OnticWeb.ThreadLive`'s `.ThreadScroll` hook (`onSend()` handling `composer:sent`).
- Check: test/ontic_web/live/thread_live_test.exs verifies that `composer:sent` calls `onSend()`, resets `down`, and never enters `pin` mode or sets a top anchor.

### 2026-12-10. Seeing what a worktree changed meant leaving Ontic

- What went wrong: to see what a worktree-bound thread or a worker had changed, the owner opened a terminal and ran git themselves, then copied lines back to comment on them. A diff drawn in the usual green and red would also have read as Working and Stuck beside the presence rings.
- Rule: a diff opens from the thread header as a drawer (on the phone from Session info, so the composer's button column never grows past its card), files first, one file's lines on a tap, and a picked line goes to the composer as a chip; added and removed lines wear their own diff washes and inks, never live or stuck (Tokens and the look; Placement).
- Component: `OnticWeb.DiffDrawer` on `<.sheet>`, `OnticWeb.DiffComponents.file_row/1` and `lines/1`, the diff-add, diff-add-ink, diff-del and diff-del-ink tokens and their migration, and `composer_chips/1`'s diff line chip.
- Check: test/ontic/look/contrast_pairs_test.exs holds the diff pairs at 4.5:1 and the diff inks 0.06 from live-ink and stuck-ink; test/ontic_web/live/diff_drawer_test.exs opens the drawer, holds a secret and a binary file, picks a span with the current bar and lands its chip in the composer; test/ontic/worktrees/diff_git_test.exs runs real git against a repo whose config tries to run commands.

### 2026-12-10. Typing in the composer while scrolled up marches the thread downward

- What went wrong: `#main` carried `scroll-padding-bottom: var(--o-dock-h, 0px)` while the sticky `#composer-dock` lived inside `#main` at `bottom: 0`. That placed `#composer-input`'s caret inside `#main`'s bottom scroll-padding band, so clicking into the composer and pressing each key made the browser scroll `#main` further down on every keystroke.
- Rule: never set `scroll-padding-bottom` on `#main` for a sticky dock that lives inside `#main`; apply `scroll-margin-bottom: var(--o-dock-h, 0px)` to the scrolling prose containers (`#thread-body` and `#turns` and their descendants) instead so revealed and focused content clears the dock without trapping the composer caret (Placement; Threads and prose).
- Component: `assets/css/app.css` (`#thread-body, #thread-body *, #turns, #turns *` `scroll-margin-bottom`).
- Check: test/ontic_web/live/thread_craft_pass2_test.exs verifies that `assets/css/app.css` never sets `scroll-padding-bottom` on `#main` and keeps `scroll-margin-bottom: var(--o-dock-h, 0px)` on `#thread-body` and `#turns`.

### 2026-12-10. The left scroll spine must stay hidden when the thread does not scroll

- What went wrong: `.ThreadRail` unhid `#thread-rail` solely from horizontal room, so a short single-turn thread with no scroll drew a lone tick floating in the middle of the empty margin.
- Rule: the turn spine shows only when horizontal room fits, `#main` actually scrolls (`scrollHeight - clientHeight > 2`), and at least one landmark exists (Threads and prose; Placement).
- Component: `OnticWeb.ThreadComponents.thread_rail/1` (`.ThreadRail` hook `measure/1` height tracking and `sync/0` scrollability gate).
- Check: test/ontic_web/live/thread_rail_test.exs keeps layout reads restricted to `mark`, `measure`, `peek`, `point` and `sync`, and queues `sync()` when container heights change.

### 2026-12-10. Right click did nothing, and a folded Settled leaked a row

- What went wrong: the owner's live screenshot showed a folded `> Settled` heading with the open thread's row drawn under its closed chevron, so a closed section still read as open. A right click on a rail row or a message opened only the browser's menu, so copying a thread's ID, pinning, marking unread, archiving or quoting a reply took several taps through the thread's header or Session info.
- Rule: a folded section draws nothing under its chevron, not even the open thread's row (State). A context menu opens at the pointer with only the actions valid there, is rendered only while open, and leaves the browser's menu to Shift and to selected text (Placement).
- Component: `Surfaces.context_menu/1` on the .Overlay hook's point mode, `OnticWeb.Rail`'s #rail-ctx-menu and `settled_group/1`, and `OnticWeb.ThreadLive.ContextMenu`'s #msg-ctx-menu and #forward-message-sheet.
- Check: test/ontic_web/live/thread_side_chat_test.exs finds no #rail-settled-rows while Settled is folded, the open settled thread's row included; test/ontic_web/components/surfaces_test.exs renders the context menu at its point, opaque on layer-menu with no z-index, its Copy and its closing picks; test/ontic_web/live/rail_context_menu_test.exs and test/ontic_web/live/message_context_menu_test.exs open each menu and act from it.

### 2026-12-11. A refused composer switch showed as a toast over the page

- What went wrong: a pick in the composer's model switch that the domain rule refused (a work profile on the chief's thread) raised a toast pinned over the page, away from the switch they used, and the profile list said only "Change profile in Session info.", so the composer could not show which profiles a thread may run on or why the others were refused.
- Rule: a refused change shows inside the card whose control was refused (Placement); the model switch lists the profiles a thread may run on and names the refused ones with the rule in its note, never as disabled items (State).
- Component: `<.refusal id="composer-refusal">` inside #composer-card through `ThreadComponents.composer/1`'s `refusal` attr, and `model_switch/1`'s Profile group and note.
- Check: test/ontic_web/live/models_composer_test.exs picks a refused profile, finds #composer-refusal inside #composer-card and an empty flash, and finds the refused profiles in the menu's note.

### 2026-12-11. Session info spills past its popover, and the More sheet centers Alerts

- What went wrong: Session info drew 389 px of content in a 344 px popover, clipping "Open session", the group picker and Refresh models past the viewport at 1440 px. On the phone, the More sheet's Alerts row centered its label while every other row started at the left.
- Rule: nothing inside a sheet, menu or popover runs past its box, a popover with a definition list takes layout-panel, and a list's labels share one left edge (Placement).
- Component: `ThreadComponents.session_info/1` on `<.sheet width={:panel}>` with `runs_on :tags`, the same for a peer's Session info; `ShellComponents.tab_item/1`'s row layout with `justify-start text-start`.
- Check: the popover_width rule of the controls lint (test/lint/controls_lint_test.exs); test/ontic_web/live/thread_live_test.exs finds Session info on layout-panel with Runs on as tags; test/ontic_web/components/shell_components_test.exs finds `text-start` on a tab_item button.

### 2026-12-11. Search cannot find a thread the rail shows

- What went wrong: Cmd K answered "No matches" for "retry" while the rail listed "Fix the retry backoff" and three "Retry module review" threads, because the search joined every thread to a project and plain and standalone threads have none.
- Rule: every thread title the rail shows is found from Cmd K (Placement).
- Component: `Ontic.Search`'s thread match and `OnticWeb.PaletteComponents`' thread rows, which read each thread as the rail names it, and Sessions capped at five rows with Show all.
- Check: test/ontic_web/live/palette_test.exs finds a plain thread by a word in its title and opens Sessions past five rows in place.

### 2026-12-11. The composer names the old harness

- What went wrong: after switching a plain thread to Codex, the field still read "Message Claude", because the composer's hook set its placeholder only when the page moved to another thread.
- Rule: the composer names the harness its next message goes to now, a pick saved but not yet sent included (Copy).
- Component: `ThreadLive`'s placeholder from `ThreadComponents.current_runs/2`, and the .Composer hook, which copies the form's placeholder onto the field on every update.
- Check: test/ontic_web/live/models_composer_test.exs switches a plain thread to Codex and finds "Message Codex" and the hook's update.

### 2026-12-11. A side chat failed with no way to find why

- What went wrong: the side chat read "The side chat could not start. Close it and try again." in red, with no Diagnose.
- Rule: every failure state offers Diagnose; a refusal by a rule names the rule with no Diagnose (State).
- Component: `<.failure>` in the side chat's drawer on the failure `Ontic.Runtime.SideChat` builds, and `<.refusal>` for a rule's refusal.
- Check: test/ontic_web/live/thread_side_chat_test.exs fails a side chat's start and finds `[data-failure]` with Diagnose, and a rule's refusal with none; the failure_by_hand rule of the controls lint (test/lint/controls_lint_test.exs).

### 2026-12-11. Typing started sessions that failed and hid a thread's history

- What went wrong: typing in the Triage PM's composer on a machine with no working harness started three sessions in two minutes that failed. Every later load showed only "Last session: Claude, 04:37", and the thread's three-question card vanished while the rail still counted it Waiting on you.
- Rule: typing starts no session, and nothing that counts as waiting leaves the screen it is counted on (State).
- Component: the .Composer hook, which pushes nothing while they type; `ThreadLive`, whose first send starts the session off the page's process; `OnticWeb.ThreadLive.Thread.history_session/1`, and `Thread.holds/4` with the thread, which reads the pending holds of all its sessions.
- Check: test/ontic_web/live/thread_live_test.exs finds no session after typing and one after the first send, and a thread's history and waiting ask behind a newer start that failed.

### 2026-12-11. Home names the chief two ways

- What went wrong: Home's header read the chief of staff "Waiting on you" while Your agents on the same page read "Chief of staff, Off".
- Rule: a pending hold wins everywhere, and one screen gives an agent one presence word (State).
- Component: `Ontic.Agents.Presence.word/1`, which every row and thread header read. Home has no agent and shows no word.
- Check: test/ontic_web/live/home_test.exs finds the header and the chief's Your agents row on Waiting on you while a report waits.

### 2026-12-11. Every empty list looks different

- What went wrong: Workers drew an icon, a heading and a line in a dashed box, Accounts a dashed box with no icon, Schedules plain sentences and Tickets grey text, so an empty list read differently on every page.
- Rule: an empty list is an icon, one sentence that says what comes next and an optional action, with no box (State).
- Component: `<.empty_state>` in Controls, on Agents, Workers, Sessions, Projects, a project's Overview, Timeline, Accounts and Worktrees, the archive page, and the Skills and MCP tabs.
- Check: test/ontic_web/components/controls_test.exs renders it with no box; the empty_by_hand rule of the controls lint (test/lint/controls_lint_test.exs).

### 2026-12-11. One view, two clocks

- What went wrong: Alerts read "No alerts from 22:00 to 07:00" above fields reading "10:00 PM" and "07:00 AM", and the schedule sheet's time read "08:30 AM", in an app that shows every other time on the 24-hour clock.
- Rule: every time reads on the one clock they picked, in copy and in fields (Copy). The default is 12 hours with AM and PM since 2026-12-28.
- Component: `Ontic.Stamp` for every time in copy; the fields keep the browser's clock until FORMS1 lands `<.time_field>`.
- Check: the am_pm rule of the copy lint (test/lint/copy_lint_test.exs) refuses a 12-hour time in copy.

### 2026-12-11. A plain thread read Ontic's state folder to find projects

- What went wrong: asked about their projects, a plain thread had no tool for them, so it listed Ontic's state folder by hand to find them, and it named a project or thread in prose as a bare slug or id they could not tap.
- Rule: an agent names Ontic's things by their slug or their `path`, and the thread draws each as a link that opens it in Ontic: a project after its glyph, an agent after its mark, a thread or session as a chip with its presence, never a new tab (Threads and prose).
- Component: the plain chat's read-only `projects.list`, `status.threads` and `status.sessions`, whose rows carry `path`; `ThreadComponents.entity_ref/1` on the parts `OnticWeb.Markdown` finds with the vocabulary `OnticWeb.Entities` builds.
- Check: test/ontic/tools/plain_reads_test.exs reads the three tools on a work profile with nothing personal, an attached thread included; test/ontic_web/markdown_entities_test.exs holds what links and what stays text; test/ontic_web/live/entity_links_test.exs follows a link inside Ontic and opens its menu.

### 2026-12-11. A greeting named the thread, and nothing said what a project was for

- What went wrong: a new thread took "hi" as its title, threads stayed "New thread" until the owner renamed them, and a project's page said nothing about what it was for.
- Rule: a title or description says what the thing is about and records who wrote it; Ontic's own model writes only where nothing better stands, never over their or an agent's words, and every rename it makes on demand shows Undo (Copy, State).
- Component: Ontic's model card on Profiles (`OnticWeb.InstancesComponents.house_card/1`) with its pick, runs and failure; the Rename sheet's Description and Suggest a name, whose toast carries Undo; About in Session info and the description under a project's title and on its /projects row.
- Check: test/ontic/house_test.exs keeps "hi" and "thanks" from naming or queueing anything and keeps the owner's text; test/ontic_web/live/house_live_test.exs finds the card's states, Suggest a name with Undo and each description.
- Follow-up (cold design review): the Change sheet's Runs on menu ran past its short popover at 1440 px and covered its own label at 390 px, and its harness headings carried no mark. Rule: a short sheet lists its choices inside itself (`<.radio_card>` with the marks as its inner block) rather than opening a menu over itself, and every choice that has a mark shows it (Placement, Identity marks). Check: house_live_test.exs finds each Runs on choice with its harness mark, a refused one disabled, and no menu in #house-sheet.
- Follow-up (cold design review): at 1440 by 900 the sheet stacked ten separately bordered cards, so the saved model sat below the fold with no cue that the list scrolled. Rule: a sheet's list of choices is one box with hairlines between rows, a control tall on the desk, and a hairline above the sheet's buttons, so its choices fit and any overflow shows (State, Calm over dense). Component: `<.radio_list>` in Controls with `in_list` rows. Check: controls_test.exs holds the list's one boundary and its rows' heights; house_live_test.exs finds each Runs on choice inside its list.

### 2026-12-11. Another machine's tickets and DMs sat on Home as dead cards

- What went wrong: Home showed annex's needs-owner tickets, Slack DMs, questions and notes as bricks with a title and no button, no ticket id and no way to open or clear them, and a DM's title read raw Slack markup ("*Today*-<!date^1796965200^{date_long}|2026-12-11>").
- Rule: a waiting object always offers a control that acts or opens, another machine's included, and a ticket's id goes muted after its title (State, Copy).
- Component: `ObjectComponents.remote_object/1` with Open ticket or Open on <machine> beside Mark handled, Got it, Keep the change or Restore, from the meta `Ontic.Fleet.Remote.rows/1` reads. Unread Slack messages are no row since 2026-12-29.
- Check: test/ontic_web/remote_object_test.exs renders every kind a peer sends, with its detail and bare, and fails on one with no control.

### 2026-12-11. Diagnose on a reply sent a blank brief full of unrelated work

- What went wrong: right-click Diagnose on a Codex reply sent "Error: Requested from message context menu" with ledger lines from other projects (a hidden quota banner, a Cedar thumbs up) and "the page does not say" for the time, Diagnose started asking, and there was no way to copy which turn they meant. The plain thread it was about had promised `conversations_read` it did not hold.
- Rule: Diagnose on a message hands the message and its reference to Diagnose's composer and sends nothing; a failure's brief quotes only the ledger lines of the sessions it names; Diagnose always starts with Run free; a context block never names a tool the session lacks (State, Copy).
- Component: `OnticWeb.ThreadLive.ContextMenu`'s Copy reference and `diagnose_quote/2`, with `OnticWeb.ThreadLive.Thread.turn_ref/3` naming the session that ran the turn; ThreadLive's ?turn= landing on the one Reveal hook; `Ontic.Diagnose.activity/2` scoped by its records; `Ontic.Context`'s grant-aware hints.
- Check: test/ontic_web/live/message_context_menu_test.exs finds Copy reference after Copy message and Diagnose filling the composer with no session started; test/ontic_web/live/message_reference_test.exs lands ?turn= in and out of the window and names each session across a harness switch; test/ontic_web/live/diagnose_test.exs scopes the ledger lines and starts Diagnose running free; test/ontic/context/granted_hints_test.exs drops ungranted hints.
- Follow-up (cold design review): the quote chip Diagnose took wore Diagnose's mark beside Claude's name, and the field held "turn 14, 2026-12-11 02:42:20:" and two whole UUIDs that wrapped to eight lines at 390 px. Rule: a quote carried to another thread wears its own author's mark, never the composer's; a reference rides on the chip, labelled with names and an `Ontic.Stamp` time, and never fills the field they type in (Identity marks, Copy). Component: `Ontic.Composer.Chip` keeps `meta.mark`, `meta.harness` and `meta.ref`, `Controls.composer_chips/1` draws the chip's own mark, and `Ontic.Composer.prefix/1` puts the reference above the quote as a link on send. Check: message_context_menu_test.exs finds the chip with Triage PM's mark, a stamped label, no path on screen and no prefill; test/ontic/composer_test.exs keeps the mark and reference through a reload and refuses junk.
- Follow-up (cold design review): landing on ?turn= focused the full-width row, so a hard square outline boxed 660 px of empty canvas around their right-aligned bubble and touched its time. Rule: a reveal rings the thing it means, their prompt's bubble, never the row it sits in (Calm over dense, Placement). Component: the Reveal hook takes an optional `ring` selector with its event, and ThreadLive's turn landing names the bubble. Check: message_reference_test.exs asserts the landing event names the bubble's ring.

### 2026-12-11. A quota banner talks over the composer
- What went wrong: the composer led with a full-width sentence, "work is at 81% of its weekly limit. Resets on Tue at 21:00.", a Switch profile button that only opened the model menu, and an x that stayed on every load until the reset. It took a row above the field to say what a bar says at a glance.
- Rule: quota meters read as compact visual gauges, never wordy prose sentences; composer headroom lives inline in the toolbar with a popover instead of a dismissible top banner (Copy, Placement).
- Component: `ThreadComponents.quota_gauge/1` after #composer-switch (its own row on the phone, so the model keeps its name; its popover follows a mark at the card's top edge, so it opens above the card) and `quota_sheet/1` on `<.sheet width={:panel}>`, drawing `Controls.quota_meter/1` on the shared `<.meter>`, with `OnticWeb.ThreadLive.Quota.roomier/4` for the one-tap Switch rows.
- Check: test/ontic_web/live/thread_quota_test.exs finds the gauge right after #composer-switch and its popover on #composer-quota-anchor, with no line above the field and no Hide, its popover on layout-panel with both windows, the pace tick, the reset and the roomier profiles; test/ontic_web/components/controls_test.exs renders the meter near and used up; the quota_prose rule of the copy lint (test/lint/copy_lint_test.exs).

### 2026-12-11. Default effort hides what it runs at, and a bolt means two things
- What went wrong: the effort switch read "Default" with no level, so the owner could not tell whether a Claude thread ran at their profile's High or something lower, and Effort wore the lightning bolt while Fast, the control that actually trades for speed, wore a fast-forward arrow.
- Rule: Default names the level it resolves to, from the harness's own report or the profile's settings, and stays plain only when unknown; the bolt marks speed, and effort wears its own barbell (Copy, Identity marks).
- Component: `Ontic.Harness.Models.default_effort/3` and `effort_label/2` over `Ontic.Harness.Models.Catalog`, filled from Codex's default, an ACP agent's current level and Claude's `effortLevel` (`Ontic.Harness.Claude.profile_effort/1`); `Controls.effort_glyph/1` in `ThreadComponents.effort_switch/1` and its items, the agent page's effort picker, and `hero-bolt-micro` on `fast_switch/1`.
- Check: test/ontic/harness/models_catalog_test.exs resolves Codex, Antigravity, Claude and an unknown default; test/ontic_web/live/models_composer_test.exs finds "Default (High)", the barbell on Effort and the bolt on Fast; test/ontic_web/components/controls_test.exs counts the barbell's plates per level.

### 2026-12-11. Three page frames and three left edges

- What went wrong: Agents, Schedules, Tickets and the project page each set their own width and title offset (432, 480, 320 and 328 px left edges, titles at 44 and 56 px), and Home drew its composer, since card and objects at 388, 412 and 484.
- Rule: every page sits in `<.page>`; on Home and in a thread, prose, objects and the composer's field share one left edge (Placement).
- Component: `ShellComponents.page/1`, and the composer card's desk padding that lines its field up with the lane's text edge.
- Check: the page_frame rule of the controls lint (test/lint/controls_lint_test.exs); test/ontic_web/components/shell_components_test.exs renders each width; scripts/phone_check.sh's edges probe.

### 2026-12-11. Home drew every waiting item twice

- What went wrong: the Waiting on you index listed five items, then each came back as a three-band card under it ("Move this thread into Garden" took a head band, a body that said "Answer it on the thread's card." and a footer button), and the footer's 36 px buttons in 15 px text outranked the 13.5 px card titles. "Morning. 5 things need you.", the page's most important sentence, read as body text.
- Rule: Home draws each item once, folded as its row or open as its object in that row's place; a card keeps one button that is not tertiary, all small; Home's first line is the one hero (Placement, State).
- Component: `<.object_card>` in Surfaces, which `ObjectComponents.home_object/1` draws on; `OnticWeb.ThreadLive.Home`'s index rows with `fold`; the hero line `#home-lead`.
- Check: test/ontic_web/components/surfaces_test.exs holds the one-row card and its one button that is not tertiary; test/ontic_web/live/home_test.exs finds the hero above the index and no object twice.

### 2026-12-11. Critiquing a widget meant a macOS screenshot

- What went wrong: an agent that built a UI could only describe it or draw a PNG, so the owner took macOS screenshots, circled what was wrong in another app and pasted them back, and the agent never saw its own render.
- Rule: an agent shows an interactive widget where it calls `thread.show_part`, in one frame sandboxed to scripts alone with a strict CSP; they can flip it light and dark and desktop and phone, pick an element to comment on, or snap it and draw on the snapshot, all inside the thread; the agent can screenshot its own widget and iterate on a draft before they see it (Threads and prose, Placement).
- Component: `OnticWeb.PartComponents`' widget frame over `Ontic.Parts.Html.document/2`, `priv/parts/picker.js` and `priv/parts/bridge.js`; `Ontic.Parts.Snap` for headless captures; the `:element` chip in `Ontic.Composer.Chip` drawn by `Controls.composer_chips/1`; `Surfaces.annotator/1`; the `annotate` and `layout-phone` tokens.
- Check: test/ontic/parts/html_test.exs (the CSP first, limits, secret paths, drafts and screenshots), test/ontic_web/live/thread_show_part_test.exs (the frame's sandbox and controls, a draft with no entry, an element chip in the message, Snap and draw), test/ontic/parts/snap_host_test.exs (real PNGs, no egress, a runaway widget killed), and the iframe and same_origin_frame rules of the controls lint (test/lint/controls_lint_test.exs).

### 2026-12-11. The picker's ring vanished on white, and its hint covered the widget

- What went wrong: in light mode the element picker drew its hover ring in the system highlight, pale blue at 1.77:1 on a white widget, and its tag at 1.49:1. Its hint pill floated over the bottom of the frame, on the cards they were picking from at 1440 px, and below the composer on the phone, where a tall widget pushed it out of view.
- Rule: chrome Ontic draws inside content it does not own takes the seed-only `--o-safe-*` tokens, a ring between two halos, so it holds 3:1 on any colors in either theme (Tokens and the look). A mode's hint sits beside the control that started it, never over what the mode acts on, and moves nothing when it shows (Placement).
- Component: `priv/parts/bridge.js`' box and tag on `--o-safe-ink` and `--o-safe-canvas`, which `Ontic.Parts.Html.document/2` writes into every widget as `style#ontic-safe`; the widget's `data-widget-hint`, which takes the title's place in the widget's head while they pick, in `OnticWeb.PartComponents`.
- Check: test/ontic/parts/html_test.exs finds the safe tokens in every widget's head and the ring and tag drawn in them, with no system highlight; test/ontic_web/live/thread_show_part_test.exs finds the hint in the widget's head and none inside the frame.

### 2026-12-11. Pointing at something in Ontic meant a macOS screenshot

- What went wrong: to show an agent a flaw in Ontic itself, the owner took a macOS screenshot, circled it in another app, opened Diagnose and pasted it, then typed which page and size it was.
- Rule: any page can be snapped, drawn on or picked apart where they are, from a right click, Cmd+Shift+S, Cmd K, More or Ontic.app's menu, and the picture lands on Diagnose's or a thread's composer with the page, size and theme it shows, unsent (Placement).
- Component: `OnticWeb.PageSnap` with assets/js/page_snap.js, `Surfaces.snap_page/2` and `annotator/1`, priv/parts/picker.js, `Ontic.Parts.Snap.Browser` and Ontic.app's `onticSnap`.
- Check: test/ontic_web/live/page_snap_test.exs (every way in, where it goes, the handoff), test/ontic_web/controllers/snap_controller_test.exs (the one-time ticket, its token, what is refused), test/ontic_web/components/surfaces_test.exs (Annotate page ends a context menu) and test/ontic/parts/snap_host_test.exs (a joined page at its size and scroll, the picker and its Escape).

### 2026-12-11. The rail hid its places under a wall of one-line threads, and Settings was a menu of pages

- What went wrong: quiet threads were one undated list, so "Retry module review" three times over said nothing about which was which; a tap on New thread left a "New thread" row behind for good; Projects, Workers and the other places sat under every thread, below the fold; and the Settings popover listed five pages and Log out around four switches, while the phone had no Keep threads in place, no night look and no one page that gathered its settings.
- Rule: a list of threads reads by day with a quiet second line and folds its tail behind Show more; places are docked above Settings; a thread gets a row with its first message; the popover holds preferences, pages live on /settings, and the phone changes every preference the desk can (Placement).
- Component: `OnticWeb.RailDays`, `OnticWeb.Rail.list/2`, `<.thread_row>`'s second line, `<.tab_item layout={:dock}>`, `OnticWeb.Preferences`, `<.settings_page>` and `OnticWeb.Nav.settings/0`.
- Check: test/ontic_web/components/rail_days_test.exs, test/ontic_web/live/rail_flow_test.exs, test/ontic_web/live/live_rail_test.exs (the second line, the dock, no row before a first message) and test/ontic_web/live/settings_live_test.exs (the side nav and the preferences in all three places).

### 2026-12-11. The browser's own controls, one field on a 12-hour clock

- What went wrong: Alerts read "No alerts from 22:00 to 07:00" over fields reading "10:00 PM" and "07:00 AM", a schedule's time read "08:30 AM", five native selects stood over /tickets before any ticket, a project's Board tab drew three rows of filters over "No boards here yet", and a question's options were a stack of separate boxes with a shorter field under them.
- Rule: a time reads on the picked clock in a field as in a sentence; a list's filters are one row of chips, and none over a list with no source; options that answer one question share one box (State, Copy).
- Component: `<.time_field>`, `<.filter_bar>`, `<.picker>` and `<.choice_list>` in Controls.
- Check: the native_time and native_select rules of the controls lint (test/lint/controls_lint_test.exs); test/ontic_web/components/controls_test.exs renders each one in its states.

### 2026-12-11. Five type sizes inside 5 px, and buttons louder than titles

- What went wrong: 12, 13.5, 15, 16 and 17 px put rows, buttons, meta lines and titles within a pixel of each other, so a 15 px "Open the Handover tab" outranked the 13.5 px title it acted on; the focus ring looked the same on a 28 px button as on a page and squared off at a row's corners; and the effort menu said "XHigh".
- Rule: six sizes, each at least 1.1 times the last; a button never reads larger than its title; the ring stays in scale with its control; a label says the word (Tokens and the look, State, Copy).
- Component: fs-meta, fs-body and fs-lead in priv/look/tokens.json, `<.button>`, app.css's `:focus-visible` rules and `Ontic.Harness.Models.effort_label/1`.
- Check: test/ontic/look/scale_test.exs; the jargon rule of the copy lint (test/lint/copy_lint_test.exs).

### 2026-12-11. The phone hid the first model under the header

- What went wrong: the upward menu measured from the top of the viewport, under the sticky header. Codex put every generation in one list, and the composer took the same space even while the owner read.
- Rule: upward menus stop below the sticky header. Model and Effort open bottom sheets on the phone. Older models fold inside the picker. Scrolling down can fold an empty composer to one button, which opens and focuses the field in the same tap (Placement).
- Component: the .Overlay hook in `Surfaces` measures the header for menus and composer sheets. `ThreadComponents` uses the shared sheet, buttons and harness marks, and the composer hook owns the Message button's scroll and focus behavior.
- Check: `scripts/phone_check.sh` measures both sheets, checks the first model's tap target and exercises the dock at 390 px. `test/ontic_web/live/thread_switch_test.exs` checks that browsing keeps the session live and a pick applies the chosen model or effort.

### 2026-12-11. The composer review found picker and dock problems

- What went wrong: a tall menu overlapped a short window's header. The closed quota sheet kept the dock open, and a reply or an upward scroll could fold it. The phone's Older versions count ran into its label, profiles lost their domain tint, and the two heaviest effort marks blurred together.
- Rule: cap from the menu's anchor and fold the dock on the reader's downward scroll. Use a quiet badge in the Older versions disclosure and tagged check rows with quiet headroom under Profile. Ultra and Persistent keep the barbell's full height, with distinct shapes (Placement, Identity marks, Copy).
- Component: the Overlay and ComposerDock hooks, the phone model sheet's shared `<.disclosure_button>` and `<.profile_tag>`, and `<.effort_glyph>` in Controls.
- Check: `scripts/phone_check.sh` exercises a tall menu in a short desktop window and the phone dock with a closed quota sheet. `test/ontic_web/live/thread_switch_test.exs` checks the profile tag and folded count. `test/ontic_web/components/controls_test.exs` checks the effort marks.

### 2026-12-11. The browser's menu still opens on most lists

- What went wrong: right-click on a schedule, a waiting item or a search result opened the browser's menu.
- Rule: a list people scan opens a context menu in the shared order, with any keys beside their actions (Placement).
- Component: `<.row_menus>` and `Surfaces.ctx_groups/1` order the items, and `<.context_menu>` adds Annotate page below them.
- Check: the stream_rows_without_menu rule in test/lint/controls_lint_test.exs refuses a stream without a menu marker or a reason to skip one.

### 2026-12-11. Row menus covered their openers and night swatches crowded together

- What went wrong: a menu near the phone dock covered the button that opened it. The ring around an open row had square corners, and night swatches had less than 44 px each.
- Rule: a row's open ring follows its corner. If a menu flips, it clears the top of its opener. Night swatches wrap to keep a full phone tap target (State, Placement).
- Component: the open-row rule in app.css, the shared row menu and Overlay in Surfaces, and `LookComponents.night_swatches/1`.
- Check: test/ontic_web/components/surfaces_test.exs covers the shared context menu. scripts/phone_check.sh checks the swatch targets.

### 2026-12-13. Tool names crowded the screenshot

- What went wrong: Pen, Circle, Box and Arrow repeated what their icons showed. Fixing one mark meant drawing it again.
- Rule: Name each drawing tool with a tooltip and accessible label. Show handles on selection and omit them from the attachment.
- Component: `Surfaces.annotator/1` uses `Controls.segmented/1` with per-option tooltips.
- Check: test/ontic_web/live/page_snap_test.exs checks names and icons. test/browser/annotator.js exercises edits and history.

### 2026-12-15. Workers pushed the PM's chat down, and quiet rows lost their harness

- What went wrong: three ad-hoc workers stood above Ontic PM as rows of their own, each named by the first words of its prompt, so the chat they talk to slid down the rail. A quiet row drew its mark at 20 px, where the harness badge does not fit, so Yesterday and Earlier rows said nothing about their harness, and the rail could not grow past 296 px to show a long title.
- Rule: every thread row says its harness in one column at its right edge; a row's height says how much it needs a look; the rail's width is the owner's to drag (Identity marks, State). The separate Worker fleet pane this added was dropped on 2026-12-25.
- Component: `<.resize_handle>` in Surfaces, `<.harness_slot>`, `ShellComponents.replied?/1` and `row_meta/1`'s live fields.
- Check: test/ontic_web/components/surfaces_test.exs (the handle) and test/ontic_web/components/shell_components_test.exs (the harness slot on every row, Replied, and what a live row says).

### 2026-12-15. Workers hid who started them

- What went wrong: every worker picked a different icon. Machine tags looked like other metadata.
- Rule: only agents get distinct icons. Children share their parent's mark. A machine has a rack and a monospace name.
- Component: `Marks.agent_mark/1` draws the inherited mark. `Marks.instance_tag/1` draws the machine.
- Check: test/ontic/workers/queue_test.exs compares five children to their PM. test/ontic_web/components/marks_test.exs checks the machine's shape and contrast pair.

### 2026-12-15. The desktop dock took space from threads

- What went wrong: the places dock and Settings footer shortened both panes and New thread filled most of the header.
- Rule: put desktop navigation left of the resizable rail and group the header actions on the right.
- Component: OnticWeb.Rail uses ShellComponents.tab_item and Controls.icon_button in the toolbar.
- Check: test/ontic_web/live/live_rail_test.exs checks the shortcuts, order, accessible labels and compact header.

### 2026-12-16. Round 1 (waves 1–4). The keyboard hid the composer and moved the thread

- What went wrong: opening the keyboard pushed Send out of reach. New replies pulled readers away from older messages. Escape could stop a turn behind a menu.
- Rule: fit the dock to the visible viewport. Follow replies only at the end. Keep interrupted text available to restore. Escape closes the top layer first.
- Component: the shell tracks the visual viewport. ThreadScroll keeps the reader's place, Composer restores drafts and Overlay handles Escape.
- Check: `scripts/phone_check.sh --probes` checks keyboard movement, interrupted sends, reading position and Search focus.

### 2026-12-16. Round 2 (waves 5–8). Switching tasks on a phone lost the reader's place

- What went wrong: workers crowded out chats, drafts were hard to find and linked tickets lost the way back. One slow remote approval stalled other cards.
- Rule: keep thread actions in a fixed order. Separate Workers from Threads. Mark drafts only in their browser. Keep Back inside the sheet and lock only the pending card.
- Component: ThreadLive renders the header, Rail.Drafts marks local drafts and the Inspector remembers Evidence. ThreadLive.Home sends each remote decision asynchronously.
- Check: `scripts/phone_check.sh --probes` checks the header and Find, worker filters and drafts, sheet navigation and a second approval while the first waits.

### 2026-12-16. Round 3 (waves 9–11). Keep work in place on a phone

- What went wrong: range taps competed with text selection. Expanding a widget reset it. Changing pickers lost the caret, and closing setup lost the worker brief.
- Rule: keep the reader's place and preserve unfinished work.
  - **Diff.** Pin the filename and hunk controls. Use one phone gutter at most 44 px wide. Show a Read/Select toggle. Default to Read for native text selection. In Select, give each line a 44 px tap target for range selection. Keep two gutters on desktop and omit the toggle.
  - **Widget.** Expand the live iframe in place. Apply dialog semantics only while expanded so Back and Forward still work. Capture Escape to collapse the widget before the enclosing drawer closes.
  - **Attachments.** Reserve fixed slots for photos, files and quotes in one horizontal shelf. Show Preparing and errors in each slot. On removal, cancel any upload or decode in progress.
  - **Pickers and images.** Save and restore the textarea selection and scroll position synchronously within each picker tap, even when switching directly between Model and Effort. Let readers double-tap to zoom to 2×, pan with native scrolling and use Reset to return to fit.
  - **Worker setup.** Pin the header and keep Start and Discard above the bottom safe area. Save the brief in `sessionStorage` by domain and project. Keep focus local to each tab. If the saved repository disappears, ask for a choice before starting.
- Component: DiffDrawer handles range selection. WidgetFrame expands the live iframe. Composer owns the shelf and caret. WorkersLive owns setup and drafts.
- Check: `scripts/phone_check.sh --probes` runs the review, composer, viewer and worker checks alongside the earlier waves.

### 2026-12-16. Screenshot details crowded the owner's words

- What went wrong: a page address, viewport and markup read like part of the message.
- Rule: keep annotation comments and prose visible. Show the original details on request beside the image.
- Component: ThreadComponents.entry/1 uses the shared disclosure_button/1.
- Check: test/ontic_web/live/page_snap_test.exs checks the sent bubble and image. test/browser/phone/annotation.js opens and closes the details in history.

### 2026-12-17. Shorter threads went blank in WebKit after viewing a tall thread

- What went wrong: putting `min-h-full` on `#thread-col` inside the auto-row grid `#thread-cols` caused WebKit (`Ontic.app` and Safari) to resolve `#thread-col` against the tallest cached grid height after opening a long thread. Switching to a shorter thread left thousands of pixels of blank space below `#entries`, and scrolling to the bottom pushed the messages off the top of the screen while the rail and composer stayed visible.
- Rule: never put percentage minimum heights such as `min-h-full` on a grid item inside an auto-row CSS grid like `#thread-cols`. Keep `#thread-cols` as `grid flex-1 grid-cols-1` and `#thread-col` as `flex min-w-0 flex-col` so WebKit shrinks the lane cleanly between threads.
- Component: `OnticWeb.ThreadLive` (`#thread-cols` and `#thread-col`), matching `OnticWeb.ThreadLive.Remote`.
- Check: test/ontic_web/live/ui_trust_test.exs verifies the rendered `#thread-cols` and `#thread-col` classes on `ThreadLive` and refuses `min-h-full` on `#thread-col`.

### 2026-12-17. Blocked workers forced thread hopping, Work clipped at 360 px, and Ledger commands exploded

- What went wrong: delegated worker holds left the PM thread showing only a count above the composer while an old scrollback card spawned a competing floating pill pointing up to a card with no hold details or actions. Opening Inspector Work clipped the right half of worker cards at 360 px because its grids omitted `grid-cols-1`, long worker refs used `whitespace-nowrap`, and the five-stop track kept `shrink-0` on Merged. In Inspector Ledger, delegated holds hid which worker was blocked, mixed `line-clamp-3` with `block` (breaking clamping on multiline shell commands and pushing action buttons off screen), and drew `:tool` and `:ask` approvals as secondary Dismiss and Approve buttons instead of safe Deny and irreversible Approve or Allow once.
- Rule: unblock delegated worker holds in place from the PM thread's delegations bar, from worker cards in Inspector Work, Project Work and `/workers`, and from Inspector Ledger with worker attribution, condensed paths, and bounded command previews (never pairing `line-clamp-*` with `block`). Constrain narrow drawer grids with `grid-cols-1 min-w-0`, truncate long worker refs and show the compact track inside drawers only for a recorded PR, keep `worker_entry_card` free of `data-pill` / `data-status="pending"`, and pair `safe` Deny (and `Allow for session` when offered) with `intent={:irreversible}` Approve or Allow once.
- Component: `ThreadTrustComponents.delegations_bar/1` (`#delegations-queue`), `ThreadTrustComponents.inline_hold_strip/1`, `ThreadTrustComponents.worker_entry_card/1` (`compact: true`), `WorkerComponents.track/1` (`compact: true`), `WorkerComponents.worker_object/1`, and `ThreadTrustComponents.ledger_hold_card/1`.
- Check: test/ontic_web/live/ui_trust_test.exs verifies inline PM unblock actions, collapsed/expanded queue state, no scroll-up pill on `worker_entry_card`, Inspector Work `grid-cols-1` compact layout, and Ledger worker attribution and clamping; test/ontic_web/components/worker_components_test.exs checks the compact track; test/ontic_web/live/workers_live_test.exs approves and denies worker holds in place on `/workers`.

### 2026-12-17. Inline decision asks and routine proposals fell back to tool hold copy, and pilot chrome duplicated thread controls

- What went wrong: durable `:decision_ask` and `:routine_proposal` holds fell through `ObjectComponents.object/1` into `hold_object/1`, rendering "tried to run it" with plain Deny and Approve controls instead of decision choices or cadence and Approve routine, and answering a decision ask in `ThreadLive` did not sync the inline card to its receipt. Meanwhile the PM topic-split and `#pm-workspace` decision-reader pilot added duplicate Decisions buttons and `#pm-topic` / `Request work` chrome above the composer.
- Rule: every durable hold kind renders its own inline thread card with matching actions and updates to its settled receipt immediately on action; keep canonical PM chats free of duplicate `#pm-workspace` and `#pm-topic` pilot chrome while preserving direct deploy hold and resume owner instructions.
- Component: `ObjectComponents.decision_ask_object/1`, `ObjectComponents.routine_proposal_object/1`, `ThreadLive.handle_event("answer_decision_ask", ...)` (`sync_inline_hold/2`), and `ThreadTrustComponents.ledger_bar/1`.
- Check: test/ontic_web/live/ui_trust_test.exs verifies inline `:decision_ask` choice buttons and immediate receipt update, inline `:routine_proposal` cadence and `Approve routine`, and canonical PM `"hold the deploy"` / `"resume the deploy"` without `#pm-workspace`, `#pm-topic`, or `#pm-action`.

### 2026-12-18. Narrow drawer popovers clipped off screen and inherited centered empty-state text

- What went wrong: `WatchPrSheet` used `desk={:popover} width={:panel}` even when opened inside the 360 px `#thread-inspector` Ledger drawer or near the bottom of Project Work, pushing the form and its primary `Watch PR` submit button past the right viewport edge, clipping `Wake when` rows, and inheriting `text-center` from `<.empty_state>`. Meanwhile `#context-headroom-sheet` rendered inside a narrow `relative` wrapper on the composer toolbar instead of anchoring to `#composer-card`'s top edge, spilling off screen right and covering the input.
- Rule: any `layout-panel` form sheet opened inside a narrow 360 px drawer or tall form surface uses `<.sheet desk={:dialog}>` (centered desktop modal over a scrim, `text-left` body, and `detents={[:large]}` bottom sheet on 390 px); composer popovers anchor to a zero-size top-edge mark inside `#composer-card` with no narrow `relative` wrapper so `.Overlay`'s `follow` places them clear above the card and clamped inside the viewport (Placement).
- Component: `Surfaces.sheet/1` (`desk={:dialog}` and viewport-clamped `follow`), `PrComponents.watch_pr_sheet/1`, `WatchPrSheet`, and `ThreadTrustComponents.context_headroom/1`.
- Check: test/ontic_web/components/surfaces_test.exs checks `desk={:dialog}` classes and scrim; test/ontic_web/live/thread_continuity_test.exs checks `WatchPrSheet` dialog classes in Inspector Ledger and Project Work and `#context-headroom-anchor` placement.

### 2026-12-18. Blueprint icons defined outside `lib/ontic_web` vanished under Tailwind v4

- What went wrong: `Ontic.Agents.Blueprints` declared `icon: "hero-inbox-stack"` under `lib/ontic/`, which Tailwind v4 (`@import "tailwindcss" source(none)`) does not scan, so `.hero-inbox-stack` was never emitted and the Slack & Jira Monitor card showed an empty square.
- Rule: every Heroicon class name rendered dynamically from domain modules under `lib/ontic/` must also appear literally in a static lookup under `lib/ontic_web/` so Tailwind v4 always scans and emits its CSS rule (Tokens and the look, Component catalog).
- Component: `OnticWeb.AgentComponents` (`@blueprint_icons`) and `Ontic.Agents.Blueprints`.
- Check: test/ontic/agents/blueprints_test.exs scans `lib/ontic_web/` and verifies every blueprint's `icon` class appears literally there.

### 2026-12-18. Sticky save bars inside `#main` double-offset the phone tab bar

- What went wrong: `#new-agent-bar` added `max-desk:bottom-safe-tabbar` while sitting inside `#main`, which already ends above the phone tab bar, leaving the bar floating 79 px over form controls at 390 px.
- Rule: a `sticky bottom-0` save bar inside `#main` never adds `max-desk:bottom-safe-tabbar`; only fixed overlays positioned against the viewport (such as `#toasts`) apply `bottom-safe-tabbar` (Placement).
- Component: `OnticWeb.AgentLive` (`#new-agent-bar`).
- Check: test/ontic_web/live/agent_live_test.exs verifies `#new-agent-bar` keeps `sticky bottom-0` and omits `max-desk:bottom-safe-tabbar`.

### 2026-12-18. Fleet build drift was invisible, projects and agents could not be archived, and signal washes over raised lacked contrast registration

- What went wrong: `/peer/v1/snapshot` omitted running build SHA and active flows, leaving `/instances` and `#instance-menu` unable to flag hosts behind the current build; projects and agents had no `archived_at` lifecycle or Undo-backed UI archive; and `live-ink`, `turn-ink` and `stuck-ink` on `shelf` and over `*-wash` on `raised` had no registered 4.5:1 pair checks.
- Rule: expose safe build metadata (`sha`, `version`) and domain-filtered active flows in peer snapshots, draw peer lag as a calm `turn-ink` parity lamp (`Behind (<sha>)`, never red) alongside `Up to date` in `live-ink`, offer owner-only project and agent archiving with Undo toast and `Show archived` recovery while protecting seeded system agents, and register all signal ink pairs on `shelf` and `{:over, wash, "raised"}` in `Ontic.Look.Pairs` (Tokens and the look, State, Placement).
- Component: `OnticWeb.Peer.ReadController`, `Ontic.Fleet.Remote`, `OnticWeb.InstancesComponents`, `OnticWeb.Rail`, `Ontic.Projects`, `Ontic.Agents`, `OnticWeb.ProjectLive`, `OnticWeb.AgentLive`, and `Ontic.Look.Pairs`.
- Check: test/ontic/look/contrast_pairs_test.exs and test/ontic/look/presets_test.exs hold the registered signal pairs across all presets day and night; test/ontic_web/live/instances_parity_test.exs verifies peer SHA parity, remote flows, and `#instance-menu` cues; test/ontic/projects_archive_test.exs and test/ontic/agents_archive_test.exs verify owner-only archive, Undo, Restore, and protected system agents.

### 2026-12-18. Grid-child bars without `w-full min-w-0` clipped at 390 px and shrank off-edge at 1440 px

- What went wrong: `#delegations-bar` sat directly inside `#composer`'s `grid grid-cols-1` with `mx-auto max-w-(--o-layout-column)` and no `w-full min-w-0`, while its flow row placed a `shrink-0` mini-SVG beside title and action buttons. At 390 px the grid's `minmax(auto, 1fr)` track expanded to 459 px and clipped `Peek`, `Cancel`, `Inspect >`, and Hold `Approve` off screen; at 1440 px `mx-auto` centered a narrow strip inside the wider `#composer-card` column.
- Rule: every bar placed as a child of a `grid-cols-1` lane (such as `#delegations-bar` inside `#composer`) must carry `w-full min-w-0` so it fills the lane cleanly on desktop and never stretches past the viewport on phones; stack wide media and action rows vertically below `desk` (Placement).
- Component: `OnticWeb.Components.ThreadTrustComponents.delegations_bar/1` (`#delegations-bar`).
- Check: test/ontic_web/live/thread_cockpit_test.exs verifies `#delegations-bar` carries `w-full min-w-0`, stacks flow rows on `max-desk:`, omits duplicate flow `Inspect` buttons and duplicate stage labels, and renders `WorkerPeekDrawer` cleanly on idle workers with `ring: []`.

### 2026-12-19. Routine worker launches crowded the reply and composer

- What went wrong: a queued worker appeared twice and showed a path to merge before it had a PR. Watch confirmations and notifications repeated the same diagram. Reading a sent message took the reader away from chat.
- Rule: show routine work in header Activity. Show a single folded review queue for delegated requests. Use the worker state on each row. Show a PR track only when a PR exists. Keep one live diagram per repository and PR. Open sent text in place and give navigation its own action.
- Component: ThreadTrustComponents.inspector_work/1, WorkerPeekDrawer, SentMessage and PrComponents.inline_receipt/1.
- Check: the worker_pr_track controls lint rejects unconditional tracks. `test/ontic_web/live/thread_cockpit_test.exs`, `test/ontic_web/live/ui_trust_test.exs` and `test/ontic_web/live/messages_live_test.exs` cover Activity, approvals, live diagrams and sent text.

### 2026-12-19. The phone composer filled the screen and fought the keyboard

- What went wrong: on the owner's iPhone (393 pt, Safari, dark) the composer stacked four rows, the field, the model, the effort and the quota bar, about 200 pt before any text, because a long model name ("Orchestrator (Neon)") wrapped the switches and the quota took its own row. Jump to a turn and Session info stood beside the card as round buttons and narrowed it. With the keyboard open the header, the PR strip and the composer filled what Safari left and no transcript showed. "Enter queues for when this turn finishes, ⌥↑ edits queued" showed on a phone, which has neither key. In the Ontic PM chat the attachment chips ran past the card's edge and the workers panel sat between them and the card. Back and Forward took a whole row above the thread header.
- Rule: on the phone the card is two rows, the field with Send or Stop, then one tools row that never wraps, where the model's short name gives way first; nothing stands beside the card. A thread's header is one row: the shell's Back and Forward row stays off thread pages and the header's chevron opens Threads. A hint that names keys hides exactly where Return adds a line, by one test. While a touch keyboard is open, on a phone in either orientation, the conversation keeps the room: status strips step aside until it closes. Attachments sit on the card they go with (Placement, Copy).
- Component: `composer/1`'s `#composer-tools` and `#composer-above` and `quota_gauge/1` in ThreadComponents, More's `#turn-index-toggle` and `#thread-info`, and app.css's phone composer rows and `:root[data-keyboard-open]` rules.
- Check: test/ontic_web/live/thread_craft_test.exs finds the tools row, no `#turn-index-dock` or `#composer-context`, both in More, the key hints' `phone-keys:hidden` and its variant, the workers leading the phone dock and the keyboard rules in app.css; test/browser/composer_keys.js finds the Enter hint exactly where Enter sends, touch or not; test/browser/phone/wave7_inspector_sheets.js holds the return pill on the card's right edge; test/browser/phone/wave12_back_chevron.js taps the chevron after a drawer opens and closes and lands on /threads; test/browser/keyboard_viewport.js finds the strips gone while typing, portrait and landscape, and back after.

### 2026-12-19. Workers crowded the chat and the rail, and idle workers counted as active

- What went wrong: the PM's chat said "7 workers · active" when 2 ran. An idle worker, whose turn had ended, counted as active in the header, Activity and the PM's "8 workers" row, and kept its PM Working. A PR-open worker read "160 min" because its clock counted from its session's start. The rail listed every worker as a two-line row inside its PM's group and again in the Worker fleet. Activity rows had no way to Peek or go to the thread without opening the card, and Peek named this machine for a local worker.
- Rule: active means working or waiting on the owner, the same on every count. An idle worker stays listed after the active ones and reads PR open, Merged or Idle, with no clock. A clock counts time in the current state. In the rail, two or more working or idle workers in a group fold into one line while waiting and stuck ones keep their rows. Activity rows end in fixed columns: harness, Peek (an eye) and Go (an arrow). A machine tag shows only for another machine (State).
- Component: `OnticWeb.ThreadGuard.active_worker?/1`, `OnticWeb.WorkerComponents.idle_word/1`, `OnticWeb.Rail.worker_fold/1` and `ThreadTrustComponents.inspector_work/1`.
- Check: test/ontic_web/live/thread_cockpit_test.exs (the Activity count, the Idle section, Peek and Go), test/ontic_web/components/rail_groups_test.exs (the group fold), test/ontic/agents/presence_threads_test.exs (the PM's delegated count) and test/ontic_web/components/worker_components_test.exs (the turn clock and the idle words).

### 2026-12-19. The phone UI read as a squeezed desktop

- What went wrong: the owner called the phone UI unacceptable. A Back and Forward row sat on top of 58 of 61 screens, and on list pages it stayed pinned while the title scrolled away under it. The chat header took four lines (the name, "Off", a guard line cut mid-word, a Run free pill), 97 px before the first message, and jumped 44 px when the keyboard opened. Home's header held five controls and cut its title to "Chief…". Only the bottom inset was padded, iOS drew its grey tap flash and long-press callouts on every control, list rows showed no press, a progress line flashed on every navigation over 120 ms, and a launch from the home screen at night likely flashed white from the manifest's fixed #FFFFFF.
- Rule: Phone shell. One opaque 52 px bar per page that sticks to the top, Back named for where it goes, large titles only on tab roots, a one-row thread header with at most three controls and its status in Inspector Context, all four safe areas, no web tells, and a manifest drawn from the look.
- Component: `ShellComponents.page_bar/1` (drawn by `page_head/1`, `project_head/1` and /threads) and the top stack's status-bar pad in Layouts.app; `thread_header/1` and thread More's #thread-more-search and Usage row; `ThreadContextComponents.inspector_context/1`'s #context-thread-status; app.css's `pt-safe`, `px-safe`, `px-safe-tabbar` and touch rules; `OnticWeb.ManifestController` and `Ontic.Look.night_canvas/0`.
- Check: test/ontic_web/live/shell_test.exs finds each page's bar and its named Back, and no #phone-history; test/ontic_web/live/thread_live_test.exs finds the thread's Back with no history stepping and Search in More; test/ontic_web/live/thread_cockpit_test.exs finds the pill in Context; test/ontic_web/controllers/manifest_controller_test.exs reads the manifest's id, display, night colors and every icon at its declared size; scripts/phone_check.sh fails a phone route that shows a Back or Forward control or whose bar is not 52 px tall.

### 2026-12-19. Phone sheets hid the chat, waited on the server and a swipe back left the page

- What went wrong: Inspector opened near 82 percent of the phone under its own "Inspector" row with a Close, so the conversation it describes was gone, and it had no medium detent. It opened only after a round trip, while thread More opened at once. Peek stacked a second sheet with its own scrim over Inspector. No sheet owned a history entry, so a swipe back with Inspector open left the thread. Pickers opened desk dropdowns under their trigger.
- Rule: Phone sheets. Inspector opens on the tap at 64 percent with its tabs as its head and drags to 92. A worker and its Peek push inside the sheet with Back. Every phone sheet owns a history entry, and a picker is a fit sheet of 44 px rows with a check on the current value.
- Component: `Surfaces.sheet/1`'s `preopen`, `stand_in` and `stacked` and its .Overlay hook's history entries, cancelled stand-ins and `data-sheet-step` entries; `OnticWeb.Inspector.opening/1`, Inspector's stand-in; `OnticWeb.Inspector.tabs/1`'s `phone_tabs_only` and `back`; `WorkerPeekDrawer.drawer/1`'s `pushed`; `Controls.picker/1`'s phone sheet; app.css's preopen rules and `max-h-fit-sheet`.
- Check: test/ontic_web/live/thread_cockpit_test.exs finds Inspector's stand-in closed with the loading target on Activity, its detents, the worker's Back row and the pushed Peek with one scrim; test/ontic_web/components/surfaces_test.exs and controls_test.exs render a preopen and a stacked sheet and the picker's fit sheet; test/browser/phone/wave13_sheets.js finds Inspector shown before the reply at 64 percent, and the back gesture closing it, then Peek, on the thread.

### 2026-12-19. Phone lists read as stacks of cards

- What went wrong: on the phone /workers drew each worker as a card about 350 px tall, so 1.3 workers fit on a screen, under a full-width Start a worker button. Tickets stacked New ticket, a board switcher and Sync board above the list, so the first ticket started 46% down the screen, and a ticket opened on a four-line title and five buttons. Projects opened on Refresh and New project, and a project's page on three full-width buttons. Settings, project rows and Home's Waiting on you drew cards inside cards, and the limits read "1–2,147,483,647".
- Rule: Phone rows. One add action as an icon in the bar, flat rows with one meta line and one trailing slot, cards only for objects they act on, content before buttons on detail pages, 48 px fields, ranges in words.
- Component: `ShellComponents.page_head/1`'s `bar` slot and `object_title`; `WorkerComponents.worker_object/1`'s phone row and `worker_meta`; `ProjectComponents.project_row/1`, `repo_row/1` and `project_head/1`; `TicketComponents.ticket_row/1`, `board_actions/1` and `ticket_editor/1`; `CoreComponents.input/1` and `Controls.picker/1` at 48 px.
- Check: test/ontic_web/components/worker_components_test.exs finds the phone row's meta line, Row actions and the desk-only parts, and the card kept inside a thread; test/ontic_web/components/shell_components_test.exs finds the bar's add action and the actions kept on the desk; test/ontic_web/live/shell_test.exs finds the bar's add action on /workers, /projects and /tickets; test/ontic_web/live/settings_live_test.exs reads every range in words.

### 2026-12-21. Finished workers stayed stuck and nothing could clear them

- What went wrong: six workers whose work had merged two days before still read Stuck in the Worker fleet, because their sessions had crashed or hit a quota. They offered Retry and Diagnose but no way to say the work was done, and Stop answered "is not running."
- Rule: a red row the owner cannot act on is noise. Whatever draws a stuck worker offers Dismiss, small and never the primary. It marks the worker stopped, takes it out of the rail and Activity, and keeps its history on /workers (State).
- Component: `WorkerComponents.dismissable?/1`, which every one of those places asks, `Ontic.Workers.dismiss/2`, which never ends a worker that runs again, and `Ontic.Agents.Presence.of_worker/3`, which also reads a merged worker off.
- Check: test/ontic_web/live/row_menus_test.exs dismisses from Row actions and from the rail row's menu, test/ontic_web/live/workers_live_test.exs from Turns that ended early and from the worker's open thread, test/ontic_web/live/thread_cockpit_test.exs from its Peek, and test/ontic/workers/dismiss_test.exs finds the worker gone from the rail and back once a resumed session crashes.

### 2026-12-21. Clearing Waiting on you threw the page to the middle or the end

- What went wrong: on Chief of Staff, Thumbs up and Mark handled moved the page down by thousands of pixels, into Your agents or the chat, and scrolling up to Waiting on you snapped back to the messages. The scroll hook only ever held a message, and Home sits above the messages. It also measured in beforeUpdate, when the reset of the waiting stream had already emptied the list, so it took the whole list for growth. Scrolling up past Show earlier loaded a page of messages between the owner and Home.
- Rule: a patch never moves what they read. Hold the row under the header, in whichever part of the page it is, and measure it before the patch (`ontic:patch`), never in beforeUpdate on a page with a stream that resets. Load more on scroll only where nothing sits above the list (Threads and prose).
- Component: `OnticWeb.ThreadLive`'s `.ThreadScroll` hook (`visibleAnchor()`, `homeAnchor()`, `restore()`) and `onPatchStart` in assets/js/app.js.
- Check: test/browser/phone/wave14_home_place.js clears short rows, a middle row, a tall note, the page's last row at 1440 and 390 px, goes to the chief's thread and back, and finds each place kept; test/ontic_web/live/thread_v4_perf_and_continuity_test.exs holds the hook to the measure before the patch.

### 2026-12-25. The sidebar was a wall of old work, and the machines were invisible

- What went wrong: the rail listed every thread it knew by day, so a few live ones sat among dozens nobody had touched for a week. Workers had a pane of their own under a drag handle, which split one question (what needs me?) in two. Clearing a row took a right click and a menu. Nothing said which machine was busy, though agents ran on several.
- Rule: the rail opens on an inbox: what needs the owner, what runs, what is recent, then counts for the rest. Every row that can be cleared clears in one click from the row. The machines show their load above the list and filter it (Identity marks).
- Component: `OnticWeb.Rail.list/2` with `view` and `machine`, `put_away/1`, `OnticWeb.RailTriage`, `OnticWeb.MachineStrip` and app.css's `.o-triage-row`.
- Check: test/ontic_web/live/rail_inbox_test.exs (the inbox and All, the put-away lines, the strip and its filter, each row action), test/ontic_web/components/rail_groups_test.exs (a lone group draws as its row) and test/ontic_web/live/threads_live_test.exs (the same on the phone).

### 2026-12-28. Projects jumped up the sidebar from under the pointer

- What went wrong: Projects was the last section of the one list. A tap on a project's funnel left the list above it with one row or none, so the row they had just tapped shot up the sidebar.
- Rule: what they tap to filter a list never stands below that list in the same scroll. Give it a pane whose height comes from the whole rail (Placement).
- Component: `Rail`'s `projects_pane/1`, `<.resize_handle axis={:y}>` in Surfaces, the `.KeepScroll` hook, assets/js/boot.js and app.css's `#rail-projects`.
- Check: test/browser/phone/wave19_rail_split.js reads the top of Projects in every frame through the filter, a page change and a reload.

### 2026-12-28. The strip beside a long thread was a wall of ticks

- What went wrong: the turn spine drew a tick for every message of an agent, a worker and a watch too, up to 80, over the whole height. In a PM's thread nearly all are such messages, so 80 equal ticks said nothing.
- Rule: a map beside the text shows what the owner did, near the place they read, and gets coarser with distance. It has one small size for every length, says in a number how much more there is, and opens under the pointer (Threads and prose).
- Component: `ThreadComponents.thread_rail/1` with the `.ThreadRail` hook (`ruler()`, `place()`, `draw()`), app.css's `.o-rail` and `OnticWeb.ThreadLive.Thread.earlier_turns/3`.
- Check: test/ontic_web/live/thread_rail_test.exs holds what the server sends and what the hook may read; test/ontic_web/live/thread_rail.browser.js counts the marks of 5, 80 and 500 turns, opens turns by the pointer and reads that the thread keeps its place.

### 2027-01-02. What runs stood twice beside an open thread
- What went wrong: the thread drew a row for each running helper and subagent under its last message, and the workbench's Lineage listed the same ones.
- Rule: what a thread started and still runs stands in Lineage, never in a row under the messages. A subagent's transcript opens from its unfolded row there. On the phone the workbench waits under the transcript. This replaces the waiting row of 2026-12-07.
- Component: `OnticWeb.ThreadLineage` and `ThreadComponents.subagent_drawer/1`.
- Check: test/ontic_web/live/thread_subagents_test.exs, thread_helpers_test.exs and remote_thread_live_test.exs find no row in the thread; test/browser/phone/wave39_lineage.js opens the transcript at three widths.
