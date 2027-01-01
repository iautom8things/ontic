# Look as data: token store, write checks and live delivery

Ontic's look is data. Every color, font, size, space step, radius, shadow,
duration, kind tint, harness color and agent hue is one of 221 typed `--o-` tokens kept in
Postgres as immutable versions written through the ledger and cached in
`persistent_term`. `Ontic.Look.set/4` takes an `expected_version`, so two
writers cannot clobber each other. Every value passes its type's grammar. A value outside
its token's bounds, text below 4.5:1 on its surfaces, and agent hues that crowd
each other or a kind tint commit anyway and come back as warnings on the change
card, naming the token or the pair, because the safe scope, `?look=default` and
one-tap Undo already cover a broken look (the owner's friction ruling,
2026-12-04). `Ontic.Look.Pairs` declares every color pair with its floor
(text 4.5:1; control edges, switch tracks, marks and dots 3:1; floating
fills opaque; hue gaps), and every set, Undo and Restore warns of each pair
it leaves under its floor. Undo
of vN reverts only tokens that still hold vN's values, and Restore walks back
as a new version. Each LiveView renders one style element that the `look`
topic updates on every open page within 5 seconds of the commit. `?look=default`,
a seed-scoped recovery link and the seed-only `--o-safe-*` scope keep a way
back from a bad look, and `ontic.lint.literals` keeps literal colors and
bracket values out of the code. docs/design/STYLE.md is the style guide every
UI change reads first; `ontic.lint.controls` refuses the hand-rolled
controls it names, and docs/design/LESSONS.md keeps each of the owner's UI
nits tied to a rule, a component and a check (stage DS).

Intent: The owner asks an agent to change how the page looks and every open page
shows it live, with Undo and History, without a release or a deploy (spec:
"The page's look is data, not code"; operator job step 8, target 3 and
tripwire 4). Stages S0 (S0d), A0, A2, A3b, B2 and X advance it.

```spec-meta
id: ontic.look
kind: module
status: draft
summary: "The look is 221 typed --o- tokens stored as immutable versions through the ledger and cached in persistent_term. Look.set/4 takes expected_version and refuses a stale one; every value passes its type's grammar, and a value outside its bounds or a declared color pair under its floor (Ontic.Look.Pairs: text 4.5:1, non-text 3:1, floating fills opaque, agent hues 0.08 apart and 0.06 from kind tints and harness colors) or a break in the thread's rhythm (Ontic.Look.Rhythm) commits with warnings, returned by every set, Undo and Restore and listed on the change card. Undo of vN reverts only tokens still holding vN's values and otherwise refuses with the version to undo first; Restore writes a new version, and Restore to v1 from any version yields the seed. Every LiveView renders one style element that updates on every open page within 5 seconds of the commit with no deploy; ?look=default and a seed-scoped link recover a broken look, and Undo, Restore and decision controls render on the seed-only --o-safe-* scope. ontic.lint.literals refuses literal colors and Tailwind bracket values outside priv/look and the safe-scope file and literal gaps in thread prose, ontic.lint.controls refuses the hand-rolled controls docs/design/STYLE.md names, rule by rule, and the guide's Lessons log names only checks that exist."
surface:
  - "lib/ontic/look.ex"
  - "lib/ontic/look/version.ex"
  - "priv/repo/migrations/20261212011530_coalesce_look_preset_revisions.exs"
  - "priv/look/presets.json"
  - "lib/ontic/look/css.ex"
  - "lib/ontic/look/cache.ex"
  - "lib/ontic_web/live/look_live.ex"
  - "lib/ontic_web/live/hooks/look.ex"
  - "lib/mix/tasks/ontic.lint.literals.ex"
  - "lib/ontic/look/pairs.ex"
  - "lib/ontic/look/rhythm.ex"
  - "lib/mix/tasks/ontic.lint.controls.ex"
  - "lib/ontic/look/presets.ex"
  - "lib/ontic_web/components/look_components.ex"
  - "lib/ontic/ledger/listener.ex"
decisions:
  - ontic.decision.look_as_data
  - ontic.decision.ledger_transact
  - ontic.decision.split_endpoints
  - ontic.decision.test_tiers
  - ontic.decision.friction_floor
```

