defmodule Mix.Tasks.Ontic.Lint.Controls do
  @shortdoc "Refuses hand-rolled controls the shared components cover"
  @moduledoc """
  The controls lint of docs/design/STYLE.md: each rule names a pattern a
  shared component replaces, the files allowed to hold it (the component's
  own home), and a switch. An on rule fails the run, naming the file, the
  line and the rule. An off rule names the batch of the design audit that
  sweeps its call sites and turns it on; it runs only when asked for.

  It reads lib/ontic_web/**/*.ex and lib/ontic_web/**/*.heex, colocated
  hook scripts included, and lib/ontic/activity.ex, which names icons. A rule's `:pattern` matches anywhere in the file;
  its scope is the whole tag the match sits in, across lines and HEEx
  expressions, or its line outside any tag. `:in` limits a rule to the
  files whose path it matches, as lib/ontic_web/live/ for a page's own
  markup. `:with` must match that scope
  and `:unless` must not. An `:across` pattern runs over the whole file
  with every `<` and `>` inside an expression or a string masked, so
  `[^>]*` crosses `{@count > 0}` and line breaks alike. An `:on_error` rule
  reads the code instead of its text: it names functions that a branch or a
  clause matching `{:error, _}` may not call with `:info`. A branch inside
  that one answers for itself.

      mix ontic.lint.controls [--root DIR] [--only RULE]... [--all]

  --only runs the named rules, on or off, so a batch can see what it still
  has to sweep; --all runs every rule. DIR must exist.

  test/lint/controls_lint_test.exs runs this task over the repo, so CI runs
  it with the test suite.
  """
  use Mix.Task

  @globs ["lib/ontic_web/**/*.ex", "lib/ontic_web/**/*.heex", "lib/ontic/activity.ex"]

  @controls "lib/ontic_web/components/controls.ex"
  @core "lib/ontic_web/components/core_components.ex"
  @shell "lib/ontic_web/components/shell_components.ex"
  @facts "lib/ontic_web/components/fact_components.ex"
  @surfaces "lib/ontic_web/components/surfaces.ex"
  @marks "lib/ontic_web/components/marks.ex"
  @projects "lib/ontic_web/components/project_components.ex"

  # Each rule: an id, whether it is on, the batch that turns it on when it
  # is off, a pattern (or a whole-file one with :across), optional patterns
  # its scope must (:with) and must not (:unless) match, the files allowed
  # to hold it, what to use instead, and a bad and a good example the lint
  # test runs.
  @rules [
    %{
      id: :worker_pr_track,
      on: true,
      pattern: ~r/<(?:WorkerComponents)?\.track\b/,
      with: ~r/\bstage=/,
      unless: ~r/:if=\{[^}]*\.pr_number\b/,
      allowed: [],
      use: "WorkerComponents.track only for a worker with a recorded PR",
      bad: ~s|<WorkerComponents.track stage={w.stage} />|,
      good: ~s|<WorkerComponents.track :if={w.pr_number} stage={w.stage} />|
    },
    %{
      id: :role_switch,
      on: true,
      pattern: ~r/role="switch"/,
      allowed: [@controls],
      use: "<.switch> from Controls",
      bad: ~s|<button role="switch" aria-checked="true">|,
      good: ~s|<.switch id="x" on={true} label="Web search" />|
    },
    %{
      id: :native_select,
      on: true,
      pattern: ~r/<select\b|type="select"/,
      allowed: [@core],
      use:
        "<.filter_bar> for a list's filters, <.picker> in a form, <.segmented> for a few options",
      bad: ~s|<.input type="select" field={@form[:harness]} />|,
      good: ~s|<.picker field={@form[:harness]} label="Harness" options={@harnesses} />|
    },
    # The browser's own time field reads on its locale's clock, and every time
    # Ontic shows reads on the one they picked.
    %{
      id: :native_time,
      on: true,
      pattern: ~r/type="time"/,
      allowed: [],
      use: "<.time_field>, which reads on the clock they picked",
      bad: ~s|<.input id="alerts-from" type="time" name="from" label="From" />|,
      good: ~s|<.time_field id="alerts-from" name="from" label="From" value={@from} />|
    },
    %{
      id: :harness_label,
      on: true,
      pattern: ~r/\bHarness\.label\(|\bGrid\.harness_name\(/,
      unless: ~r/aria-|put_flash|flash\(/,
      allowed: [@marks],
      use: "<.harness_name>, <.harness_mark> or <.runs_on>; harness_text/1 where no mark fits",
      bad: ~s|<span>{Harness.label(@harness)}</span>|,
      good: ~s|<.harness_name harness={@harness} />|
    },
    %{
      id: :glyphs_pick,
      on: true,
      pattern: ~r/\b(?:Glyphs|Icon)\.pick\(\s*[^)\s]/,
      allowed: [],
      use:
        "<.agent_mark mark={Ontic.Agents.Icon.mark_for(actor)}>, never a pick hashed on the spot",
      bad: ~s|pick = Glyphs.pick(ref, [])|,
      good: ~s|@spec picks() :: Glyphs.pick()|
    },
    %{
      id: :agent_icon,
      on: true,
      pattern: ~r/\bGlyphs\.agent_icon\b/,
      allowed: [@marks],
      use:
        "<.agent_mark>, which draws the pick or the tile, the presence ring and the harness badge",
      bad: ~s|<Glyphs.agent_icon shape={@pick.shape} hue={@pick.hue} size={40} />|,
      good: ~s|<.agent_mark mark={@mark} size={40} presence={@presence} />|
    },
    %{
      id: :state_words,
      on: true,
      pattern: ~r/"(?:Working|Waiting on you|Stuck|Idle|Off|Ready|No session|No live session)"/,
      # Off is what its switch or pick does, no state of a session, and a shell idles too.
      allowed:
        ~w(lib/ontic_web/components/job_models.ex lib/ontic_web/components/own_servers_switch.ex lib/ontic_web/components/program_switch.ex lib/ontic_web/live/linked_settings_live.ex lib/ontic_web/live/services_live.ex lib/ontic_web/safety_words.ex lib/ontic_web/terminal_list.ex),
      use: "Ontic.Agents.Presence.word/1, the one presence helper",
      bad: ~s|defp state_word(%{status: :idle}), do: "Idle"|,
      good: ~s|defp state_word(agent), do: Presence.word(agent.presence)|
    },
    %{
      id: :sparkles,
      on: true,
      pattern: ~r/\bhero-sparkles\b/,
      allowed: [@projects],
      use:
        "<.who> for an actor; sparkles means changed by an agent, in ProjectComponents' stats row alone",
      bad: ~s|<.icon name="hero-sparkles-micro" class="size-3.5" />|,
      good: ~s|<.icon name="hero-check-micro" class="size-3.5" />|
    },
    %{
      id: :icon_meaning,
      on: true,
      pattern: ~r/\bhero-(?:clock|bell|alarm-clock|hourglass|pin|bookmark-slash)\b/,
      allowed: [],
      use:
        "Ontic.Icons.of/2 with the meaning: :wakes, :snooze, :wake_now, :queued, :time, :pin or :unpin. One meaning has one icon",
      bad: ~s|<.icon name="hero-clock-micro" class="size-3.5" />|,
      good: ~s|<.icon name={Ontic.Icons.of(:wakes)} class="size-3.5" />|
    },
    %{
      id: :icon_only_button,
      on: true,
      across: ~r/<(button|\.link)\b[^>]*>\s*<\.icon\b[^>]*\/>\s*<\/\1>/,
      allowed: [@controls, @core],
      use: "<.icon_button label=...>",
      bad: ~s|<button phx-click="x">\n  <.icon name="hero-x-mark" />\n</button>|,
      good: ~s|<button phx-click="x"><.icon name="hero-x-mark" /> Close</button>|
    },
    %{
      id: :button_by_hand,
      on: true,
      pattern: ~r/<button\b/,
      with:
        ~r/(?<![\w:\/-])(?:border|bg-(?:raised|canvas|ink|turn|safe-ink|safe-canvas))(?![\w-])/,
      unless: ~r/\brole="|aria-haspopup=/,
      allowed: [@controls, @core, @surfaces],
      use: "<.button intent=...>, which draws the edge, the hit floor and every state",
      bad:
        ~s|<button\n  phx-click="end_session"\n  class="rounded-md border border-line-strong bg-raised px-3"\n>|,
      good: ~s|<button phx-click="more" class="rounded-sm px-2 text-ink-2 hover:bg-hover">|
    },
    %{
      id: :group_has,
      on: true,
      pattern: ~r/\b(?:group|peer)-(?:not-)?has-/,
      allowed: [],
      use:
        "peer-*, or a @custom-variant that ends in & (band-question in app.css). Tailwind ends group-has-* in *, and then every element that comes or goes restyles the whole page",
      bad: ~s|<label class="group"><input /><i class="group-has-checked:bg-ink"></i></label>|,
      good: ~s|<label><input class="peer" /><i class="peer-checked:bg-ink"></i></label>|
    },
    %{
      id: :hit_override,
      on: true,
      pattern: ~r/max-desk:(?:min-h|size)-\(--o-hit\)/,
      with: ~r/\A<\.(?:button|icon_button)\b/,
      allowed: [@controls, @core],
      use: "<.button> and <.icon_button>, which hold the 44 px floor",
      bad: ~s|<.button class="max-desk:min-h-(--o-hit)">|,
      good: ~s|<.button size="sm">|
    },
    %{
      id: :focus_outline_none,
      on: true,
      pattern: ~r/focus:outline-none/,
      unless: ~r/ring-focus|border-focus/,
      allowed: [],
      use: "<.input>, which keeps the focus ring",
      bad: ~s|class="border border-line-strong focus:outline-none"|,
      good: ~s|class="focus:outline-none focus-visible:ring-2 ring-focus"|
    },
    %{
      id: :button_color_class,
      on: true,
      across:
        ~r/<\.button\b[^>]*?\bclass=[^>]*?[\s"\[](?:bg-|border-(?:line|edge|ink|turn|live|stuck|graphite|safe)|text-(?:ink|turn|live|stuck|graphite|canvas|on-|safe))/,
      allowed: [],
      use: "<.button intent> or <.segmented>, not colors through class=",
      bad: ~s|<.button kind="quiet" class="bg-live-wash text-live-ink">Right</.button>|,
      good: ~s|<.button kind="quiet" class="w-full">Right</.button>|
    },
    %{
      id: :hover_without_enabled,
      on: true,
      across: ~r/defp button_(?:kind|look)\([^)]*\),?\s*do:\s*"[^"]*?(?<![\w:-])hover:/,
      allowed: [],
      use: "not-disabled:hover: in button_look, so a disabled button does not react",
      bad: ~s|defp button_look(:primary, _pressed, _safe),\n  do: "bg-ink hover:bg-ink-press"|,
      good:
        ~s|defp button_look(:primary, _pressed, _safe), do: "bg-ink not-disabled:hover:bg-ink-press"|
    },
    %{
      id: :safe_button,
      on: true,
      pattern: ~r/\bsafe_button\(/,
      allowed: [],
      use: "<.button intent={:irreversible}>, or safe for a decision control beside it",
      bad: ~s|class={safe_button(:filled)}|,
      good: ~s|<.button intent={:irreversible}>Allow once</.button>|
    },
    %{
      id: :title_reason,
      on: false,
      batch: "B4",
      pattern: ~r/\btitle=\{[^}]*(?:reason|refus)/,
      allowed: [],
      use: "a reason line under the control; phones have no hover",
      bad: ~s|<button title={profile.reason}>|,
      good: ~s|<p class="text-meta">{profile.reason}</p>|
    },
    %{
      id: :z_index,
      on: true,
      pattern: ~r/(?<![\w-])z-\d+\b/,
      allowed: [],
      use:
        "a layer utility from app.css: layer-sticky, layer-header, layer-fold, layer-menu, layer-sheet or layer-toast",
      bad: ~s|class="fixed inset-0 z-40 bg-raised"|,
      good: ~s|class="fixed inset-0 layer-sheet bg-raised"|
    },
    %{
      id: :sheet_by_hand,
      on: true,
      pattern: ~r/\brounded-t-sheet\b|\bbg-scrim\b/,
      allowed: [@surfaces],
      use: "<.sheet> from Surfaces, which draws the sheet, its scrim and its layer",
      bad: ~s|class="fixed bottom-0 rounded-t-sheet bg-raised"|,
      good: ~s|<.sheet id="more-sheet" desk={:none} trigger="#tab-more">|
    },
    %{
      id: :js_duration,
      on: true,
      pattern: ~r/\btime:\s*\d/,
      allowed: [],
      use:
        "a JS command that only flips data-state (open_sheet/2, close_sheet/2); app.css moves the change on the dur tokens",
      bad: ~s|JS.hide(to: "#menu", time: 200)|,
      good: ~s|JS.set_attribute({"data-state", "closed"}, to: "#menu")|
    },
    # An outside tap or Escape closed by hand: every sheet, menu and
    # popover closes through the one .Overlay hook in Surfaces, which keeps
    # a tap on a toast from closing what sits under it.
    %{
      id: :outside_closer,
      on: true,
      pattern:
        ~r/addEventListener\(\s*"(?:pointerdown|mousedown|touchstart)"|phx-click-away|\.key\s*===?\s*"Escape"/,
      allowed: [@surfaces],
      use:
        "<.sheet> or <.menu> from Surfaces, whose .Overlay hook owns Escape and the outside tap",
      bad: ~s|document.addEventListener("pointerdown", this.onDown, true)|,
      good: ~s|<.menu id="project-more" label="Project actions">|
    },
    %{
      id: :spinner_by_hand,
      on: true,
      pattern: ~r/\banimate-spin-slow\b/,
      allowed: [@controls],
      use: "<.spinner>",
      bad: ~s|<span class="size-3 animate-spin-slow rounded-round border-2">|,
      good: ~s|<.spinner size="sm" />|
    },
    %{
      id: :rounded_obj,
      on: false,
      batch: "B9",
      pattern: ~r/\brounded-obj\b/,
      allowed: [@surfaces],
      use: "<.card> or <.object_card>",
      bad: ~s|<div class="overflow-hidden rounded-obj border bg-raised">|,
      good: ~s|<.object_card consequence={:reversible}>|
    },
    %{
      id: :uppercase,
      on: true,
      pattern: ~r/(?<![\w-])uppercase\b/,
      allowed: [],
      use: "sentence case, as docs/design/STYLE.md's Copy says (B9 adds <.eyebrow>)",
      bad: ~s|<p class="text-caption uppercase">It cites</p>|,
      good: ~s|<.eyebrow>It cites</.eyebrow>|
    },
    %{
      id: :stuck_wash,
      on: false,
      batch: "B9",
      pattern: ~r/\bbg-stuck-wash\b/,
      allowed: [@shell, @facts],
      use: "<.refusal> or <.lamp kind=\"stuck\">",
      bad: ~s|<p class="rounded-md bg-stuck-wash text-stuck-ink">Refused</p>|,
      good: ~s|<.refusal message={@refused} />|
    },
    %{
      id: :turn_as_text,
      on: true,
      pattern: ~r/(?<![\w-])text-turn(?![\w-])/,
      allowed: [],
      use: "text-turn-ink for an orange icon, mark or word; turn is a fill",
      bad: ~s|<.icon name="hero-bolt" class="text-turn" />|,
      good: ~s|<.icon name="hero-bolt" class="text-turn-ink" />|
    },
    %{
      id: :alpha_fill_floating,
      on: true,
      pattern:
        ~r/(?=.*(?<![\w:-])(?:fixed|sticky|absolute)\b)(?=.*\bbg-(?:hover|control-on|track|glass|turn-wash|turn-flash|live-wash|stuck-wash|safe-wash)\b)/,
      unless: ~r/\bbackdrop-blur/,
      allowed: [],
      use:
        "an opaque fill (raised, canvas, safe-ink) on anything fixed, sticky or absolute; bg-glass only with a backdrop blur",
      bad: ~s|class="absolute bottom-full rounded-full bg-turn-wash"|,
      good: ~s|class="absolute bottom-full rounded-full bg-raised ring-1 ring-turn"|
    },
    %{
      id: :toast_undo_copy,
      on: true,
      pattern: ~r/\bbg-safe-wash\b/,
      allowed: [@surfaces, @shell, @controls],
      use: "<.toast undo=...>, which owns Undo and Dismiss",
      bad: ~s|<button class="rounded-sm bg-safe-wash px-3">Undo</button>|,
      good: ~s|<.toast id="t" undo={JS.push("undo")}>Saved.</.toast>|
    },
    # A current or selected state drawn by hand: a conditional surface fill
    # or faint ring (bg-canvas, bg-well, ring-line) or a text color alone,
    # as the rail's place_class and row_class and the tab bar's tab_class
    # did before B6.
    %{
      id: :current_by_hand,
      on: true,
      pattern:
        ~r/(?:&&|\bif\([^,]*,\s*do:)\s*"[^"]*(?<![\w:-])(?:bg-(?:canvas|well|shelf|tray)|ring-line(?:-strong)?)(?![\w-])|\b(?:active|current|selected|lit|open)\??[^,"\n]*,\s*do:\s*"\s*text-ink(?:-2)?\s*"/,
      allowed: [@shell, @controls],
      use:
        "<.nav_row>, <.tab_item>, <.segmented> or current_bar/1: a leading ink bar or an ink fill, never a fill a hover could match or a text color alone",
      bad:
        ~s|class={["flex", if(@open, do: "bg-canvas ring-1 ring-line-strong", else: "hover:bg-hover")]}|,
      good: ~s|class={["flex hover:bg-hover", current_bar(:row)]} aria-current={@open && "true"}|
    },
    %{
      id: :toasts_fixed_bottom,
      on: true,
      across: ~r/<\w+(?=[^>]*\bid="toasts")[^>]*\bfixed\b[^>]*\bbottom-/,
      allowed: [@surfaces],
      use: "<.toasts dock=...>, which sits above the page's bottom dock",
      bad: ~s|<div id="toasts" class="fixed bottom-7 inset-x-0">|,
      good: ~s|<div id="toasts" class="absolute bottom-full inset-x-0">|
    },
    # A clock with no day: a time from another day read as a bare 09:13.
    # Ontic.Stamp, in lib/ontic, is the one helper that may write one.
    %{
      id: :clock_only,
      on: true,
      pattern: ~r/"(?![^"\n]*%-?[aAbBdejmyYDFcx])[^"\n]*%-?[HIkl]:%M[^"\n]*"/,
      allowed: [],
      use:
        "Ontic.Stamp.stamp/2 or Ontic.Stamp.at/2, which show the day for anything not from today",
      bad: ~s|Calendar.strftime(local, "%H:%M")|,
      good: ~s|Calendar.strftime(local, "%a, %b %-d %H:%M")|
    },
    # Waiting on the owner painted as broken: orange waits on them, red is
    # stuck alone (STYLE.md, State: "Waiting is never red").
    %{
      id: :waiting_as_stuck,
      on: true,
      pattern: ~r/:waiting\b/,
      with:
        ~r/text-stuck-ink|\b(?:bg|border|ring)-stuck\b|(?:do:|->)\s*:stuck\b|\bstuck\??[:=]|"Stuck\b|kind="stuck"/,
      allowed: [],
      use:
        "the turn tone for :waiting (text-turn-ink, a turn lamp, its own waiting count); red is for stuck alone",
      bad: ~s|defp tone(state) when state in [:waiting, :failed], do: :stuck|,
      good: ~s|defp tone(:waiting), do: :turn|
    },
    # A definition list or a picker in a menu-width popover: Session info
    # drew 389 px of rows in layout-pop's 344 and clipped past the
    # viewport. A desk popover (the default `desk`) that holds a <dl> takes
    # `width={:panel}`.
    %{
      id: :popover_width,
      on: true,
      across:
        ~r/<\.sheet\b(?![^>]*\b(?:width=\{:panel\}|desk=\{:(?:drawer|inline|none)\}))[^>]*>(?:(?!<\/\.sheet>)[\s\S])*?<dl\b/,
      allowed: [],
      use:
        "<.sheet width={:panel}>: layout-panel, because a definition list never fits layout-pop, which is for menus",
      bad: ~s|<.sheet id="info" close="close_info">\n  <dl class="grid"></dl>\n</.sheet>|,
      good:
        ~s|<.sheet id="info" close="close_info" width={:panel}>\n  <dl class="grid"></dl>\n</.sheet>|
    },
    # A failure drawn as a red line by hand, with no Ask Operator. A form's or
    # an upload's refusal, and the refusal line a page draws when it has no
    # failure to diagnose, name a rule and keep their red line.
    %{
      id: :failure_by_hand,
      on: true,
      pattern: ~r/role="alert"/,
      with: ~r/\btext-stuck-ink\b/,
      unless: ~r/\bupload_errors\(|@(?:image|form)_error\b|error && !@\w*failure\b/,
      allowed: [@controls],
      use: "<.failure failure=...>, which draws the message, Retry and Ask Operator",
      bad:
        ~s|<p :if={@read_error} role="alert" class="text-body-sm text-stuck-ink">{@read_error}</p>|,
      good:
        ~s|<.failure :if={@read_error} id="read-error" failure={@failure}>{@read_error}</.failure>|
    },
    # An empty list drawn as a dashed box in a page: every empty list reads
    # the same through <.empty_state>.
    %{
      id: :empty_by_hand,
      on: true,
      pattern: ~r/\bborder-dashed\b/,
      in: ~r{\Alib/ontic_web/live/},
      allowed: [],
      use: "<.empty_state icon=...>: an icon, one sentence and an optional action, with no box",
      bad:
        ~s|<p id="things-empty" class="rounded-xl border border-dashed border-line-strong">No things yet.</p>|,
      good: ~s|<.empty_state id="things-empty" icon="hero-folder">No things yet.</.empty_state>|
    },
    # A page that sets its own width picks its own title offset and left
    # edge too. Only <.page> holds the page widths.
    %{
      id: :page_frame,
      on: true,
      pattern: ~r/max-w-\(--o-layout-(?:narrow|page|wide|timeline)\)/,
      in: ~r{\Alib/ontic_web/live/},
      allowed: [],
      use:
        "<.page width={:read | :work | :wide}>: one frame owns the width, the side padding and the title's offset",
      bad: ~s|<div class="mx-auto w-full max-w-(--o-layout-narrow) px-4 py-6 desk:px-8">|,
      good: ~s|<.page id="things-page" width={:read}>|
    },
    %{
      id: :stream_rows_without_menu,
      on: true,
      pattern: ~r/phx-update="stream"/,
      unless: ~r/\bdata-(?:rows|no-menu)\b/,
      allowed: [],
      use: "<.row_menus> with data-rows on the stream, or data-no-menu with a reason",
      bad: ~s|<ul id="things" phx-update="stream">|,
      good: ~s|<ul id="things" phx-update="stream" data-rows>|
    },
    # An agent's widget runs in one sandboxed frame, scripts alone, drawn
    # by PartComponents. A frame elsewhere could skip that sandbox, and a
    # frame that shares Ontic's origin hands the widget the page.
    %{
      id: :iframe,
      on: true,
      pattern: ~r/<iframe\b/,
      # The setup pages of the owner's own linked machines (ontic.decision.peer_ui_embed).
      allowed: [
        "lib/ontic_web/components/part_components.ex",
        "lib/ontic_web/live/setup_page_live.ex"
      ],
      use: "OnticWeb.PartComponents' widget frame, sandboxed to scripts alone",
      bad: ~s|<iframe src={@url}></iframe>|,
      good: ~s|<.part entry={@entry} />|
    },
    %{
      id: :same_origin_frame,
      on: true,
      pattern: ~r/allow-same-origin/,
      allowed: [],
      use: ~s|sandbox="allow-scripts" alone: a widget never shares Ontic's origin|,
      bad: ~s|<iframe sandbox="allow-scripts allow-same-origin" srcdoc={@doc}>|,
      good: ~s|<iframe sandbox="allow-scripts" srcdoc={@doc}>|
    },
    # An :info toast draws a checkmark, which says that something happened.
    %{
      id: :refusal_as_info,
      on: true,
      on_error: ~w(put_flash flash said)a,
      allowed: [],
      use:
        "put_flash(socket, :error, why): a refusal, or a tap that changed nothing, is no success",
      bad: ~s|def shown(socket, {:error, why}), do: put_flash(socket, :info, why)|,
      good: ~s|def shown(socket, {:error, why}), do: put_flash(socket, :error, why)|
    },
    # Safari styles the whole page again when a style element comes or goes with a part of it.
    # The look's own stands on every page, and an error page has no app.css.
    %{
      id: :style_element,
      on: true,
      pattern: ~r/<style\b/,
      allowed: [
        @shell,
        "lib/ontic_web/components/layouts/root.html.heex",
        "lib/ontic_web/controllers/error_html.ex",
        "lib/ontic_web/artifact_picture.ex"
      ],
      use: "rules in assets/css/app.css",
      bad: ~s|<style phx-no-curly-interpolation>|,
      good: ~s|<div class="reply-block">|
    }
  ]

  @doc "Every rule, in the order the lint runs them."
  def rules, do: @rules

  @impl Mix.Task
  def run(args) do
    {opts, rest} = OptionParser.parse!(args, strict: [root: :string, only: :keep, all: :boolean])

    rest == [] ||
      Mix.raise(
        "ontic.lint.controls takes no paths, got: #{Enum.join(rest, " ")}; use --root DIR"
      )

    root = Keyword.get(opts, :root, File.cwd!())
    File.dir?(root) || Mix.raise("ontic.lint.controls: no such directory: #{root}")
    rules = selected(opts)

    files =
      @globs
      |> Enum.flat_map(&Path.wildcard(Path.join(root, &1)))
      |> Enum.map(&Path.relative_to(&1, root))
      |> Enum.sort()

    case for(file <- files, finding <- findings(root, file, rules), do: finding) do
      [] ->
        Mix.shell().info(
          "ontic.lint.controls: #{length(files)} files checked by " <>
            "#{Enum.map_join(rules, ", ", & &1.id)}: no hand-rolled controls"
        )

      found ->
        Mix.raise("""
        ontic.lint.controls found #{length(found)} hand-rolled control(s):
        #{Enum.map_join(found, "\n", &("  " <> &1))}

        docs/design/STYLE.md names the shared component for each.
        """)
    end
  end

  defp selected(opts) do
    only = opts |> Keyword.get_values(:only) |> Enum.map(&rule!/1)

    cond do
      opts[:all] -> @rules
      only != [] -> only
      true -> Enum.filter(@rules, & &1.on)
    end
  end

  defp rule!(name) do
    Enum.find(@rules, &(Atom.to_string(&1.id) == name)) ||
      Mix.raise(
        "ontic.lint.controls: no rule named #{name}; the rules are " <>
          Enum.map_join(@rules, ", ", & &1.id)
      )
  end

  defp findings(root, file, rules) do
    text = File.read!(Path.join(root, file))
    masked = mask(text)
    tags = tags(masked)

    for rule <- rules,
        file not in rule.allowed,
        !rule[:in] or Regex.match?(rule.in, file),
        line <- hits(rule, text, masked, tags) do
      "#{file}:#{line}: #{rule.id}: use #{rule.use}"
    end
  end

  defp hits(%{on_error: names}, text, _masked, _tags) do
    case Code.string_to_quoted(text) do
      {:ok, ast} ->
        ast
        |> error_branches()
        |> Enum.flat_map(&info_calls(&1, names))
        |> Enum.uniq()
        |> Enum.sort()

      {:error, _heex} ->
        []
    end
  end

  defp hits(%{across: pattern}, _text, masked, _tags) do
    for [{start, _length} | _] <- Regex.scan(pattern, masked, return: :index),
        uniq: true,
        do: line_at(masked, start)
  end

  defp hits(%{pattern: pattern} = rule, text, _masked, tags) do
    for [{start, _length} | _] <- Regex.scan(pattern, text, return: :index),
        scope = scope(text, tags, start),
        !rule[:with] or Regex.match?(rule.with, scope),
        !(rule[:unless] && Regex.match?(rule.unless, scope)),
        uniq: true,
        do: line_at(text, start)
  end

  # The bodies of the branches and clauses whose pattern holds {:error, _}.
  defp error_branches(ast) do
    {_ast, bodies} =
      Macro.prewalk(ast, [], fn
        {:->, _, [pattern, body]} = node, acc ->
          {node, if(error?(pattern), do: [body | acc], else: acc)}

        {def, _, [head, [{:do, body} | _]]} = node, acc when def in [:def, :defp] ->
          {node, if(error?(head), do: [body | acc], else: acc)}

        node, acc ->
          {node, acc}
      end)

    bodies
  end

  defp error?(pattern) do
    {_pattern, found?} =
      Macro.prewalk(pattern, false, fn
        {:error, _why} = node, _found? -> {node, true}
        {:{}, _, [:error | _]} = node, _found? -> {node, true}
        node, found? -> {node, found?}
      end)

    found?
  end

  # The lines where `body` calls one of `names` with :info, outside its own branches.
  defp info_calls(body, names) do
    {_body, lines} =
      Macro.prewalk(body, [], fn
        {:->, _, _}, lines ->
          {nil, lines}

        {name, meta, args} = node, lines when is_list(args) ->
          {node,
           if(called(name) in names and :info in args, do: [meta[:line] | lines], else: lines)}

        node, lines ->
          {node, lines}
      end)

    Enum.reverse(lines)
  end

  defp called({:., _, [_module, name]}), do: name
  defp called(name), do: name

  defp line_at(text, offset) do
    text |> binary_part(0, offset) |> :binary.matches("\n") |> length() |> Kernel.+(1)
  end

  # The tag a match sits in, whole, or its line when it sits in no tag.
  defp scope(text, tags, offset) do
    case Enum.find(tags, fn {start, length} -> start <= offset and offset < start + length end) do
      {start, length} ->
        binary_part(text, start, length)

      nil ->
        from = text |> binary_part(0, offset) |> last_newline()
        to = text |> binary_part(offset, byte_size(text) - offset) |> :binary.match("\n")
        to = if to == :nomatch, do: byte_size(text), else: offset + elem(to, 0)
        binary_part(text, from, to - from)
    end
  end

  defp last_newline(head) do
    case :binary.matches(head, "\n") do
      [] -> 0
      found -> found |> List.last() |> elem(0) |> Kernel.+(1)
    end
  end

  # Opening and self-closing tags, as offsets into the masked text, whose
  # expressions and strings hold no < or >.
  defp tags(masked) do
    for [span] <- Regex.scan(~r/<[.:]?[A-Za-z][\w.:-]*[^>]*>/, masked, return: :index), do: span
  end

  @doc """
  `text` with each `<` and `>` inside an expression (`{...}`, `\#{...}`)
  or a string turned into `_`, so every byte keeps its offset. Sigils
  other than ~H are skipped whole, and a comment runs to its line's end.
  """
  def mask(text), do: text |> mask([:top], []) |> Enum.reverse() |> IO.iodata_to_binary()

  defp mask(<<>>, _stack, acc), do: acc

  defp mask(<<?\\, c::utf8, rest::binary>>, [:string | _] = stack, acc),
    do: mask(rest, stack, [<<c::utf8>>, ?\\ | acc])

  defp mask(<<?", rest::binary>>, [:string | stack], acc), do: mask(rest, stack, [?" | acc])

  defp mask(<<?", rest::binary>>, [:heex | stack], acc), do: mask(rest, stack, [?" | acc])

  defp mask(<<"\#{", rest::binary>>, [:string | _] = stack, acc),
    do: mask(rest, [:expr | stack], ["\#{" | acc])

  defp mask(<<c, rest::binary>>, [:string | _] = stack, acc) when c in [?<, ?>],
    do: mask(rest, stack, [?_ | acc])

  defp mask(<<c::utf8, rest::binary>>, [:string | _] = stack, acc),
    do: mask(rest, stack, [<<c::utf8>> | acc])

  defp mask(<<?", ?", ?", rest::binary>>, stack, acc), do: mask(rest, stack, [~S(""") | acc])

  defp mask(<<"~H\"\"\"", rest::binary>>, stack, acc), do: mask(rest, stack, [~S(~H""") | acc])

  defp mask(<<"~H\"", rest::binary>>, stack, acc), do: mask(rest, [:heex | stack], ["~H\"" | acc])

  defp mask(<<?~, sigil, rest::binary>> = all, stack, acc)
       when sigil in ?a..?z or sigil in ?A..?Z do
    case skip_sigil(rest) do
      {:ok, length} ->
        mask(binary_part(all, length + 2, byte_size(all) - length - 2), stack, [
          binary_part(all, 0, length + 2) | acc
        ])

      :error ->
        mask(rest, stack, [sigil, ?~ | acc])
    end
  end

  defp mask(<<"# ", _::binary>> = all, stack, acc) do
    {comment, rest} = split_line(all)
    mask(rest, stack, [comment | acc])
  end

  defp mask(<<?", rest::binary>>, stack, acc), do: mask(rest, [:string | stack], [?" | acc])
  defp mask(<<?{, rest::binary>>, stack, acc), do: mask(rest, [:expr | stack], [?{ | acc])
  defp mask(<<?}, rest::binary>>, [:expr | stack], acc), do: mask(rest, stack, [?} | acc])

  defp mask(<<c, rest::binary>>, [:expr | _] = stack, acc) when c in [?<, ?>],
    do: mask(rest, stack, [?_ | acc])

  defp mask(<<c::utf8, rest::binary>>, stack, acc), do: mask(rest, stack, [<<c::utf8>> | acc])
  defp mask(<<c, rest::binary>>, stack, acc), do: mask(rest, stack, [c | acc])

  defp split_line(text) do
    case :binary.match(text, "\n") do
      {at, _} -> {binary_part(text, 0, at), binary_part(text, at, byte_size(text) - at)}
      :nomatch -> {text, ""}
    end
  end

  @closers %{?( => ?), ?[ => ?], ?{ => ?}, ?< => ?>, ?/ => ?/, ?| => ?|, ?" => ?", ?' => ?'}

  # The length of a sigil's name, body and modifiers after its ~ and first
  # letter, or :error when no delimiter follows.
  defp skip_sigil(rest) do
    name = rest |> :binary.bin_to_list() |> Enum.take_while(&(&1 in ?A..?Z)) |> length()
    body = binary_part(rest, name, byte_size(rest) - name)

    with <<open, _::binary>> <- body,
         {:ok, close} <- Map.fetch(@closers, open),
         {:ok, length} <- sigil_body(body, open, close) do
      mods = body |> binary_part(length, byte_size(body) - length) |> :binary.bin_to_list()
      {:ok, name + length + Enum.count(Enum.take_while(mods, &(&1 in ?a..?z)))}
    else
      _ -> :error
    end
  end

  defp sigil_body(<<?", ?", ?", rest::binary>>, ?", ?") do
    case :binary.match(rest, ~S(""")) do
      {at, _} -> {:ok, at + 6}
      :nomatch -> :error
    end
  end

  defp sigil_body(<<_open, rest::binary>>, _open_char, close), do: closing(rest, close, 1)

  defp closing(<<?\\, _, rest::binary>>, close, n), do: closing(rest, close, n + 2)
  defp closing(<<c, _::binary>>, close, n) when c == close, do: {:ok, n + 1}
  defp closing(<<_, rest::binary>>, close, n), do: closing(rest, close, n + 1)
  defp closing(<<>>, _close, _n), do: :error
end