```spec-requirements
- id: ontic.look.req.seed
  priority: must
  statement: "priv/look holds the seed: 221 tokens in six groups (color 90, type 30, space 71, motion 14, kinds 6, agents 10), each with a name, a group, a type (color, dimension, number, duration, cubic_bezier, font_family or shadow) and either a light and a dark value or one shared value. Every seed value passes its type's grammar and raises no bounds, contrast or hue-gap warning, and v1 of the store (`Ontic.Look.tokens/0` at `Ontic.Look.version/0` 1) holds exactly the seed values."
- id: ontic.look.req.value_grammar
  priority: must
  statement: "Ontic.Look.set/4 refuses a change unless each value matches its token's type grammar: color as hex, rgb(), rgba() or oklch(); dimension as a number with px, rem, em, ch or %, as 0, or as the closed form calc(var(--o-spacing) * N); number as a plain number or a percentage; duration in ms or s; cubic_bezier as cubic-bezier() with four numbers; font_family as letters, digits, spaces, hyphens, commas and quotes; shadow as none or a shadow built from those parts. A value holding a semicolon, a brace, <, >, @, a backslash, url( or /* is refused whatever its type, and so is a change naming a token the store does not have, and an entry that is not a map with a token and its values, even beside a valid change for the same token. A refused call returns each failing token with its reason and writes no token, version or change; `Ontic.Look.validate/1` gives the same answer without writing."
- id: ontic.look.req.value_bounds
  priority: must
  statement: "Every dimension and number token carries a minimum and a maximum in the store. Ontic.Look.set/4 commits a value outside them and returns a warning naming the token, the value and the bound it crossed, and the change card shows that warning."
- id: ontic.look.req.safe_tokens_seed_only
  priority: must
  statement: "The six safe tokens (safe-ink, safe-canvas, safe-wash, safe-wash-hover, and safe-turn and safe-on-turn, the fill and text of an irreversible call) are locked; a migration adds the last two to a store made before they joined. Ontic.Look.set/4 refuses any change naming one, saying it is locked so no look change can hide Undo or Approve, and writes nothing. Their values compile from the seed at build time into the --o-safe-* variables (`Ontic.Look.CSS.safe_block/0`, which starts every compiled CSS), byte-identical in the rendered CSS of every version."
- id: ontic.look.req.expected_version
  priority: must
  statement: "Ontic.Look.set/4, Ontic.Look.undo and Ontic.Look.restore each take the expected_version the caller last saw. When it differs from the current version, the call returns a stale error naming the current version and writes nothing."
- id: ontic.look.req.ledgered_versions
  priority: must
  statement: "Every committed look write (a set, an Undo or a Restore) runs in one Ontic.Ledger.transact/3 change attributed to its actor, updates the touched look_tokens rows and inserts a look_versions row numbered one above the previous version or appends an immutable look_preset_revisions row to the newest preset version, holding who, what, the ask and the route it came by (given with atom or string keys, as a JSON body sends them) and a diff of {token, light: [from, to], dark: [from, to]} or {token, value: [from, to]}. Each from is the value the token held at the start of that version. In a revision the diff covers the first pick through the latest, and History, Undo and Restore use the latest revision for the version number. change_rows keep each touched token's old row, look_versions refuses UPDATE and DELETE, and no write removes or edits an earlier version. The owner's versions hold who `owner`. One an older release recorded under the owner's old tag reads as `owner` too, so History draws it as You with the owner's mark and a later preset coalesces with it (ontic.access.req.owner_spellings)."
- id: ontic.look.req.contrast_check
  priority: must
  statement: "Ontic.Look.set/4, Ontic.Look.undo and Ontic.Look.restore each commit a write that leaves a declared pair (`Ontic.Look.Pairs.all/0`) reading a token the write changed under its floor in either theme, and return each such pair as a warning with its check (contrast or opaque), theme, measured ratio or alpha and floor, next to the bounds warnings. look.set_tokens's answer and change card list the same warnings. A floor never refuses a write (the owner's friction ruling, 2026-12-04)."
- id: ontic.look.req.hue_gap_check
  priority: must
  statement: "look.set_tokens commits a change that, in either theme, puts two agent hues (agent-1 to agent-8) closer than OKLab distance 0.08, or an agent hue, a harness color or a kind tint closer than 0.06 to another of them (kind tints to each other excepted), and its answer and the change card list each such pair with its theme and distance as a warning."
- id: ontic.look.req.undo_scoped
  priority: must
  statement: "Ontic.Look.undo of vN commits a new version that sets every token vN changed back to its from value, and does so only when each of those tokens still holds the value vN set. When a later version changed any of those values (the same token in the same theme), it returns {:error, {:changed_by, M}}, where vM is the latest such version that still stands (an Undo and the version it undid cancel out, so neither counts), with the message 'vM changed some of the same values after vN. Undo vM first, or restore vN-1 to go back to before vN.' from `Ontic.Look.message/2`, writes nothing, and never writes an older value over a newer one. An Undo stores its what as 'Undid vN' and a Restore as 'Restored vN', or 'Restored the starting look' for v1, with no nested colons."
- id: ontic.look.req.restore
  priority: must
  statement: "Ontic.Look.restore/2 to vN commits a new version whose diff walks every token changed after vN back to its value as of vN, and leaves the rows of earlier versions as they were. Restore to v1 sets the live tokens to the current seed in both themes, including when an older version records a value from before a seed migration."
- id: ontic.look.req.cache_and_broadcast
  priority: must
  statement: "Ontic.Look.Cache serves the compiled CSS of the newest committed version from persistent_term (`current/0`). When the app commits a look write, `Ontic.Ledger.Listener` refreshes the cache (`refresh/0`) and broadcasts {:look_changed, n, who, what} on the look topic once. A look write that rolls back leaves the cache as it was and broadcasts nothing."
- id: ontic.look.req.css_compile
  priority: must
  statement: "Ontic.Look.CSS.compile/1 emits --o-<name>:<value>; for every token: light and shared values on :root, dark values inside @media (prefers-color-scheme: dark) for :root:not([data-theme=light]), and dark values again on :root[data-theme=dark]. Rendered into a style element, the output keeps every character as compiled, so font-sans keeps its double quotes and never shows &quot;."
- id: ontic.look.req.live_style_element
  priority: must
  statement: "Every LiveView in the :ontic live_session renders exactly one style#ontic-look holding the current compiled CSS, after the root layout's style#ontic-look-boot that paints first. A look_changed broadcast re-renders style#ontic-look on every connected LiveView with the new version's CSS, with no page reload."
- id: ontic.look.req.five_second_delivery
  priority: must
  statement: "A committed look change shows on every open page, on a desktop browser and on Safari on the phone, within 5 seconds of its commit, with no release, restart or deploy: the release sha that /healthz reports does not change. The clock starts at the commit; for a change asked in chat, ask-to-commit time is recorded and not gated."
- id: ontic.look.req.tailwind_mapping
  priority: must
  statement: "assets/css/app.css maps Tailwind v4's colors, radii, type and --spacing to --o- variables through @theme inline and sets --color-*: initial. Utilities such as bg-canvas, rounded-obj and p-3 read runtime token values, a stock palette class such as bg-red-500 yields no color, and a change to the spacing token rescales every space step on open pages without an asset rebuild."
- id: ontic.look.req.default_look_recovery
  priority: must
  statement: "Loading any page with ?look=default renders the seed values for that load, keeps rendering the seed after look_changed broadcasts, writes no version, and shows a banner drawn on --o-safe-* with a link to the same page without the flag. The Look page, under its Night look section, and the shortcuts sheet carry an 'Open this page in the starting look' link, drawn on --o-safe-*, that opens the current page with ?look=default, so the owner can restore a version from a page they can read."
- id: ontic.look.req.safe_scope_controls
  priority: must
  statement: "The look toast and its Undo control, Restore on /look, the ?look=default banner, the recovery link, and every decision control and risk mark draw their colors only from --o-safe-* variables, so no committed version changes how they render."
- id: ontic.look.req.undo_toast
  priority: must
  statement: "On a look_changed broadcast, every open page shows a toast naming who changed what, with Undo: the actor by name (an agent's name from its row, never its id; You, Ops, Ontic or the backfill), then 'changed the look: <what>', 'undid <the undone change's what>', 'restored the look to vN' or 'restored the starting look' (`OnticWeb.Live.Look.who/1` and `did/2`); the version number stays on Undo. Undo calls Ontic.Look.undo for that version, passing the version the page holds as expected_version, commits a new version and reads 'Undid vN.'. The toast stays until dismissed in the thread that asked for the change and hides 30 seconds (`OnticWeb.Live.Look.toast_ms/0`) after it appears on every other page."
- id: ontic.look.req.look_page
  priority: must
  statement: "History names an agent recorded by slug or by UUID in either letter case. /look renders, read only, every token group with live swatches and both theme values, the kind glyphs, the agent palette and the twelve silhouettes, and History with each version's who, ask and token diffs. It offers Undo on the newest version and Restore on older ones, its 'Ask the chief of staff' link navigates to /chat/chief-of-staff and shows only while that agent exists and is not archived, and it has no hand editor, ask box or contrast readout. Wherever a version's change card renders, a version whose tokens a later version vM changed reads 'Replaced by vM' with Undo off, and reads 'In effect' with Undo back once vM is undone. v1 reads 'Starting look' in place of its who and stored what, with no seed, build or file name, and since it set every token it reads 'Replaced by vM' while a later version's value stands and 'In effect' once the look is back at its values. Each row's change reads `Ontic.Look.title/1`, so an Undo reads 'Undid vN' and a Restore 'Restored vN' whatever its stored what says, and no row names the tool, route or path that wrote it. Each token's use line reads the seed's, so wording fixed in priv/look/tokens.json shows without touching the store. The page head has no description under its title. The disconnected page keeps the cached style. The connected page leads with the preset picker and a live preview. Every value starts closed and opens the six groups with search by name, use or value. History stays outside Every value. `Ontic.Look.replaced_by/2` answers which vM, if any, for a list of versions without writing. It can reuse the loaded tokens and newest history. `OnticWeb.LookLive.status/1` words the result. A unitless line height previews as a bar that many 1em tall, and a duration bar stops at 56 px."
- id: ontic.look.req.ops_endpoint
  priority: must
  statement: "POST /ops/look on the agent endpoint at 127.0.0.1:4849, carrying the bearer from ~/.config/ontic/ops.key, calls Ontic.Look.set/4 as {:system, :ops} and returns the new version. A request without a valid bearer gets 401 and writes nothing, and the browser endpoint at 127.0.0.1:4848 refuses /ops/look."
- id: ontic.look.req.tool_grant
  priority: must
  statement: "look.tokens, which returns the current version and every token with its type and values, is listed for every agent session. look.set_tokens is listed only for sessions whose agent definition grants it, which the chief of staff's does by default, and a call from an ungranted session is refused and writes nothing. A committed set_tokens change is attributed to {:agent, agent_id, session_id, turn} and returns a change card with Undo and any warnings; a call refused for its grammar returns the failing tokens and says nothing changed, and a call whose secret screen is cut short twice commits no version and says to try again. An agent's change that adds the grant to a definition, its own included, saves at once and reaches the owner as an agent_changed item with Restore."
- id: ontic.look.req.lint_literals
  priority: must
  statement: "mix ontic.lint.literals exits nonzero, naming the file and line, for any hex color, CSS color function (rgb(), rgba(), hsl(), hsla(), hwb(), lab(), lch(), oklab() or oklch()) or Tailwind bracket value in lib/**/*.ex, lib/**/*.heex or assets/css/**/*.css outside priv/look/ and the safe-scope file (assets/css/safe.css), except the bracket lengths on its allowlist (1px hairlines and the 1.5px, 2px and 3px ring widths and optical gaps). It exits 0 on a tree without them, --root DIR lints another tree, and mix precommit runs it."
- id: ontic.look.req.prose_rhythm
  priority: must
  statement: "The seed holds the thread's prose tokens: fs-prose 17px with lh-prose 27px on the desk and lh-prose-phone 26px, fs-code .88em, fs-code-block 14px with lh-code-block 21px, measure 44em, ref-fill (a reference's fill, ink on it at 4.5:1 over canvas) and the gaps gap-item 8px, gap-para 14px (gap-para-phone 12px), gap-head 28px, gap-head-after 8px, gap-block 20px (gap-block-phone 16px) and gap-turn 40px (gap-turn-phone 32px), each bounded 0 to 160px. `Ontic.Look.Rhythm.check/2` warns, naming its rule and tokens, when a write leaves the gaps out of order on a width (item &lt; para &lt; block &lt; turn), a turn under 2.5 paragraph gaps, the gap above a heading under twice the gap below it, prose leading under 1.5 times its size, prose under 16px, or a measure that is not in em or runs past 100 characters (em / 0.444); the warning comes back with the set, Undo and Restore like the bounds and pair warnings, and the seed raises none. A migration inserts the fifteen tokens into a store made before they joined and moves measure and fs-code off their old seed values (66ch, .85em) only where the store still holds them."
- id: ontic.look.req.prose_literal_gap
  priority: must
  statement: "mix ontic.lint.literals also refuses, as prose_literal_gap, a vertical margin, gap or row-gap in an app.css rule whose selector holds .md-prose or #entries unless it is 0, auto or reads a --o-gap- token, and a vertical margin or space-y utility (m, mt, mb, my, space-y) on a tag carrying data-entry= unless it reads a --o-gap- token. Each finding names the file, the line, the rule and the value; sideways margins and column gaps pass, and the repo's own tree passes."
- id: ontic.look.req.has_any_element
  priority: must
  statement: "mix ontic.lint.literals also refuses, as has_any_element, an app.css rule with :has() that any element could match, since Chromium then restyles a large part of the page whenever an element comes or goes. The part that carries :has() and the last part of the rule each name a class, an id, an attribute or a tag outside :is() and :where(), and the first is not html, body or a bare :root. Nested rules and custom variants are read with the rules around them, and the finding names the file, the line and the rule. mix ontic.lint.controls refuses group-has-* and peer-has-* classes, which Tailwind writes in that form. A :has() that looks along later siblings, :has(~ ...), is refused as has_later_siblings, since WebKit then pays for every element that comes or goes beside it."
- id: ontic.look.req.pair_floors
  priority: must
  statement: "Ontic.Look.Pairs declares every color pair the look draws, each with its kind and floor: text at 4.5:1 (ink, ink-2 and graphite on canvas, shelf, raised, tray and well; turn-ink, live-ink and stuck-ink on canvas, raised and their washes; on-turn on turn; on-bubble on bubble; the harness colors and the four space tints on canvas, shelf, raised and well; the colors app.css derives, with ink on a hovered and a pressed button over the five surfaces; canvas on ink, the lit segment's and the current tab's text and dot; canvas on live-ink and stuck-ink, a graded segment lit right or wrong; the safe set), non-text at 3:1 (annotate on its canvas halo, edge on the five surfaces; switch-on and switch-edge on canvas, shelf and raised; knob on switch-on; focus and icon on the five surfaces; mark, live and stuck on canvas, shelf and raised; the kind tints on canvas and raised; the current tab's ink pill on the tab bar, glass over canvas; live-ink and stuck-ink on well, a graded segment's fill on its track), floating fills opaque (canvas, shelf, raised, safe-ink), and the hue gaps. Every seed color token is in a pair or in `Ontic.Look.Pairs.decoration/0` with its reason, app.css derives each color `Ontic.Look.Pairs.derived/0` names with the same expression, and in the seed every pair keeps its floor in light and dark; a failing run lists every pair under its floor. The six syn-* syntax colors each keep 4.5:1 on well in both themes. A terminal's six term-* colors each keep 4.5:1 on shelf by day and in every night preset."
- id: ontic.look.req.edge_and_harness_tokens
  priority: must
  statement: "The seed holds edge, the 3:1 control boundary that fields, selects, quiet buttons and radio cards move to from line-strong in B2 and B4 (fields, selects and bordered buttons draw it since B2; radio cards follow in B4), and harness-claude, harness-codex, harness-antigravity and harness-grok, each a color token with a light and a dark value. app.css maps --color-edge and each --color-harness-<key> to its token and holds no custom property of its own for them, so a look change reaches them live. A migration inserts the five into a store made before they joined."
- id: ontic.look.req.type_scale
  priority: must
  statement: "The seed's type sizes, outside the thread's prose and code, are six: fs-caption 12px, fs-meta 14px, fs-body 16px, fs-lead 20px, fs-title 24px and fs-large 32px, each at least 1.1 times the one before it, so a row, a button and a title never land a pixel apart. fs-prose and lh-prose stay 17px and 27px. Row titles and object titles read at fs-body, an object's semibold, and a button of every size but lg reads at fs-meta semibold, so no button is louder than the title it acts on. The focus ring sits 2 px out, 1 px on a control at control-sm or under, and a focused row with no radius of its own takes radius-md, so the ring follows a rounded corner."
- id: ontic.look.req.lint_controls
  priority: must
  statement: "mix ontic.lint.controls reads lib/ontic_web/**/*.ex and *.heex and holds the rule set of docs/design/STYLE.md's checks. Each rule has an id, a pattern, the files allowed to hold it, the component to use instead and a switch. A pattern's scope is the whole tag it sits in, across lines and HEEx expressions (a > inside {...} or a string never ends a tag), or its line outside any tag; a rule may require (with) or forbid (unless) a second pattern in that scope, and an across pattern runs over the whole file. An on rule fails the run, naming the file, the line and the rule; an off rule names the batch that turns it on and runs only with --only <rule> or --all. On: role_switch, native_select (a native select outside CoreComponents), native_time (type=\"time\" anywhere), harness_label, glyphs_pick, agent_icon, state_words, sparkles, icon_only_button, button_by_hand, hit_override, focus_outline_none, button_color_class, hover_without_enabled, safe_button, spinner_by_hand, uppercase, turn_as_text, alpha_fill_floating, toast_undo_copy, current_by_hand (a current or selected state drawn as a conditional surface fill, a faint ring or a text color alone, outside ShellComponents and Controls), toasts_fixed_bottom, popover_width (a desk popover `<.sheet>` that holds a <dl> without `width={:panel}`), failure_by_hand (role alert with stuck-ink text outside Controls, other than a form's or an upload's refusal line), empty_by_hand (a dashed border in lib/ontic_web/live, which a rule's `in` pattern limits it to), iframe (an `<iframe` outside PartComponents) and same_origin_frame (allow-same-origin anywhere) and stream_rows_without_menu (a stream with neither a menu marker nor a stated reason to omit one) and refusal_as_info (a branch or clause that matches `{:error, _}` and calls put_flash, flash or said with :info, read from the code, not from its text). Over the repo's own lib/ontic_web the on rules pass, --root DIR lints another tree, and test/lint/controls_lint_test.exs runs it, so CI runs it with the suite."
- id: ontic.look.req.seed_moves
  priority: must
  statement: "When the seed moves a value a store already holds, a migration moves each look_tokens row that still holds the old seed's value to the new one, as one ledgered change by {:system, :look_seed}, and leaves a value anyone changed, and the other theme's value, alone; it writes no look version, so Restore to v1 still yields the seed. Your own messages by day moved this way from bubble #141416 and on-bubble #FFFFFF to #ECEAE6 and #141416, matching the night look's soft fill. The thread widened this way from layout-column 768px and measure 31em to 960px and 44em (about 99 characters at fs-prose), each with its new use line, so code and tables still read wider than prose. layout-object moved the same way from 640px to 768px, wider than the 748 px measure, so prose never runs past a card under it. The type scale tightened the same way: fs-meta from 13.5px to 14px and fs-lead from 19px to 20px. A token the seed retires, as fs-body-sm was, keeps its row, since look_tokens refuses a delete, and `Ontic.Look.tokens/0` and `snapshot/0` leave it out."
- id: ontic.look.req.presets
  priority: must
  statement: "priv/look/presets.json defines the starting day accent and seven night looks, read by Ontic.Look.Presets: Ontic, Catppuccin Mocha, Tokyo Night, Solarized Dark, Cyber Blue, Synth Purple and Phosphor Green. The accent group supplies focus, ref-fill and switch-on. Lit tiles use focus with canvas lettering. Each night look sets the dark value of the same 45 non-safe color tokens and no day value, with Ontic using the starting colors. Each keeps every pair at its floor in both themes and keeps its turn color orange. Each night accent is at least 0.05 from Ontic in OKLab. Ontic.Look.apply_preset/3 calls set with coalesce enabled. A pick within ten minutes of the same actor's first consecutive preset pick appends a ledgered revision to the newest look version, so History and Undo see one entry from the look before browsing to the final pick. Returning to the initial values leaves the entry with no net change. Its toast and History omit Undo. Undo, Restore, cache refresh and live delivery still apply to changes. Presets.active/1 names the preset the look holds exactly, else nil (Custom). Settings and quick preferences draw a split tile with canvas and accent, with a ring and check for the active preset. The Look page leads with preset cards and a live preview. A pick sends look-preset, shows the change with Undo when values differ from the start of the entry, and switches an open day page to dark with the theme cookie."
- id: ontic.look.req.style_guide
  priority: must
  statement: "docs/design/STYLE.md holds the rules every UI change follows, the component catalog, the checks and a review checklist, and docs/design/LESSONS.md keeps the Lessons log apart from it. AGENTS.md opens with a UI section that points to it, and the repository has no CLAUDE.md, so every harness reads that one file. Each Lessons entry carries a date, what went wrong, the rule, the component and the check, and every repo path its Check line names exists."
```

```spec-scenarios
- id: ontic.look.scn.seed_validates
  covers:
    - ontic.look.req.seed
  given:
    - "the seed copied from j-ontic tokens.json v5 into priv/look/"
  when:
    - "the store loads it and runs every write check over all 221 tokens in both themes"
  then:
    - "it finds 79 color, 29 type, 70 space, 14 motion, 6 kinds and 10 agents tokens, each typed, reports no grammar failure and no bounds, contrast or hue-gap warning; v1's tokens equal the seed value for value"
- id: ontic.look.scn.type_scale_steps
  covers:
    - ontic.look.req.type_scale
  given:
    - "the seed, and a store from before with fs-meta at 13.5px, fs-lead changed to 21px and an fs-body-sm row"
  when:
    - "the sizes are read in order, each button size renders, and the migration runs on that store"
  then:
    - "each step is at least 1.1 times the last, the buttons read text-meta semibold, fs-meta is 14px, fs-lead stays 21px and fs-body-sm is not among the tokens"
- id: ontic.look.scn.grammar_accepts_closed_forms
  covers:
    - ontic.look.req.value_grammar
  given:
    - "the look at v1"
  when:
    - "Ontic.Look.set/4 sets sp-3 to calc(var(--o-spacing) * 5), radius-round to 50%, shadow-hairline's day value to none and ink's day value to #0F0F12 at expected_version 1"
  then:
    - "it commits v2 holding all four values"
- id: ontic.look.scn.grammar_refuses_injection
  covers:
    - ontic.look.req.value_grammar
  given:
    - "the look at v4"
  when:
    - "Ontic.Look.set/4 is called with font-sans set to Inter</style><script>alert(1)</script>, canvas set to url(https://x.test/a.png), sp-3 set to calc(100vh - 4px), kind-note set to color-mix(in srgb, red, blue), or a token named brand"
  then:
    - "each call returns the failing token with its reason, the version stays 4, and no look_tokens, look_versions or changes row is written; a property test finds no generated value holding a refused character that passes"
- id: ontic.look.scn.bounds_warn
  covers:
    - ontic.look.req.value_bounds
  given:
    - "the look at v2 with fs-body at 16px and spacing at 4px"
  when:
    - "Ontic.Look.set/4 sets fs-body to 2px, then spacing to 400px, then fs-body to 17px"
  then:
    - "the first two calls commit v3 and v4 and warn that fs-body is below its minimum and spacing above its maximum; the third commits v5 with no warning"
- id: ontic.look.scn.safe_token_refused
  covers:
    - ontic.look.req.safe_tokens_seed_only
  given:
    - "the look at v3"
  when:
    - "Ontic.Look.set/4 sets safe-ink's day value to #FFFFFF, and in another call v4 changes turn's day value to #C2410C"
  then:
    - "the safe-ink call is refused as locked and writes nothing; the --o-safe-* block in the compiled CSS of v4 is byte-identical to v1's"
- id: ontic.look.scn.stale_version
  covers:
    - ontic.look.req.expected_version
  given:
    - "the look at v7"
  when:
    - "Ontic.Look.set/4, Ontic.Look.undo of v7 and Ontic.Look.restore to v1 are each called with expected_version 6"
  then:
    - "each returns a stale error naming v7 and the look stays at v7"
- id: ontic.look.scn.version_row_and_ledger
  covers:
    - ontic.look.req.ledgered_versions
  given:
    - "the look at v1 with kind-note's day value oklch(0.56 0.09 340)"
  when:
    - "Ontic.Look.set/4 with actor {:system, :ops} changes kind-note's day value to oklch(0.56 0.09 348), sending a from of oklch(0.5 0.1 100), at expected_version 1"
  then:
    - "one changes row attributes the write to {:system, :ops}; change_rows holds kind-note's old row; look_versions row 2 carries the diff {token: kind-note, light: [oklch(0.56 0.09 340), oklch(0.56 0.09 348)]}; a raw UPDATE or DELETE on look_versions row 2 raises"
- id: ontic.look.scn.contrast_warns
  covers:
    - ontic.look.req.contrast_check
  given:
    - "the look at v1 with canvas #FFFFFF and ink-2 #34343A by day"
  when:
    - "look.set_tokens sets ink-2's day value to #B0B0B0, then in another call to #3A3A40"
  then:
    - "the first call commits v2 and its change card warns of ink-2 on canvas by day at about 2.2:1 against 4.5:1; the second commits v3 with no warning"
- id: ontic.look.scn.agent_hue_crowded
  covers:
    - ontic.look.req.hue_gap_check
  given:
    - "the look at v1 with agent-2's day value oklch(0.47 0.082 212)"
  when:
    - "look.set_tokens sets agent-1's day value to oklch(0.47 0.082 212)"
  then:
    - "the call commits v2 and its change card warns of agent-1 and agent-2 by day at OKLab distance 0.000 against 0.08"
- id: ontic.look.scn.kind_tint_crowded
  covers:
    - ontic.look.req.hue_gap_check
  given:
    - "the look at v1 with kind-decision's day value oklch(0.57 0.09 190)"
  when:
    - "look.set_tokens sets agent-4's day value to oklch(0.62 0.09 190), and in another call to a value 0.07 from kind-decision and at least 0.08 from every other agent hue and kind tint"
  then:
    - "the first call commits v2 and warns of agent-4 and kind-decision by day at distance 0.05 against 0.06; the second commits v3 with no warning"
- id: ontic.look.scn.undo_refused_then_cleared
  covers:
    - ontic.look.req.undo_scoped
  given:
    - "v6 changed kind-person's day value from oklch(0.56 0.12 295) to oklch(0.56 0.12 303), and v7 changed it to oklch(0.56 0.12 310)"
  when:
    - "Ontic.Look.undo of v6 runs at expected_version 7, then undo of v7 at 7, then undo of v6 at 8"
  then:
    - "the first returns {:error, {:changed_by, 7}} with 'v7 changed some of the same values after v6. Undo v7 first, or restore v5 to go back to before v6.' and writes nothing; the second commits v8 with kind-person back at oklch(0.56 0.12 303); the third commits v9 with kind-person at oklch(0.56 0.12 295)"
- id: ontic.look.scn.undo_no_partial_revert
  covers:
    - ontic.look.req.undo_scoped
  given:
    - "v6 changed kind-person and kind-note, and v7 changed only kind-note"
  when:
    - "Ontic.Look.undo of v6 runs at expected_version 7"
  then:
    - "it returns {:error, {:changed_by, 7}}, kind-person still holds the value v6 set, and the version stays 7"
- id: ontic.look.scn.undo_chain_clears
  covers:
    - ontic.look.req.undo_scoped
  given:
    - "v2, v3 and v4 each changed kind-person's day value"
  when:
    - "Ontic.Look.undo of v2 runs at 4, then of v4 at 4, of v2 at 5, of v3 at 5 and of v2 at 6"
  then:
    - "the first answers {:changed_by, 4}, the second commits v5, the third answers {:changed_by, 3} and passes over v5 and v4, the fourth commits v6 and the fifth commits v7 with kind-person back at its seed value"
- id: ontic.look.scn.undo_same_theme_only
  covers:
    - ontic.look.req.undo_scoped
  given:
    - "v2 and v3 changed kind-person's day value, and v4 changed only its night value"
  when:
    - "Ontic.Look.undo of v2 runs at expected_version 4"
  then:
    - "it answers {:changed_by, 3}, not v4, and writes nothing"
- id: ontic.look.scn.restore_to_seed
  covers:
    - ontic.look.req.restore
  given:
    - "the look at v9 after a mix of sets, Undos and Restores"
  when:
    - "Ontic.Look.restore to v1 runs at expected_version 9"
  then:
    - "it commits v10 whose 202 tokens equal the seed in both themes, and rows v1 to v9 are unchanged; a property test over random reachable histories gets the seed from Restore to v1 every time"
- id: ontic.look.scn.listener_refreshes_cache
  covers:
    - ontic.look.req.cache_and_broadcast
  given:
    - "a LiveView-free test process subscribed to the look topic, in the gates-host tier"
  when:
    - "a look write at v2 commits on a separate Postgrex connection, and then a Look.set/4 call inside a transaction that rolls back"
  then:
    - "the commit yields one {:look_changed, 2, who, what} message and Ontic.Look.Cache.current/0 returns v2's CSS; the rollback yields no message and the cache still holds v2's CSS"
- id: ontic.look.scn.compile_both_themes
  covers:
    - ontic.look.req.css_compile
  given:
    - "the seed, with canvas #FFFFFF by day and #1F1D1B at night and a font-sans stack whose family names include the double-quoted SF Pro Text"
  when:
    - "Ontic.Look.CSS.compile/1 runs and its output renders inside style#ontic-look"
  then:
    - "the CSS holds --o-canvas:#FFFFFF; on :root, --o-canvas:#1F1D1B; inside the prefers-color-scheme dark block for :root:not([data-theme=light]) and again on :root[data-theme=dark]; the rendered element contains the double-quoted family name and no &quot;"
- id: ontic.look.scn.two_liveviews_rerender
  covers:
    - ontic.look.req.live_style_element
  given:
    - "two connected LiveViews, one at / and one at /look, each with one style#ontic-look at v1"
  when:
    - "Ontic.Look.set/4 commits v2 changing canvas's day value to #FBFAF8"
  then:
    - "each view still has exactly one style#ontic-look, and both now contain --o-canvas:#FBFAF8"
- id: ontic.look.scn.commit_to_render_desktop
  covers:
    - ontic.look.req.five_second_delivery
  given:
    - "homebox running the deployed release, with a desktop browser open on / and /look at 127.0.0.1:4848"
  when:
    - "POST /ops/look commits a kind-note change"
  then:
    - "both pages show the new value within 5 seconds of the commit time, with Undo, and /healthz reports the same release sha before and after"
- id: ontic.look.scn.chat_ask_phone_and_desktop
  covers:
    - ontic.look.req.five_second_delivery
    - ontic.look.req.tailwind_mapping
  given:
    - "the phone at 390 x 844 on the tailnet URL and the desktop both open, in stage X"
  when:
    - "the owner asks the chief of staff for one color change and one spacing change"
  then:
    - "each change shows on both pages within 5 seconds of its commit, ask-to-commit is recorded for each, no deploy runs, and Undo reverts each"
- id: ontic.look.scn.spacing_rescales
  covers:
    - ontic.look.req.tailwind_mapping
  given:
    - "a page rendering an element with class p-3 and another with bg-red-500, spacing at 4px"
  when:
    - "Ontic.Look.set/4 sets spacing to 5px"
  then:
    - "the p-3 element's computed padding moves from 12px to 15px without an asset rebuild, and the bg-red-500 element has no background color"
- id: ontic.look.scn.default_look_survives
  covers:
    - ontic.look.req.default_look_recovery
  given:
    - "the look at v3, where v3 set canvas's day value to #FBFAF8"
  when:
    - "/look?look=default mounts, then v4 commits"
  then:
    - "the page's style#ontic-look holds the seed --o-canvas:#FFFFFF before and after v4, loading it wrote no version, and its banner on --o-safe-* links to /look"
- id: ontic.look.scn.more_sheet_recovery_link
  covers:
    - ontic.look.req.default_look_recovery
  given:
    - "the phone layout at 390 px on /look, reached from More and Settings"
  when:
    - "the page opens"
  then:
    - "it shows 'Open this page in the starting look' drawn with --o-safe-* classes, linking to /look?look=default"
- id: ontic.look.scn.safe_controls_unchanged
  covers:
    - ontic.look.req.safe_scope_controls
  given:
    - "a page showing the look toast, /look with Restore controls, the ?look=default banner and an approval object with Approve, Deny and a risk mark"
  when:
    - "v2 commits changing turn, ink-2 and canvas within the floors"
  then:
    - "every one of those controls draws its colors only from --o-safe-* classes, and its rendered colors equal those at v1"
- id: ontic.look.scn.toast_undo_writes
  covers:
    - ontic.look.req.undo_toast
  given:
    - "two open pages, the chief of staff's thread that asked and /look, when the chief commits v2 'made the kind tints warmer'"
  when:
    - "the owner taps Undo on the toast in the thread"
  then:
    - "both pages showed the toast naming the chief and the change; Undo called Ontic.Look.undo of v2 at expected_version 2 and committed v3; the toast on /look hid 30 seconds after it appeared while the thread's stayed until dismissed"
- id: ontic.look.scn.history_controls
  covers:
    - ontic.look.req.look_page
  given:
    - "the look at v7, where v6 and v7 both changed kind-person"
  when:
    - "/look renders, then Undo on v7 commits v8"
  then:
    - "History shows Undo on v7 and Restore on older versions, v6 reads 'Replaced by v7' with Undo off, 'Ask the chief of staff' navigates to /chat/chief-of-staff, and there is no token editor; after v8, v6 reads In effect with Undo on"
- id: ontic.look.scn.ops_post
  covers:
    - ontic.look.req.ops_endpoint
  given:
    - "the agent endpoint on 127.0.0.1:4849 with ops.key in a tmp config dir"
  when:
    - "POST /ops/look sends a kind-note change at the current expected_version with the bearer, then without it, then to 127.0.0.1:4848"
  then:
    - "the first returns the new version and its change is attributed to {:system, :ops}; the second gets 401 and writes nothing; the browser endpoint refuses the third"
- id: ontic.look.scn.grant_per_definition
  covers:
    - ontic.look.req.tool_grant
  given:
    - "a chief of staff session and a triage PM session whose definition lacks look.set_tokens"
  when:
    - "each lists its tools, the PM calls look.set_tokens, the chief calls it at turn 4 of session s-1, and the PM adds look.set_tokens to its own definition"
  then:
    - "both list look.tokens and only the chief lists look.set_tokens; the PM's call is refused and writes nothing; the chief's change is attributed to {:agent, chief_id, s-1, 4} and returns a change card with Undo; the PM's definition gains the grant in a new version and one agent_changed item offers Restore"
- id: ontic.look.scn.lint_flags_literals
  covers:
    - ontic.look.req.lint_literals
  given:
    - "fixtures holding the classes bg-[#fff] and p-[13px] in a .heex file, color: oklch(0.5 0.1 200) in assets/css/app.css, the same oklch value in priv/look/, and ring-[1.5px] with 1.5px on the allowlist"
  when:
    - "mix ontic.lint.literals runs, then runs again with the first two fixtures removed"
  then:
    - "the first run exits nonzero naming the .heex file and app.css with their lines and not the priv/look/ file or ring-[1.5px]; the second exits 0; the mix precommit alias includes the task"
- id: ontic.look.scn.rhythm_warns
  covers:
    - ontic.look.req.prose_rhythm
  given:
    - "the look at v1, holding the seed's prose tokens"
  when:
    - "the rhythm check runs over the seed, over the seed with each rule broken in turn (gap-para 8px, gap-turn-phone 24px, gap-head 12px, lh-prose 24px, fs-prose 15px, measure 66ch and 48em), and Ontic.Look.set/4 sets gap-turn to 20px"
  then:
    - "the seed raises nothing; each break warns with its rule and names the token, measure 48em reading \"about 108 characters a line, over 100\"; the set commits v2 with the gap_order and turn_ratio warnings"
- id: ontic.look.scn.prose_gap_lint
  covers:
    - ontic.look.req.prose_literal_gap
  given:
    - "a probe tree whose app.css spaces .md-prose and #entries with --o-sp- values and with gap tokens, and whose entry markup carries mt-2, desk:my-1, mb-(--o-gap-head-after) and ml-2 on data-entry tags"
  when:
    - "mix ontic.lint.literals runs over it and over the repo"
  then:
    - "the probe run fails naming each --o-sp- margin with its selector and line, mt-2 and my-1 on a thread entry, and not the gap tokens, 0, the sideways margins or a rule outside the prose; the repo run passes"
- id: ontic.look.scn.every_write_warns
  covers:
    - ontic.look.req.contrast_check
  given:
    - "the look at v1"
  when:
    - "Ontic.Look.set/4 sets ink-2's day value to #B0B0B0, edge's to #E0E0E0 and raised's to rgba(255, 255, 255, .7); a second set puts ink-2 back to #34343A; Undo of v3 runs, then Restore to v1, then Restore to v2"
  then:
    - "v2 commits and warns of ink-2 on canvas by day at about 2.2:1 against 4.5:1, edge on well against 3:1 and raised as see-through at alpha 0.7; v3 gives no ink-2 warning; the Undo commits v4 with the ink-2 warning; Restore to v1 commits v5 with no warning; Restore to v2 commits v6 with all three warnings"
- id: ontic.look.scn.seed_keeps_floors
  covers:
    - ontic.look.req.pair_floors
  given:
    - "the seed and Ontic.Look.Pairs"
  when:
    - "the pair test checks every pair in light and dark, then a run with edge's day value at #C8C8C4"
  then:
    - "the seed raises no warning, every color token is paired or named as decoration, and app.css derives turn-press, ink-press and glass as the registry measures them; the second run fails listing edge on canvas, shelf, raised, tray and well by day, each under 3:1"
- id: ontic.look.scn.harness_tokens_live
  covers:
    - ontic.look.req.edge_and_harness_tokens
  given:
    - "assets/css/app.css and the seed"
  when:
    - "the test reads both"
  then:
    - "edge and the four harness tokens each have a day and a night value, app.css maps each to var(--o-<name>), and no --harness-mix remains"
- id: ontic.look.scn.controls_lint_rules
  covers:
    - ontic.look.req.lint_controls
  given:
    - "a probe tree holding each rule's bad and good example in lib/ontic_web/live/probe_live.ex and in the rule's allowed files"
  when:
    - "mix ontic.lint.controls runs each rule with --only, then runs with no flags and with --all over a tree holding a native select"
  then:
    - "each run names probe_live.ex at the bad example's line with the rule id and the component to use, and not the good example or an allowed file; the plain run passes, since native_select is off until B4, and --all fails on it; the plain run over the repo passes"
- id: ontic.look.scn.presets_keep_floors
  covers:
    - ontic.look.req.presets
  given:
    - "the seed and priv/look/presets.json"
  when:
    - "the test overlays each preset's dark values on the seed and checks every pair, then applies Tokyo Night at v1 and undoes it"
  then:
    - "every preset passes with no warning and sets the same 45 tokens, Ontic equals the seed's dark values, v2 reads Night look changed to Tokyo Night by preset with only dark values in its diff, active/1 reads tokyo_night, and Undo brings back ontic"
- id: ontic.look.scn.lessons_checks_exist
  covers:
    - ontic.look.req.style_guide
  given:
    - "docs/design/LESSONS.md with four Lessons entries dated 2026-12-06, and a probe log whose entry names test/lint/gone_test.exs"
  when:
    - "the lessons test reads them"
  then:
    - "every real entry has its date, What went wrong, Rule, Component and Check, and each file its Check names exists; the probe reports test/lint/gone_test.exs as missing; AGENTS.md's first section is the UI section naming docs/design/STYLE.md, and there is no CLAUDE.md"
```

```spec-verification
- kind: tagged_tests
  covers:
    - ontic.look.req.seed
    - ontic.look.req.value_grammar
    - ontic.look.req.value_bounds
    - ontic.look.req.safe_tokens_seed_only
    - ontic.look.req.expected_version
    - ontic.look.req.ledgered_versions
    - ontic.look.req.contrast_check
    - ontic.look.req.hue_gap_check
    - ontic.look.req.undo_scoped
    - ontic.look.req.restore
    - ontic.look.req.cache_and_broadcast
    - ontic.look.req.css_compile
    - ontic.look.req.live_style_element
    - ontic.look.req.five_second_delivery
    - ontic.look.req.tailwind_mapping
    - ontic.look.req.default_look_recovery
    - ontic.look.req.safe_scope_controls
    - ontic.look.req.undo_toast
    - ontic.look.req.look_page
    - ontic.look.req.ops_endpoint
    - ontic.look.req.tool_grant
    - ontic.look.req.lint_literals
    - ontic.look.req.pair_floors
    - ontic.look.req.edge_and_harness_tokens
    - ontic.look.req.lint_controls
    - ontic.look.req.style_guide
    - ontic.look.req.prose_rhythm
    - ontic.look.req.prose_literal_gap
    - ontic.look.req.has_any_element
    - ontic.look.req.presets
```
