defmodule OnticWeb.Components.Surfaces do
  @moduledoc """
  Things that hold or float over content (docs/design/STYLE.md, Placement;
  ontic.web.shell.req.placement), imported into every LiveView and
  component through `OnticWeb`'s html_helpers:

    * `toasts/1`, the stack, and `toast/1`, one toast with its Undo and
      Dismiss. The stack floats on the top layer above the page's bottom
      dock: a thread's composer and its ask pill, a sticky save bar, and
      otherwise the phone's tab bar or the bottom of the desk page;
    * `ask_pill/1`, the "your call" signal above the composer;
    * `sheet/1`, what opens over the page: a bottom sheet on the phone, and
      on the desk a popover under its trigger, a drawer from the right
      edge or a panel inline beside the rows; `menu/1`, a trigger and its
      items; `combobox/1`, a list that filters as they type in a field
      and keeps focus in it; all three run on the one .Overlay hook,
      which owns Escape and the outside tap;
    * `refusal/1`, a refused change inside the card whose control was
      refused;
    * `reveal/1`, the one Reveal hook that brings an element into the band
      between the sticky top and the dock, focuses it and flashes it;
    * `row_menus/1`, the one .RowMenu listener that opens a list's rows'
      context menus (`context_menu/1`).

  Anything here that is fixed, sticky or absolute takes an opaque fill
  (raised or safe-ink), never an alpha token, so nothing reads through it,
  and sits on a named layer from app.css (layer-menu, layer-sheet,
  layer-toast), never a z-index.
  """
  use Phoenix.Component

  import OnticWeb.CoreComponents, only: [button: 1, icon: 1, input: 1]

  import OnticWeb.Components.Controls,
    only: [icon_button: 1, segmented: 1, spinner: 1, failure: 1, kbd: 1, shortcut_key: 1]

  alias Phoenix.LiveView.JS

  ## Toasts

  @doc """
  The toast stack, #toasts: the flash as an info or error toast with no
  Undo, or with Undo when the flash is a map naming its event
  (`OnticWeb.Live.Shell.undo_flash/3`), the look toast with Undo, a
  page's own toasts (the inner block), and the one that says the browser
  loses writes (assets/js/stored_drafts.js), all on the safe tokens
  (ontic.web.shell.req.toast_undo).

  Layouts.app renders the one stack on every page, fixed on layer-toast
  and after the page, so no scrim, sheet or panel ever covers a toast or
  its Undo. On the phone the .DockStack hook stands it under the page's
  sticky header, or at the top of the screen over an open sheet, so it
  never lies on the buttons under the thumb. On the desk `dock` says what
  sits at the bottom of the page: `:tabbar`, the default, puts the stack
  at the bottom; with `:composer` or `:save_bar` the hook stands it above
  the highest visible `[data-band=bottom]` (a thread's #composer-dock, a
  sticky save bar) and the composer's ask pill, so a toast never covers
  the composer, the pill or a save button.
  """
  attr :flash, :map, required: true
  attr :look_toast, :map, default: nil
  attr :dock, :atom, default: :tabbar, values: [:tabbar, :composer, :save_bar]
  slot :inner_block

  def toasts(assigns) do
    ~H"""
    <div
      id="toasts"
      aria-live="polite"
      data-dock={@dock}
      phx-hook=".DockStack"
      class={[
        "pointer-events-none fixed inset-x-0 bottom-7 layer-toast flex flex-col items-center gap-2 px-4 desk:pl-(--o-sidebar-shown) desk:ml-(--o-sp-14)",
        "max-desk:top-13 max-desk:bottom-auto"
      ]}
    >
      <.toast
        :for={{kind, message} <- flashes(@flash)}
        id={"toast-#{kind}"}
        kind={kind}
        phx-hook="Toast"
        data-key={kind}
        undo={message.undo}
        undo_value={message.undo_value}
        dismiss={JS.push("lv:clear-flash", value: %{key: kind})}
      >
        {message.text}
      </.toast>
      <.toast
        :if={@look_toast}
        id="look-toast"
        icon="hero-swatch-mini"
        undo={if(@look_toast[:undo?] != false, do: "look-undo")}
        undo_value={%{n: @look_toast.n}}
        dismiss="look-toast-dismiss"
      >
        <b class="font-semibold">{@look_toast.who}</b> {@look_toast.what}
      </.toast>
      {render_slot(@inner_block)}
      <div id="drafts-failing" phx-hook=".DraftsFailing" phx-update="ignore" hidden>
        <.toast
          id="drafts-failing-toast"
          icon="hero-exclamation-circle-mini"
          dismiss={JS.dispatch("ontic:drafts-told")}
        >
          This app cannot save right now. Copy unsent text, then quit and reopen it.
        </.toast>
      </div>
    </div>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".DraftsFailing">
      // Stays from page to page until Dismiss, and never comes a second time in this tab.
      import {draftsFailing, draftsTold} from "@/js/stored_drafts.js"
      export default {
        mounted() {
          this.show = () => { this.el.hidden = !draftsFailing() }
          window.addEventListener("ontic:drafts-failing", this.show)
          this.el.addEventListener("ontic:drafts-told", () => { draftsTold(); this.show() })
          this.show()
        },
        destroyed() { window.removeEventListener("ontic:drafts-failing", this.show) }
      }
    </script>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".DockStack">
      // On the phone the stack stands GAP px under the page's sticky top
      // ([data-band=top]), away from the buttons under the thumb, or at the
      // viewport's top while a sheet covers that header. A sheet that reaches up
      // there, as with the keyboard open, has it under its own top row, so
      // its tabs and its Close stay free, or stands over the keyboard where it
      // would cover the field with the cursor. On the desk a docked
      // stack (data-dock composer or save_bar) stands GAP px above the page's
      // dock: the highest visible [data-band=bottom] (the composer's dock, a
      // save bar) or the ask pill over the composer. It moves when the stack,
      // a dock or a sheet changes size, when a sheet opens or closes
      // (ontic:layers from the .Overlay hook), when the page scrolls (a save
      // bar not yet stuck rides the page) and when the window resizes.
      const GAP = 8, HIT = 44
      const FIELD = "input, textarea, select, [contenteditable]"
      const phone = matchMedia("(width < 47.5625rem)")
      const shown = el => { const r = el.getBoundingClientRect(); return r.width > 0 && r.height > 0 }
      const bottomSheet = (el, bottom) => {
        const r = el.getBoundingClientRect()
        return getComputedStyle(el).position === "fixed" && r.width >= window.innerWidth - 1 && r.bottom >= bottom - 1
      }
      // Where the row with the sheet's tabs and its Close ends, also while the sheet slides in.
      const topRow = sheet => {
        const top = sheet.getBoundingClientRect().top
        const ends = [...sheet.querySelectorAll("[aria-label^=Close], .o-phone-tabs")].filter(shown)
          .map(el => el.parentElement.getBoundingClientRect().bottom - top).filter(end => end < 3 * HIT)
        return sheet.offsetTop + Math.max(0, ...ends)
      }
      export default {
        mounted() {
          this.watched = new WeakSet()
          this.queue = () => { this.frame ||= requestAnimationFrame(() => { this.frame = null; this.place() }) }
          this.sizes = new ResizeObserver(this.queue)
          this.sizes.observe(this.el)
          // A sheet scrolls its field under the stack, or out from under it.
          this.scrolled = e => { if (e.target.id === "main" || this.el.offsetHeight) this.queue() }
          document.addEventListener("scroll", this.scrolled, {passive: true, capture: true})
          document.addEventListener("focusin", this.queue)
          window.addEventListener("resize", this.queue)
          window.visualViewport?.addEventListener("resize", this.queue)
          window.visualViewport?.addEventListener("scroll", this.queue)
          window.addEventListener("ontic:layers", this.queue)
          this.place()
        },
        updated() { this.place() },
        destroyed() {
          this.sizes.disconnect()
          document.removeEventListener("scroll", this.scrolled, {capture: true})
          document.removeEventListener("focusin", this.queue)
          window.removeEventListener("resize", this.queue)
          window.visualViewport?.removeEventListener("resize", this.queue)
          window.visualViewport?.removeEventListener("scroll", this.queue)
          window.removeEventListener("ontic:layers", this.queue)
          if (this.frame) cancelAnimationFrame(this.frame)
        },
        // Where the field with the cursor lies at `top`, the stack stands at the lower end, over the keyboard.
        clear(top, bottom) {
          const field = document.activeElement?.matches(FIELD) && document.activeElement.getBoundingClientRect()
          const size = Math.max(this.el.offsetHeight, HIT), low = bottom - size
          const hides = at => field && field.top < at + size && field.bottom > at
          return hides(top) && low > top && !hides(low) ? low : top
        },
        place() {
          const docks = [...document.querySelectorAll("[data-band=bottom], #ask-pill")]
          const tops = [...document.querySelectorAll("[data-band=top]")]
          const sheets = [...document.querySelectorAll(".o-sheet")]
          for (const el of [...docks, ...tops, ...sheets]) if (!this.watched.has(el)) { this.watched.add(el); this.sizes.observe(el) }
          const viewport = window.visualViewport
          const inset = viewport?.offsetTop ?? 0
          const root = getComputedStyle(document.documentElement)
          const height = viewport?.height || parseFloat(root.getPropertyValue("--o-vv-h")) ||
            window.innerHeight - (parseFloat(root.getPropertyValue("--o-kb-h")) || 0)
          const bottom = Math.min(window.innerHeight, inset + height)
          if (phone.matches) {
            const covers = sheets.filter(el => el.dataset.state !== "closed" && shown(el) && bottomSheet(el, bottom))
            const reach = inset + GAP + Math.max(this.el.offsetHeight, HIT)
            const under = Math.max(inset, ...(covers.length
              ? covers.filter(el => !("under" in el.dataset) && el.offsetTop < reach).map(topRow)
              : tops.filter(shown).map(el => el.getBoundingClientRect().bottom)))
            this.js().setAttribute(this.el, "style", "top: " + Math.round(this.clear(under + GAP, bottom - GAP)) + "px")
            return
          }
          if (this.el.dataset.dock === "tabbar") {
            if (this.el.hasAttribute("style")) this.js().removeAttribute(this.el, "style")
            return
          }
          const want = window.innerHeight - Math.min(bottom, ...docks.filter(shown).map(el => el.getBoundingClientRect().top)) + GAP
          const room = Math.max(GAP, window.innerHeight - inset - this.el.offsetHeight - GAP)
          this.js().setAttribute(this.el, "style", "bottom: " + Math.round(Math.min(want, room)) + "px")
        }
      }
    </script>
    """
  end

  # A flash is its words, or a map with Undo: `%{text: words, undo: event,
  # undo_value: values}` (`OnticWeb.Live.Shell.undo_flash/3`), so a page
  # puts an Undo toast with put_flash and no stack of its own.
  defp flashes(flash) do
    for kind <- [:info, :error],
        message <- flash |> Phoenix.Flash.get(kind) |> List.wrap(),
        do: {kind, flash_message(message)}
  end

  defp flash_message(%{text: text} = message),
    do: %{text: text, undo: message[:undo], undo_value: message[:undo_value] || %{}}

  defp flash_message(text), do: %{text: text, undo: nil, undo_value: %{}}

  @doc """
  One toast on the safe tokens: its icon, the text in `#<id>-text`, Undo
  when `undo` names the event that reverses the action (with
  `undo_value` as its phx-value-*), one more `action`, and Dismiss. Each is a
  44 px hit target on the phone. An error toast is role alert, the rest
  role status. Other attributes, such as a hook, go on the toast.
  """
  attr :id, :string, required: true
  attr :kind, :atom, default: :info, values: [:info, :error]
  attr :icon, :string, default: nil
  attr :undo, :any, default: nil, doc: "the event or JS Undo sends; nil draws no Undo"
  attr :undo_value, :map, default: %{}, doc: "Undo's phx-value-* pairs"
  attr :dismiss, :any, required: true, doc: "the event or JS Dismiss sends"
  attr :rest, :global
  slot :inner_block, required: true

  slot :action, doc: "one more button beside the words, such as Run now" do
    attr :id, :string, required: true
    attr :click, :any, required: true, doc: "the event or JS it sends"
  end

  def toast(assigns) do
    assigns =
      assign(assigns,
        icon: assigns.icon || toast_icon(assigns.kind),
        values:
          for({key, value} <- assigns.undo_value, into: %{}, do: {:"phx-value-#{key}", value})
      )

    ~H"""
    <div
      id={@id}
      role={if(@kind == :error, do: "alert", else: "status")}
      class="pointer-events-auto flex max-w-(--o-layout-toast) items-center gap-2.5 rounded-lg bg-safe-ink py-2 pr-2 pl-3.5 text-body-sm leading-meta font-medium text-safe-canvas shadow-pop animate-toast-in"
      {@rest}
    >
      <.icon name={@icon} class="size-4.5 shrink-0" />
      <span id={@id <> "-text"} class="min-w-0 flex-1 wrap-anywhere py-1">
        {render_slot(@inner_block)}
      </span>
      <.toast_button :for={action <- @action} id={action.id} phx-click={action.click}>
        {render_slot(action)}
      </.toast_button>
      <.toast_button :if={@undo} id={@id <> "-undo"} phx-click={@undo} {@values}>
        Undo
      </.toast_button>
      <.icon_button
        id={@id <> "-dismiss"}
        icon="hero-x-mark-mini"
        label="Dismiss"
        size="sm"
        tone={:on_safe}
        phx-click={@dismiss}
      />
    </div>
    """
  end

  attr :id, :string, required: true
  attr :rest, :global
  slot :inner_block, required: true

  defp toast_button(assigns) do
    ~H"""
    <button
      id={@id}
      type="button"
      data-kind="safe"
      class="ml-2 inline-flex min-h-(--o-hit) shrink-0 cursor-pointer items-center rounded-sm bg-safe-wash px-3 text-meta font-semibold text-safe-canvas hover:bg-safe-wash-hover desk:min-h-8"
      {@rest}
    >
      {render_slot(@inner_block)}
    </button>
    """
  end

  defp toast_icon(:error), do: "hero-exclamation-circle-mini"
  defp toast_icon(:info), do: "hero-check-circle-mini"

  ## The ask pill

  @doc """
  The pill above the composer that says a call waits on the owner out of view:
  the turn diamond, its words and an arrow toward the object (`dir` :up or
  :down). It is opaque (raised, ringed in turn, turn-ink words) and a
  stadium (rounded-full), so the thread never reads through it. The
  composer renders one in a template, and its .AskPill hook clones it
  with the words and the arrow it needs.
  """
  attr :id, :string, default: "ask-pill-button"
  attr :text, :string, default: ""
  attr :dir, :atom, default: :down, values: [:up, :down]

  def ask_pill(assigns) do
    ~H"""
    <button
      id={@id}
      type="button"
      data-dir={@dir}
      class="group/pill pointer-events-auto inline-flex min-h-(--o-hit) max-w-full min-w-0 cursor-pointer items-center gap-2 rounded-full bg-raised px-4 text-meta font-semibold text-turn-ink shadow-raise ring-1 ring-turn desk:min-h-(--o-control-sm)"
    >
      <span aria-hidden="true" class="size-2 shrink-0 rotate-45 bg-turn"></span>
      <span data-pill-text class="min-w-0 truncate">{@text}</span>
      <.icon
        name="hero-arrow-up-micro"
        class="hidden size-4 shrink-0 group-data-[dir=up]/pill:block"
      />
    </button>
    """
  end

  ## Sheets and menus

  @doc """
  A sheet: what opens over the page where the owner is (docs/design/STYLE.md,
  Placement; ontic.web.shell.req.sheets_and_menus). On the phone it is a
  bottom sheet with a grab bar over a scrim. It fits its content, or with
  `detents={[:medium, :large]}` it opens at 64 percent of the screen
  and its grab bar drags it up to 92 percent, with the two the other way
  round it opens at 92 and drags down to 64, or with `detents={[:large]}`
  it opens at 92 percent and stays there, or with `detents={[:full]}`
  it fills the screen (the diff). A drag down past half its
  height closes it. On the desk `desk` places it:

    * `:popover`, under its trigger: below the positioned box it renders
      in, its right edge under `anchor`'s (`align` :end) or its left
      edge at `anchor`'s (`:start`), with no scrim. With `follow` it
      opens right under `anchor` itself, for a trigger outside the box it
      renders in (a reference inside a paragraph), held inside that box's
      width, and above `anchor` when the room under it, down to the dock,
      is short. `width` is `:pop` (layout-pop, a menu's width) or
      `:panel` (layout-panel) for a definition list or a picker, which
      never fits a menu's width;
    * `:dialog`, centered over the page over a scrim on the desk (at
      `layout-panel` or `layout-pop` width, capped to the viewport height
      with internal scroll), so a form opened from a narrow 360 px drawer
      or near the bottom of the screen never clips past the viewport edge;
    * `:drawer`, over the page from the right edge, over a scrim, at
      every width, so a centered column never moves when it opens.
      With `resizable`, the desk drawer opens at dialog width and remembers
      its dragged width by sheet id. Double-click the edge to reset it;
    * `:inline`, a drawer that from the `panel` breakpoint (1248 px), where
      the rows beside it keep about 480 px, sits in the page beside them,
      sticky under the tabs;
    * `:none`: the sheet is the phone's alone;
    * `:flow`, part of the page: its content always shows where it stands,
      with no box, as a filter bar's chips.

  The server opens a sheet by rendering it and closes it on `close`, an event
  name or a JS command (`JS.patch/1` for a sheet the URL holds). With `back`
  that close steps back to an earlier view inside the sheet, so the hook runs
  it without hiding the sheet or playing its exit. A sheet
  with no `close` is the browser's: it renders closed, `open_sheet/2` opens
  it and the hook closes it, and `trigger` names the control that opens it,
  which reads aria-expanded.

  On the phone each bottom sheet owns a history entry at the page's own
  address (docs/design/STYLE.md, Phone sheets): the back gesture or a swipe
  back closes the top sheet and the page stays, and a sheet closed any other
  way pops its own entry; sheets that close in turn step back one entry at a
  time. An entry whose sheet left with a navigation stays where it is, and a
  reload that lands on one steps back over it. A sheet whose close patches
  the URL keeps the URL's entry instead. `preopen` makes a stand-in that shows on the phone
  while a click that names it as `JS.push`'s loading target waits for the
  server; a server sheet with `stand_in` takes that stand-in's place, detent
  and history entry when it renders, without sliding in again. A stand-in
  closed while it waits stays closed, and the sheet that arrives in its
  place closes itself. `stacked` draws no scrim on the phone and opens at
  the detent of the sheet under it, for a sheet pushed in place over another. A detail shown inside a sheet under a
  `data-sheet-step` row owns an entry of its own, and the back gesture
  presses that row's `data-sheet-back` button.

  The one .Overlay hook runs every sheet and menu: focus moves in on open
  (to `focus` when given), Escape or a pointer down outside closes it, and
  focus goes back to the trigger. `focus` never lands on a button that
  acts: one whose intent is anything but tertiary leaves focus on the sheet
  itself, so a reflex Enter never confirms what the sheet asks about. A
  held Escape closes one layer. A pointer down on `keep`, on the trigger or
  in #toasts is never an outside tap: the toasts float above every sheet,
  so a tap on Undo must not close the sheet under the finger. The sheet and
  its scrim sit on layer-sheet, under layer-toast. `pad` false leaves the
  layout to the inner block: a header, a body that scrolls, a footer.
  """
  attr :id, :string, required: true

  attr :close, :any,
    default: nil,
    doc: "the event or JS that closes a sheet the server opened; nil for one the browser opens"

  attr :open, :boolean,
    default: true,
    doc: "with `close`, false keeps a sheet the server opens in the page, closed"

  attr :trigger, :string, default: nil, doc: "a selector for the control that opens it"
  attr :keep, :string, default: nil, doc: "a selector a pointer down on closes nothing"

  attr :focus, :string,
    default: nil,
    doc: "a selector inside the sheet that takes focus on open: a field or a tertiary button"

  attr :desk, :atom,
    default: :popover,
    values: [:popover, :drawer, :dialog, :inline, :none, :flow]

  attr :resizable, :boolean, default: false
  attr :anchor, :string, default: nil, doc: "the trigger a desk popover lines up under"
  attr :align, :atom, default: :end, values: [:start, :end]

  attr :width, :atom,
    default: :pop,
    values: [:pop, :panel],
    doc:
      "a desk popover's width: :pop (layout-pop) for menus and short lists, :panel (layout-panel) for a definition list or a picker"

  attr :follow, :boolean,
    default: false,
    doc: "a desk popover opens right under anchor, or above it when the room is short"

  attr :whole, :boolean,
    default: false,
    doc: "a following popover covers its anchor when neither side has room for all of it"

  attr :top_boundary, :string,
    default: nil,
    doc: "a selector for another element a following popover stays below"

  attr :detents, :list,
    default: [],
    doc:
      "[] fits the content; [:medium, :large] opens at 64 percent and drags to 92; [:large, :medium] opens at 92 and drags to 64; [:large] opens at 92; [:full] fills the screen"

  attr :key, :string,
    default: nil,
    doc: "what it shows; a new key brings an inline sheet into view"

  attr :pad, :boolean, default: true

  attr :back, :boolean,
    default: false,
    doc: "close steps back to an earlier view in the sheet, so the sheet stays open"

  attr :header_clear, :boolean, default: false, doc: "cap the phone sheet below the sticky header"

  attr :preopen, :boolean,
    default: false,
    doc:
      "on the phone it shows while a click that names it as JS.push's loading target waits for the server: the stand-in for a sheet the server renders"

  attr :stand_in, :string,
    default: nil,
    doc:
      "the id of a preopen sheet that shows in its place until the server renders it; it takes over that sheet's place and history entry without sliding in again"

  attr :stacked, :boolean,
    default: false,
    doc:
      "on the phone it opens in place over another open sheet, a push: it draws no scrim of its own and takes that sheet's detent"

  attr :search, :boolean,
    default: true,
    doc: "the phone's Search beside the grab bar, since a sheet covers the page's own"

  attr :class, :any, default: nil
  attr :rest, :global
  slot :inner_block, required: true

  def sheet(assigns) do
    assigns = assign(assigns, close_js: assigns.close && close_js(assigns.close))

    ~H"""
    <div
      id={@id <> "-scrim"}
      data-scrim
      aria-hidden="true"
      class={[
        "o-scrim fixed inset-0 layer-sheet bg-scrim",
        scrim_desk(@desk),
        @stacked && "max-desk:hidden"
      ]}
    >
    </div>
    <section
      id={@id}
      phx-hook=".Overlay"
      data-state={if(@close && @open, do: "open", else: "closed")}
      data-preopen={@preopen}
      data-stand-in={@stand_in}
      data-stacked={@stacked}
      data-close={@close_js}
      data-back={@back}
      data-trigger={@trigger}
      data-keep={@keep}
      data-focus={@focus}
      data-anchor={@anchor}
      data-align={@align}
      data-follow={@follow}
      data-whole={@whole}
      data-top-boundary={@top_boundary}
      data-detents={@detents != [] && Enum.join(@detents, " ")}
      data-key={@key}
      data-header-clear={@header_clear || @class == "o-inspector" || @id == "ticket-drawer"}
      data-phone-only={@desk == :none && @header_clear}
      tabindex="-1"
      class={[
        "o-sheet layer-sheet bg-raised outline-none",
        @id == "more-sheet" && "[&_#more-focus>p]:text-body",
        "max-desk:fixed max-desk:inset-x-0 max-desk:bottom-0 max-desk:shadow-sheet",
        :full not in @detents && "max-desk:rounded-t-sheet",
        @detents != [] &&
          cond do
            :full in @detents -> "max-desk:h-dvh max-desk:pt-safe"
            hd(@detents) == :medium -> "max-desk:h-sheet-medium"
            true -> "max-desk:h-11/12"
          end,
        sheet_desk(@desk, @align, @width, @follow),
        if(@pad,
          do: "grid content-start gap-3 px-4 pb-safe-sheet desk:p-3.5",
          else: "flex min-w-0 flex-col overflow-hidden"
        ),
        @class
      ]}
      {@rest}
    >
      <div
        data-sheet-grab
        class="relative flex h-(--o-hit) shrink-0 cursor-grab touch-none items-center justify-center in-data-keyboard-open:h-4 desk:hidden"
      >
        <span class="h-1 w-9 rounded-full bg-line-strong" aria-hidden="true"></span>
        <.icon_button
          :if={@search}
          id={@id <> "-search"}
          label="Search"
          icon="hero-magnifying-glass"
          phx-click={open_sheet("palette")}
          aria-haspopup="dialog"
          aria-controls="palette"
          data-sheet-search
          class={[
            "absolute top-0 in-data-keyboard-open:hidden",
            if(@pad, do: "-right-2", else: "right-2")
          ]}
        />
      </div>
      <div
        :if={@resizable && @desk == :drawer}
        id={@id <> "-resize"}
        data-drawer-resize
        role="separator"
        aria-label="Drawer width"
        aria-orientation="vertical"
        aria-valuemax="85"
        aria-controls={@id}
        tabindex="0"
        title="Drag to resize. Double-click to reset."
        class="group/resize absolute inset-y-0 left-0 hidden w-3 cursor-ew-resize touch-none items-center justify-center select-none desk:flex"
      >
        <span class="h-9 w-0.75 rounded-full bg-edge group-hover/resize:bg-ink group-focus-visible/resize:bg-ink">
        </span>
      </div>
      {render_slot(@inner_block)}
    </section>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".Overlay">
      import {actionOf, keyOf} from "@/js/shortcuts.js"
      import {terminalHas} from "@/js/terminal_focus.js"
      // The one hook behind every sheet, menu and combobox (Surfaces.sheet/1,
      // menu/1, combobox/1). A combobox keeps focus in its field (the
      // trigger): it takes no focus on open, Escape in that field closes
      // it, and its list is measured on open only, never while they type.
      // data-state="open" is open: a sheet the server renders comes open, and
      // one the browser holds (More, a menu) opens when a JS command flips it.
      // On open focus moves in (data-focus, a menu's checked or first item,
      // else the layer) and a browser-held layer's trigger reads
      // aria-expanded. data-focus never lands on a button that acts (any
      // intent but tertiary), so Enter on open never confirms anything.
      // Escape closes the top open layer, and a held Escape's repeats close
      // nothing more; a pointer down
      // outside closes each layer it lands outside of, except on data-keep,
      // the trigger or #toasts, which float above every layer. Closing runs
      // data-close (the server's event or patch) or flips data-state back,
      // and focus goes back to the trigger. A phone sheet drags by its grab
      // bar: between 64 and 92 percent with data-detents, and down past half
      // its height to close. A flick goes straight down to close or up to
      // the tall detent. With data-detents="large" alone it opens at and
      // settles back to 92, and with "full" to the whole screen. Every open, close and settle sends ontic:layers
      // on window, so the toast stack can stand above the sheet. A desk
      // popover with data-follow opens at its anchor, not under its box. A
      // context menu (data-x, data-y) opens at its point; an item with
      // data-copy-menu writes its text to the clipboard inside the click,
      // and the row or button it opened on (data-opener) reads
      // aria-expanded while it is open, so that row wears its ring and that
      // button lights ink.
      // (Not data-copy: app.js stops that click in capture, and the pick's
      // close and toast would never run.) A phone bottom sheet owns a
      // history entry, and a preopen stand-in hands its place to the sheet
      // the server renders over it (entries and enter, below).
      const open = []
      const GAP = 8
      const ITEMS = "[role^=menuitem]:not(:disabled)"
      const ACTS = "[data-intent]:not([data-intent=tertiary])"
      const phone = () => window.matchMedia("(width < 47.5625rem)").matches
      const coarse = () => window.matchMedia("(hover: none) and (pointer: coarse)").matches
      const ctxSheet = () => phone() || (coarse() && window.innerHeight < 500)
      const editing = () => {
        const active = document.activeElement
        return !!(active?.matches("textarea:read-write, input:read-write") || active?.isContentEditable)
      }
      // Preserve the last unzoomed viewport metrics while pinch-zoomed so open sheets
      // neither shrink nor jump during two-finger zoom, and sheets opened while zoomed size cleanly.
      // Compare layout clientWidth rather than window.innerWidth because iOS Safari shrinks
      // innerWidth and innerHeight with visualViewport.scale during pinch zoom.
      let unzoomed = null
      const metrics = () => {
        const viewport = window.visualViewport
        const live = !!viewport && viewport.height >= 80
        const zoomed = !!viewport && viewport.scale > 1.01
        const docW = document.documentElement.clientWidth || 0
        const docH = document.documentElement.clientHeight || 0
        const fallbackH = window.innerHeight >= 80 ? window.innerHeight : docH
        if (!zoomed) {
          const height = live ? viewport.height : fallbackH
          const offsetTop = live ? viewport.offsetTop : 0
          const kb = document.documentElement.hasAttribute("data-keyboard-open")
          unzoomed = {height, offsetTop, innerHeight: window.innerHeight, docW, live, kb}
          return unzoomed
        }
        if (unzoomed?.kb && !editing()) unzoomed = null
        if (unzoomed && unzoomed.docW === docW) return unzoomed
        const layoutH = docH >= 80 ? docH : fallbackH
        return {height: layoutH, offsetTop: 0, innerHeight: layoutH, docW, live: false, kb: false}
      }
      const vh = () => metrics().height
      metrics()
      const trackViewport = () => { if ((window.visualViewport?.scale ?? 1) <= 1.01) metrics() }
      window.addEventListener("resize", trackViewport)
      window.addEventListener("ontic:viewport", trackViewport)
      window.visualViewport?.addEventListener("resize", trackViewport)
      window.visualViewport?.addEventListener("scroll", trackViewport)
      const still = () => window.matchMedia("(prefers-reduced-motion: reduce)").matches
      const shown = el => el.getClientRects().length > 0
      const headerBottom = () => Math.max(0, ...[...document.querySelectorAll("[data-band=top]")]
        .filter(shown).map(el => el.getBoundingClientRect().bottom))
      const announce = () => window.dispatchEvent(new CustomEvent("ontic:layers"))
      // The palette and the shortcuts each sit in a <dialog data-top-layer>, which showModal lifts
      // over every sheet, menu, annotator and expanded widget: the browser's
      // top layer draws the last dialog opened on top, and nothing below it
      // takes a tap or a key. The page must not notice, so what lies below
      // hears no blur or focus while the dialog takes focus and gives it back.
      const TEXT = "input, textarea, select, [contenteditable]"
      // The line of a waiting thing in its thread, when it has the keyboard.
      const marker = () => document.activeElement?.closest?.("[data-marker]")
      let palette = null, quiet = null
      // A layer its close has hidden stays on the page until the server answers, and the
      // link that opened it still leads to its close. A tap on that link opens it again
      // (data-reopen, the address that opens it), but the tap that closed it does not.
      let leaving = null
      window.addEventListener("click", e => {
        const link = e.target.closest?.('a[data-reopen][aria-expanded="true"]')
        const layer = leaving?.layer
        if (!link || !layer?.el.isConnected || layer.isOpen || link.getAttribute("aria-controls") !== layer.el.id) return
        const own = leaving.tapped && link.contains(leaving.tapped)
        leaving.tapped = null
        if (own) return
        if (!layer.closeTimer) return link.setAttribute("href", link.dataset.reopen)
        // The server has not heard of the close yet, so there is nothing to ask it.
        e.preventDefault()
        e.stopImmediatePropagation()
        clearTimeout(layer.closeTimer)
        layer.closeTimer = null
        layer.closing = false
        layer.el.classList.remove("o-drawer-closing")
        layer.enter()
      }, true)
      // A press on a sheet's grab bar starts its drag (grab). One listener for the life of the
      // page hears it for all sheets: Safari styles the whole page again when a sheet that comes
      // later puts a listener of its own on its bar.
      const grabs = new WeakMap()
      document.addEventListener("pointerdown", e => {
        grabs.get(e.target.closest?.("[data-sheet-grab]"))?.(e)
      }, true)
      for (const type of ["blur", "focusout", "focus", "focusin"]) {
        window.addEventListener(type, e => {
          if (quiet && e.target instanceof Node && !quiet.contains(e.target)) e.stopImmediatePropagation()
        }, true)
      }
      // The tap that closes a context menu presses nothing under it. A drag or a
      // hold sends no click, so the next touch lets go of it.
      const swallow = () => {
        const ends = ["pointercancel", "pointerdown"]
        const done = () => {
          window.removeEventListener("click", eat, true)
          for (const type of ends) window.removeEventListener(type, done, true)
        }
        const eat = e => {
          e.preventDefault()
          e.stopImmediatePropagation()
          done()
        }
        window.addEventListener("click", eat, true)
        for (const type of ends) window.addEventListener(type, done, true)
      }
      const quietly = (host, act) => {
        quiet = host
        try { act() } finally { quiet = null }
      }
      const search = () => {
        if (!palette) return
        if (!palette.isOpen) palette.js().setAttribute(palette.el, "data-state", "open")
        palette.el.dispatchEvent(new CustomEvent("overlay:focus"))
        palette.el.querySelector(palette.el.dataset.focus)?.select()
      }
      // A widget's frame passes the key on (part_components.ex).
      window.addEventListener("ontic:search", search)
      // comeback.js asks what is open when the palette leads to another page.
      window.addEventListener("ontic:open-layers", e => {
        for (const layer of open) if (!layer.host && !layer.inline() && shown(layer.el)) e.detail.push(layer)
      })
      // A phone bottom sheet owns a history entry (docs/design/STYLE.md,
      // Phone sheets). It pushes one at the page's own address on open, so a
      // swipe back or the back gesture closes the top sheet and the page
      // stays, and a sheet closed any other way pops its entry (release).
      // LiveView ignores these pops, since the path and query stay the same.
      // An entry whose sheet left with a navigation stays where it is.
      const entries = []
      let minted = 0
      const push = entry => history.pushState({...(history.state || {}), onticSheet: entry}, "", location.href)
      // A sheet that opens while history still steps back over the one before
      // it, as the diff does from More, takes its entry once the step is done.
      // Pushed sooner, the step would pass it, and Back would leave the page.
      const late = []
      const mint = () => {
        const entry = Date.now().toString(36) + "-" + ++minted
        entries.push(entry)
        if (settling) late.push(entry)
        else push(entry)
        return entry
      }
      // A navigation or patch removes sheets and then pushes its own entry,
      // so a sheet that leaves meanwhile keeps its entry, which the way back
      // passes over.
      let moving = false
      const move = on => e => { if (e.detail?.kind === "redirect" || e.detail?.kind === "patch") moving = on }
      window.addEventListener("phx:page-loading-start", move(true))
      window.addEventListener("phx:page-loading-stop", move(false))
      // Entries a sheet gives up leave the stack at once. History steps back
      // over them one at a time once the reply that closed the sheet has
      // pushed any patch of its own, so sheets that close in turn, as Peek's
      // Close all does, never step back twice.
      const released = new Set()
      let settling = false
      // What the last sheet of the panel beside a thread held (panel), until the next one takes it.
      let handed = null
      // What a closing sheet asks of the server runs once history stands still
      // (after_close/3): a patch pushed during the step back would be undone by it.
      const after = []
      window.addEventListener("ontic:after-close", e => after.push(e))
      const ask = () => {
        for (const {target, detail} of settling ? [] : after.splice(0)) palette?.js().push(target, detail.event, {value: detail.value})
      }
      const settle = () => {
        if (settling || moving || !released.has(history.state?.onticSheet)) return
        settling = true
        history.back()
      }
      const release = tokens => {
        for (const t of tokens.filter(Boolean)) {
          released.add(t)
          if (entries.includes(t)) entries.splice(entries.indexOf(t), 1)
        }
        setTimeout(settle)
        setTimeout(ask)
      }
      window.addEventListener("popstate", () => {
        if (settling) {
          settling = false
          settle()
          ask()
          if (!settling) late.splice(0).filter(entry => entries.includes(entry)).forEach(push)
          return
        }
        const at = history.state?.onticSheet
        const keep = at ? entries.indexOf(at) : -1
        // In Safari the sheet that opened this one, as More does with the diff, can close
        // only after this one took its entry. Its own entry then stands between.
        if (released.has(at) && entries.length) return history.back()
        // An entry whose sheet is gone, after a navigation or a reload, holds
        // the page it covered: Back and Forward stay on it.
        if (at && keep < 0) return
        const gone = entries.splice(keep + 1)
        for (const layer of open.slice().reverse()) {
          if (gone.includes(layer.entry) || gone.includes(layer.spare)) layer.close()
          else if (gone.includes(layer.stepEntry)) layer.unstep()
        }
      })
      // A reload with a sheet open lands on that sheet's entry, which no
      // sheet holds now: step back over it, so one Back leaves the page.
      if (history.state?.onticSheet) history.back()
      // A stand-in closed while it waits, by the back gesture, Escape or a
      // tap outside, wears data-cancelled: it stays closed, and the sheet
      // the server renders in its place closes itself when it arrives (sync).
      // The control the owner last pressed. A sheet the server opens mounts after
      // a round trip, and a patch or Safari may have taken focus off what they
      // tapped, so focus goes back to it by this record.
      let pressed = {el: null, at: 0}
      const composerPicker = "#composer-model-picker-button, #composer-effort-picker-button"
      const press = el => {
        if (!el) return
        pressed = {el, at: Date.now()}
        // Save the edit before Safari moves focus off the field.
        if (el.matches(composerPicker) &&
            el.getAttribute("aria-expanded") !== "true") {
          document.getElementById("composer-input")?.dispatchEvent(new Event("composer:pause"))
        }
      }
      document.addEventListener("pointerdown", e => press(e.target.closest?.("a[href], button, [tabindex]")), true)
      document.addEventListener("keydown", e => { if (e.key === "Enter" || e.key === " ") press(document.activeElement) }, true)
      // Register once before the shell mounts its shortcuts. A portalled
      // menu can sit before its drawer in the DOM, so use opening order.
      // It hears every key first, so the key of Search opens the
      // palette whatever holds the keyboard, and Escape closes the palette
      // before a picker or an expanded widget sees it.
      window.addEventListener("keydown", e => {
        if (terminalHas(e)) return
        if (palette && actionOf(keyOf(e)) === "search") {
          e.preventDefault()
          e.stopImmediatePropagation()
          if (!e.repeat) search()
          return
        }
        const over = e.key === "Escape" && !e.isComposing && open.findLast(layer => layer.host)
        if (over) {
          e.preventDefault()
          e.stopImmediatePropagation()
          if (!e.repeat) over.close()
          return
        }
        if (e.key !== "Escape" || e.isComposing || e.defaultPrevented || "picking" in document.documentElement.dataset) return
        // The workbench waits under the Inspector.
        const above = open.filter(layer => !layer.el.hasAttribute("data-under"))
        const top = above.findLast(layer => shown(layer.el) && !layer.inline()) ||
          above.findLast(layer => !layer.focusOutside(document.activeElement)) ||
          (marker() && above.findLast(layer => layer.el.matches(".o-workbench")))
        // A closed workbench gave focus back to its marker. Escape there only leaves the marker,
        // so one Escape too many never stops the agent.
        if (!top && marker()) {
          e.preventDefault()
          e.stopPropagation()
          document.activeElement.blur()
        }
        if (!top) return
        e.preventDefault()
        e.stopPropagation()
        if (e.repeat) return
        // The workbench goes one step at a time: out of the field, whose words stay, back to
        // an earlier view, and then it closes. Beside the text it stays, and only the keys leave it.
        const steps = "steps" in top.el.dataset
        if (steps && document.activeElement?.matches(TEXT) && top.el.contains(document.activeElement))
          return top.el.focus({preventScroll: true})
        const back = steps && top.el.querySelector("[data-escape]")
        if (back) back.click()
        else if ("stands" in top.el.dataset) document.activeElement.blur()
        else top.close()
      }, true)
      export default {
        mounted() {
          this.fills(this.el.matches(".o-panel-wide"))
          this.isOpen = false
          this.closing = false
          this.closeTimer = null
          this.detent = this.start()
          this.key = this.el.dataset.key
          this.host = this.el.closest("dialog[data-top-layer]")
          this.lifts = this.host?.dataset.topLayer === this.el.id
          if (this.lifts) {
            if (this.el.id === "palette") palette = this
            // The phone's back key asks a dialog to close.
            this.host.addEventListener("cancel", e => { e.preventDefault(); this.close() })
            this.host.addEventListener("close", () => { if (this.isOpen) this.close() })
          }
          this.onKey = e => this.keydown(e)
          this.el.addEventListener("overlay:focus", () => {
            this.sync()
            if (this.isOpen) this.focusIn()
          })
          this.el.addEventListener("overlay:sync", () => this.sync())
          this.el.addEventListener("overlay:layout", () => { if (this.isOpen) this.layout() })
          this.onDown = e => this.pointerdown(e)
          this.onFocusIn = () => this.revealFocused()
          this.onFocusOut = () => {
            if ((window.visualViewport?.scale ?? 1) > 1.01) {
              requestAnimationFrame(() => { if (this.isOpen) this.layout() })
            }
          }
          this.onResize = () => {
            this.responsiveTrigger()
            this.layout()
          }
          this.onScroll = e => {
            if (!this.el.contains(e.target)) this.layout()
          }
          this.el.addEventListener("overlay:toggle", () => {
            const command = phone() ? this.el.dataset.phoneOpen : this.el.dataset.menuToggle
            if (this.isOpen) this.resumeComposer()
            if (command) this.js().exec(command)
          })
          this.el.addEventListener("keydown", e => this.arrowOpen(e))
          this.el.addEventListener("click", e => {
            const closer = e.target.closest?.("[data-overlay-close]")
            if (!closer || !this.el.contains(closer)) return
            if (this.shouldAnimateDrawerClose()) {
              e.preventDefault()
              e.stopPropagation()
              this.close()
            }
          }, true)
          // A Copy item writes inside the click, so the browser allows it.
          this.el.addEventListener("click", e => {
            const item = e.target.closest?.("[data-copy-menu]")
            if (item && this.el.contains(item)) {
              const here = "copyHere" in item.dataset ? location.origin : ""
              navigator.clipboard?.writeText(here + item.dataset.copyMenu).catch(() => {})
            }
          })
          this.watch = new MutationObserver(() => this.sync())
          // A preopen sheet also opens on LiveView's loading class (preopened).
          const watched = ["data-state", ..."preopen" in this.el.dataset ? ["class"] : [], ...this.panel() ? ["data-under"] : []]
          this.watch.observe(this.el, {attributes: true, attributeFilter: watched})
          window.addEventListener("resize", this.onResize)
          this.grab()
          this.swipeDown()
          this.resizeDrawer()
          this.responsiveTrigger()
          this.sync()
        },
        // A panel that fills the window takes the Update button along (app.css).
        fills(on) {
          if (on === !!this.filled) return
          this.filled = on
          document.documentElement.toggleAttribute("data-panel-wide", on)
        },
        updated() {
          this.fills(this.el.matches(".o-panel-wide"))
          this.step()
          this.responsiveTrigger()
          if (!this.combo()) this.layout()
          if (this.isOpen && (this.el.dataset.opener || null) !== this.opener) {
            this.expand(false)
            this.expand(true)
          }
          if (this.el.dataset.key !== this.key) {
            this.key = this.el.dataset.key
            this.reveal()
            // A context menu that turned to another page focuses its first item.
            if (this.isOpen && "x" in this.el.dataset) requestAnimationFrame(() => this.focusIn())
          }
        },
        destroyed() {
          this.fills(false)
          if (this.closeTimer) {
            clearTimeout(this.closeTimer)
            this.closeTimer = null
          }
          this.watch.disconnect()
          this.swipeDownOff?.()
          window.removeEventListener("resize", this.onResize)
          this.leave()
          if (palette === this) palette = null
          if (leaving?.layer === this) leaving = null
        },
        // Into the top layer and out of it. Focus and the text they had
        // selected on the page come back as they were.
        lift() {
          const now = document.activeElement
          this.caret = now?.matches(TEXT) && now.selectionStart != null &&
            [now, now.selectionStart, now.selectionEnd, now.selectionDirection]
          const s = document.getSelection()
          this.picked = s && !s.isCollapsed && !document.activeElement?.matches(TEXT) &&
            [s.anchorNode, s.anchorOffset, s.focusNode, s.focusOffset]
          if (!this.host.open) quietly(this.host, () => this.host.showModal())
        },
        lower(back) {
          quietly(this.host, () => {
            if (this.host.open) this.host.close()
            const now = document.activeElement
            // Safari leaves focus in the closed palette when it came from a widget's frame.
            const lost = !now || now === document.body || this.host.contains(now)
            if (back && lost) back.focus({preventScroll: true})
          })
          // The browser puts the caret back a moment later. A redraw before that, as the answer to
          // their search is, would read it as 0 and keep it there.
          const [field, ...caret] = this.caret || []
          if (field && field === document.activeElement) field.setSelectionRange(...caret)
          this.caret = null
          const [from, , to] = this.picked || []
          if (from?.isConnected && to.isConnected) {
            try { document.getSelection().setBaseAndExtent(...this.picked) } catch (_) { /* a patch shortened the text */ }
          }
          this.picked = null
        },
        menu() { return this.el.dataset.kind === "menu" },
        combo() { return this.el.dataset.kind === "combobox" },
        floating() { return this.menu() || this.combo() },
        medium() { return (this.el.dataset.detents || "").split(" ").includes("medium") },
        tall() { return this.el.dataset.detents === "full" ? 1 : 0.92 },
        start() { return (this.el.dataset.detents || "").startsWith("medium") ? 0.64 : this.tall() },
        // On the phone all that opens beside a thread is one sheet with tabs, but for the diff, which
        // fills the screen. The workbench stays in the page under another tab and counts as closed.
        panel() { return this.el.matches(".o-workbench, .o-inspector") && !(this.el.dataset.detents || "").includes("full") },
        under() { return phone() && this.panel() && "under" in this.el.dataset },
        held() { return !this.el.dataset.close },
        trigger() {
          const sel = this.el.dataset.trigger
          return sel ? [...document.querySelectorAll(sel)].find(shown) : null
        },
        // Every shown control that opens it, as More's tab and a page's Back
        // both do: each reads expanded while it is open.
        triggers() {
          const sel = this.el.dataset.trigger
          return sel ? [...document.querySelectorAll(sel)].filter(shown) : []
        },
        items() { return [...this.el.querySelectorAll(ITEMS)].filter(i => shown(i) && !i.disabled) },
        sync() {
          // The sheet that takes a stand-in's place can be in the page already, as the workbench is.
          // It goes first, while the stand-in still holds what it hands on.
          if ("preopen" in this.el.dataset && !this.preopened())
            for (const el of document.querySelectorAll(`[data-stand-in="${this.el.id}"][data-state=open]`)) el.dispatchEvent(new CustomEvent("overlay:sync"))
          const want = (this.el.dataset.state === "open" && !this.under()) || this.preopened()
          if (want && !this.isOpen) {
            const standIn = this.el.dataset.standIn && document.getElementById(this.el.dataset.standIn)
            if (standIn?.hasAttribute("data-cancelled")) {
              this.mark(standIn, "data-cancelled", false)
              this.el.dataset.state = "closed"
              if (this.el.dataset.close) this.js().exec(this.el.dataset.close)
              return
            }
            this.enter()
          } else if (!want && this.isOpen) this.leave()
          // The reply has landed, and the sheet it renders has read the mark.
          if (this.el.hasAttribute("data-cancelled") && !this.el.classList.contains("phx-click-loading"))
            this.mark(this.el, "data-cancelled", false)
        },
        // On the phone a preopen sheet shows from the tap that names it as a
        // JS.push loading target until the server's answer opens or closes
        // it, so it never waits on a round trip to appear. LiveView locks the
        // sheet and keeps phx-click-loading on it until that answer lands.
        preopened() {
          return "preopen" in this.el.dataset && this.el.classList.contains("phx-click-loading") && phone() &&
            !this.el.hasAttribute("data-cancelled") && !document.querySelector(`[data-stand-in="${this.el.id}"][data-state=open]`)
        },
        // Phone bottom sheets own a history entry. Menus, popovers, the
        // desk's drawers and a sheet the address holds (its close patches
        // the URL, which already has an entry) do not.
        ownsEntry() {
          return !moving && phone() && !this.floating() && getComputedStyle(this.el).position === "fixed" &&
            !(this.el.dataset.close || "").includes('"patch"')
        },
        enter() {
          this.isOpen = true
          if (leaving?.layer === this) leaving = null
          open.push(this)
          // A sheet the server renders over its preopen stand-in takes the
          // stand-in's place, detent and history entry: it is already there,
          // so it neither slides in again nor pushes a second entry, and the
          // stand-in leaves at once under it.
          const standIn = this.el.dataset.standIn && open.find(layer => layer.el.id === this.el.dataset.standIn)
          this.mark(this.el, "data-handed", false)
          if (standIn) {
            this.mark(this.el, "data-handoff", true)
            this.mark(standIn.el, "data-handed", true)
            this.detent = standIn.detent
            // Only an entry history still holds.
            if (entries.includes(standIn.entry)) this.entry = standIn.entry
            standIn.entry = null
          }
          // Another tab of the panel stands in the place of the one before it in the same way.
          const last = !standIn && phone() && this.panel() && this.take()
          if (last) {
            this.mark(this.el, "data-handoff", true)
            if (this.medium() && last.medium) this.detent = last.detent
            if (entries.includes(last.entry) && this.ownsEntry()) {
              this.entry = last.entry
              if (entries.includes(last.spare)) this.spare = last.spare
            } else release([last.entry, last.spare])
          }
          // A sheet pushed over another opens at that sheet's detent.
          const under = "stacked" in this.el.dataset && open.findLast(layer => layer !== this && layer.medium())
          if (under && this.medium()) {
            this.detent = under.detent
            this.layout()
          }
          // It takes that height at once, and its later detents move as any sheet's do.
          if ("stacked" in this.el.dataset || this.el.hasAttribute("data-handoff"))
            requestAnimationFrame(() => requestAnimationFrame(() => {
              if (this.isOpen) this.mark(this.el, "data-settled", true)
            }))
          if (!this.entry && this.ownsEntry()) this.entry = mint()
          const now = document.activeElement
          const outside = el => el && el !== document.body && el.isConnected && !this.el.contains(el)
          const recent = Date.now() - pressed.at < 3000 && pressed.el
          this.back = ("headerClear" in this.el.dataset && this.trigger()) ||
            (outside(now) && now) || (outside(recent) && recent) || this.trigger()
          // The palette goes back to exactly what had focus, or to the button they tapped.
          if (this.lifts) this.back = (outside(now) && now) || this.triggers().find(t => t === recent) || null
          this.backId = this.back && this.back.id
          // Its stand-in took focus from the control they tapped.
          if (standIn?.back) {
            this.back = standIn.back
            this.backId = standIn.backId
          }
          if (last?.backId) {
            this.back = last.back
            this.backId = last.backId
          }
          if (this.lifts) this.lift()
          if (this.held()) for (const t of this.triggers()) this.js().setAttribute(t, "aria-expanded", "true")
          if (this.el.classList.contains("o-flow")) this.el.setAttribute("role", "dialog")
          this.expand(true)
          window.addEventListener("keydown", this.onKey)
          document.addEventListener("pointerdown", this.onDown, true)
          if (this.menu()) document.addEventListener("scroll", this.onScroll, {capture: true, passive: true})
          if (!this.floating()) {
            this.el.addEventListener("focusin", this.onFocusIn)
            document.addEventListener("focusout", this.onFocusOut)
            window.visualViewport?.addEventListener("resize", this.onResize)
            window.visualViewport?.addEventListener("scroll", this.onResize)
            window.addEventListener("ontic:viewport", this.onResize)
          }
          this.tab = this.lit()
          this.came = this.panel() && !!this.el.querySelector("[data-sheet-step]")
          this.step()
          this.layout()
          this.reveal()
          // The layer shows on the next frame, and a hidden element takes no focus.
          // What opens by itself (the workbench beside a thread) leaves them where they type.
          if (!this.combo() && !("itself" in this.el.dataset)) requestAnimationFrame(() => { if (this.isOpen) this.focusIn() })
          announce()
        },
        leave() {
          if (!this.isOpen) return
          this.sheetDrag?.cancel()
          this.pullReset?.()
          this.isOpen = false
          const at = open.indexOf(this)
          if (at >= 0) open.splice(at, 1)
          this.mark(this.el, "data-handoff", false)
          this.mark(this.el, "data-settled", false)
          if (phone() && this.panel() && !this.el.hasAttribute("data-handed")) this.hand()
          else release([this.stepEntry, this.spare, this.entry])
          this.entry = this.stepEntry = this.spare = null
          window.removeEventListener("keydown", this.onKey)
          document.removeEventListener("pointerdown", this.onDown, true)
          if (this.menu()) document.removeEventListener("scroll", this.onScroll, true)
          if (!this.floating()) {
            this.el.removeEventListener("focusin", this.onFocusIn)
            document.removeEventListener("focusout", this.onFocusOut)
            this.kbdField = this.kbdKey = null
            window.visualViewport?.removeEventListener("resize", this.onResize)
            window.visualViewport?.removeEventListener("scroll", this.onResize)
            window.removeEventListener("ontic:viewport", this.onResize)
          }
          if (this.held()) for (const t of this.triggers()) this.js().setAttribute(t, "aria-expanded", "false")
          if (this.el.classList.contains("o-flow")) this.el.removeAttribute("role")
          this.expand(false)
          // A patch may have re-rendered the trigger: find it again by its id.
          const back = this.back && this.back.isConnected ? this.back : this.backId && document.getElementById(this.backId)
          if (this.lifts) {
            this.lower(back)
            return announce()
          }
          const now = document.activeElement
          const lost = !now || now === document.body || this.el.contains(now)
          // A stand-in the server's sheet replaced leaves focus to that sheet.
          if (!this.tabbing && lost && back && !this.el.hasAttribute("data-handed")) back.focus({preventScroll: true})
          this.tabbing = false
          announce()
        },
        // A tab that opens draws in the same patch as the one that closes, before or after it. With no
        // new one in that patch the panel closed, and its entry goes.
        hand() {
          const mine = handed = {el: this.el, entry: this.entry, spare: this.stepEntry || this.spare, detent: this.detent, medium: this.medium(), back: this.back, backId: this.backId}
          setTimeout(() => {
            if (handed !== mine) return
            handed = null
            release([mine.spare, mine.entry])
          })
        },
        take() {
          const over = open.find(layer => layer !== this && layer.panel() && (layer.under() || layer.el.dataset.state !== "open"))
          if (over) {
            over.hand()
            over.entry = over.stepEntry = over.spare = null
          }
          const last = handed
          handed = null
          if (last?.el.isConnected) this.mark(last.el, "data-handed", true)
          return last
        },
        // A detail pushed inside the sheet, under a [data-sheet-step] Back
        // row, owns an entry above the sheet's: the back gesture presses
        // that Back (unstep), and the next one closes the sheet.
        step() {
          if (this.panel() && phone()) return this.panelStep()
          const row = this.isOpen && this.entry && !moving && phone() && this.el.querySelector("[data-sheet-step]")
          if (row && !this.stepEntry) this.stepEntry = mint()
          else if (!row && this.stepEntry) {
            release([this.stepEntry])
            this.stepEntry = null
          }
        },
        // The panel beside a thread keeps what it has in the history while it is open, so the
        // browser's arrows stand still. Back leads to the list only from an item they picked there.
        // One that came with its tab, and the entry of a step that is over (spare), close the panel.
        panelStep() {
          if (!this.isOpen || !this.entry || moving) return
          const row = this.el.querySelector("[data-sheet-step]"), tab = this.lit()
          if (tab !== this.tab) {
            this.tab = tab
            this.came = !!row
            this.spare ||= this.stepEntry
            this.stepEntry = null
          }
          if (!row) this.came = false
          if (row && !this.stepEntry && !this.came) {
            this.stepEntry = this.spare || mint()
            this.spare = null
          } else if (!row && this.stepEntry) {
            this.spare = this.stepEntry
            this.stepEntry = null
          }
        },
        lit() { return this.el.querySelector(".o-phone-tabs [aria-checked=true]")?.dataset.value },
        unstep() {
          this.stepEntry = null
          this.el.querySelector("[data-sheet-step] [data-sheet-back]")?.click()
        },
        // A handoff mark lands now, before the frame that would animate, and
        // stays through patches: an attribute, since LiveView applies class
        // ops a frame later.
        mark(el, name, on) {
          if (el.hasAttribute(name) === on) return
          if (on) this.js().setAttribute(el, name, "")
          else this.js().removeAttribute(el, name)
        },
        // A button that opens a menu (aria-haspopup) goes back to
        // aria-expanded false; a row drops the attribute.
        expand(on) {
          const id = on ? this.el.dataset.opener : this.opener
          const el = id && document.getElementById(id)
          this.opener = on ? id : null
          if (!el) return
          if (on) this.js().setAttribute(el, "aria-expanded", "true")
          else if (el.hasAttribute("aria-haspopup")) this.js().setAttribute(el, "aria-expanded", "false")
          else this.js().removeAttribute(el, "aria-expanded")
        },
        resumeComposer() {
          if (!/^composer-(model|effort)-(picker|sheet)$/.test(this.el.id)) return
          document.getElementById("composer-input")?.dispatchEvent(new Event("composer:resume"))
        },
        shouldAnimateDrawerClose() {
          return !phone() &&
            !still() &&
            !this.inline() &&
            !!this.el.dataset.close &&
            this.el.classList.contains("o-drawer") &&
            !this.el.hasAttribute("data-keys-dialog") &&
            !this.el.querySelector("[data-saved]")
        },
        exitMs() {
          const raw = getComputedStyle(this.el).getPropertyValue("--o-dur-press").trim()
          const n = parseFloat(raw)
          if (!Number.isFinite(n) || n <= 0) return 110
          return raw.endsWith("ms") ? Math.round(n) : Math.round(n * 1000)
        },
        close(next) {
          if (this.preopened()) {
            this.mark(this.el, "data-cancelled", true)
            this.el.style.height = ""
            return this.leave()
          }
          // A direct switch keeps the original selection until the last picker closes.
          if (!next?.closest(composerPicker)) this.resumeComposer()
          // data-back: the server answers with the earlier view and the sheet
          // stays open, so it neither hides nor plays its exit.
          if (this.el.dataset.close && "back" in this.el.dataset) {
            if (this.el.contains(document.activeElement)) this.el.focus({preventScroll: true})
            this.js().exec(this.el.dataset.close)
            return
          }
          if (this.el.dataset.close) {
            if (this.closing) return
            leaving = {layer: this, tapped: next}
            if (this.shouldAnimateDrawerClose()) {
              this.closing = true
              this.el.classList.add("o-drawer-closing")
              this.leave()
              const ms = this.exitMs()
              this.closeTimer = setTimeout(() => {
                this.closeTimer = null
                this.closing = false
                if (this.el.isConnected) this.js().exec(this.el.dataset.close)
              }, ms)
              return
            }
            if (
              (this.el.classList.contains("o-drawer") || this.el.classList.contains("o-dialog")) &&
              !this.el.querySelector("[data-saved]")
            ) {
              this.el.dataset.state = "closed"
            }
            this.js().exec(this.el.dataset.close)
          } else {
            this.js().setAttribute(this.el, "data-state", "closed")
          }
        },
        focusIn() {
          let to = this.el.dataset.focus && this.el.querySelector(this.el.dataset.focus)
          if (to && to.matches(ACTS)) to = null
          if (!to && this.menu()) {
            const items = this.items()
            to = items.find(i => i.getAttribute("aria-checked") === "true") || items[0]
          }
          this.focusItem(to || this.el)
        },
        focusItem(item) {
          item.focus({preventScroll: true})
          // A menu, or a sheet's list of choices, scrolls to the focused one.
          const list = item.closest("[role=menu], [data-choices]")
          if (!list || !this.el.contains(list) || list.scrollHeight <= list.clientHeight) return
          const box = list.getBoundingClientRect(), row = item.getBoundingClientRect()
          const top = box.top + list.clientTop, bottom = top + list.clientHeight
          if (row.top < top + GAP) list.scrollTop += row.top - top - GAP
          else if (row.bottom > bottom - GAP) list.scrollTop += row.bottom - bottom + GAP
        },
        // A combobox keeps focus on its trigger outside the list.
        focusOutside(typing) {
          return !this.el.contains(typing) && !(this.combo() && typing === this.trigger())
        },
        inline() {
          return this.el.parentElement?.hasAttribute("data-inline") ||
            getComputedStyle(this.el).position === "sticky" ||
            (this.el.matches(".o-inspector, .o-workbench") && getComputedStyle(this.el.previousElementSibling).display === "none")
        },
        keydown(e) {
          if (e.isComposing || e.defaultPrevented) return
          // A menu, or a sheet's list of choices (a picker's), moves on the
          // arrows, Home and End. The list of a picker inside this sheet is
          // that picker's sheet's, so a text field here keeps these keys.
          const list = !this.menu() && this.el.querySelector("[data-choices]")
          const choices = list && list.closest(".o-sheet") === this.el && list
          if (open[open.length - 1] !== this || !(this.menu() || choices)) return
          const items = choices ? [...choices.querySelectorAll("button")].filter(b => shown(b) && !b.disabled) : this.items()
          const at = items.indexOf(document.activeElement)
          const go = i => items.length && this.focusItem(items[(i + items.length) % items.length])
          switch (e.key) {
            case "Tab": if (!choices) { this.tabbing = true; this.close() } break
            case "ArrowDown": e.preventDefault(); go(at + 1); break
            case "ArrowUp": e.preventDefault(); go(at < 0 ? -1 : at - 1); break
            case "Home": e.preventDefault(); go(0); break
            case "End": e.preventDefault(); go(-1); break
            case "Enter":
            case " ":
              // A file picker's label takes no key on its own.
              if (at >= 0 && items[at].tagName === "LABEL") { e.preventDefault(); items[at].click() }
          }
        },
        // A closed menu opens from its trigger on an arrow key.
        arrowOpen(e) {
          if (this.isOpen || !this.menu() || e.target !== this.trigger()) return
          if (e.key !== "ArrowDown" && e.key !== "ArrowUp") return
          e.preventDefault()
          if (this.el.dataset.phoneOpen && phone()) return this.js().exec(this.el.dataset.phoneOpen)
          this.js().setAttribute(this.el, "data-state", "open")
        },
        responsiveTrigger() {
          if (!this.el.dataset.phoneOpen) return
          const trigger = this.trigger()
          if (!trigger) return
          const mobile = phone()
          if (mobile && this.isOpen) this.close()
          const target = mobile ? this.el.dataset.phoneTarget : this.el.id + "-menu"
          if (trigger.getAttribute("aria-controls") !== target)
            this.js().setAttribute(trigger, "aria-controls", target)
          const kind = mobile ? "dialog" : "menu"
          if (trigger.getAttribute("aria-haspopup") !== kind)
            this.js().setAttribute(trigger, "aria-haspopup", kind)
        },
        pointerdown(e) {
          const t = e.target
          if (this.sheetDrag && !this.sheetDrag.grab.contains(t)) return this.sheetDrag.cancel()
          // The tabs that a finger moves lie over their sheet (assets/js/panel_slide.js).
          if (!(t instanceof Element) || (this.el.contains(t) && !t.hasAttribute("data-ctx-scrim")) || t.closest("#toasts, .o-slide")) return
          // A tap inside a layer stacked above this one, or on an upper modal sheet's scrim,
          // belongs to that layer and never closes a lower sheet out from under it.
          const at = open.indexOf(this)
          if (at >= 0 && open.slice(at + 1).some(above =>
            above.el.contains(t) || (!above.floating() && !above.inline() && shown(above.el))
          )) return
          // The Update button is the last row of what stands at a thread's right (app.css).
          if (t.closest("#shell-update") && this.el.matches(".o-workbench, .o-inspector, .o-panel-wide")) return
          // A tap in or around the palette is never outside what lies under it.
          const host = t.closest("dialog[data-top-layer]")
          if (host && host !== this.host) return
          // The page annotator's menu and hint act on the page as it stands,
          // so a tap on them, or any tap while they pick a part, leaves the
          // sheet they are annotating open.
          if ("picking" in document.documentElement.dataset && !this.host) return
          if (t.closest("[data-snap-ui]") && !this.el.closest("[data-snap-ui]")) return
          const keep = [this.el.dataset.keep, this.el.dataset.trigger].filter(Boolean).join(", ")
          if (keep && t.closest(keep)) return
          // An inline panel is part of the page: Escape or its close shuts it.
          if (this.inline()) return
          // A tap beside a panel in full screen makes it small again.
          const small = "fullscreen" in this.el.dataset && this.el.querySelector("[data-escape]")
          if (small) return small.click()
          if ("x" in this.el.dataset && e.pointerType === "touch") swallow()
          this.close(t)
          if (document.activeElement?.id === "composer-input" && this.trigger()?.closest("#composer-switch") &&
              !t.closest("button, a, input, textarea")) e.preventDefault()
        },
        layout() {
          if ("x" in this.el.dataset) return this.point()
          // The ink moved it away from the rows it speaks about (assets/js/ink.js).
          if ("held" in this.el.dataset && !phone()) return
          const headerClear = "headerClear" in this.el.dataset
          if (this.isOpen && "phoneOnly" in this.el.dataset && !phone()) return this.close()
          const css = {}
          if (this.edge && !phone()) {
            const limit = this.edge.getAttribute("aria-valuemax") + "vw"
            css["min-width"] = "min(" + limit + ", var(--o-layout-drawer))"
            css["max-width"] = limit
            css.width = this.drawerWidth ? this.drawerWidth + "px" : "var(--o-layout-dialog)"
          }
          const detents = (this.el.dataset.detents || "").split(" ").filter(Boolean)
          if (this.isOpen && phone() && !this.menu()) {
            const {height, offsetTop: vvTop, innerHeight: viewInnerH, live, kb} = metrics()
            if (this.el.id === "palette") css.height = height + "px"
            if (detents.length) css.height = (kb ? Math.max(0, Math.floor(height - GAP)) : Math.round(height * this.detent)) + "px"
            if (coarse() && live) css.bottom = Math.max(0, viewInnerH - height - vvTop) + "px"
            if (headerClear) {
              const top = kb ? vvTop : Math.max(headerBottom(), vvTop)
              css["max-height"] = Math.max(0, Math.floor(height + vvTop - top - GAP)) + "px"
            }
          }
          const anchor = this.anchor()
          const host = this.el.offsetParent
          if (this.isOpen && this.el.dataset.anchor && !phone()) {
            if (host && anchor && shown(anchor) && getComputedStyle(this.el).position === "absolute") {
              const h = host.getBoundingClientRect(), a = anchor.getBoundingClientRect()
              if ("follow" in this.el.dataset) {
                Object.assign(css, this.follow(h, a))
              } else if (this.el.dataset.align === "start") {
                css.left = Math.max(0, Math.round(a.left - h.left)) + "px"
                css.right = "auto"
              } else {
                css.right = Math.max(GAP, Math.round(h.right - a.right)) + "px"
                css.left = "auto"
              }
            } else if (this.el.getAttribute("style")) {
              return
            }
          }
          if (!this.floating()) this.paint(this.el, css)
          else if (this.isOpen) this.cap()
          this.revealFocused(css.height || css["max-height"] || "")
          if (this.edge && !phone() && this.isOpen) {
            const percent = px => Math.round(px * 100 / innerWidth)
            this.edge.setAttribute("aria-valuemin", percent(parseFloat(getComputedStyle(this.el).minWidth)))
            this.edge.setAttribute("aria-valuenow", percent(this.el.offsetWidth))
          }
        },
        revealFocused(size) {
          const kbSheet = this.isOpen && phone() && !this.menu() && document.documentElement.hasAttribute("data-keyboard-open")
          const active = kbSheet ? document.activeElement : null
          const focused = active && this.el.contains(active) && active.closest(".o-sheet") === this.el && active.matches(TEXT) ? active : null
          const revealKey = focused ? (size ?? (this.el.style.height || this.el.style.maxHeight || "")) : null
          if (focused && (this.kbdField !== focused || this.kbdKey !== revealKey)) {
            this.kbdField = focused
            this.kbdKey = revealKey
            requestAnimationFrame(() => {
              if (!this.isOpen || !this.el.isConnected || document.activeElement !== focused) return
              const scroller = focused.closest(".overflow-y-auto, .overflow-auto")
              if (!scroller || !this.el.contains(scroller)) return
              const sb = scroller.getBoundingClientRect(), ab = focused.getBoundingClientRect(), pad = 16
              if (ab.bottom > sb.bottom - pad) scroller.scrollTop += ab.bottom - (sb.bottom - pad)
              else if (ab.top < sb.top + pad) scroller.scrollTop -= (sb.top + pad) - ab.top
            })
          } else if (!focused) {
            this.kbdField = this.kbdKey = null
          }
        },
        // A popover that follows its anchor opens GAP under it aligned to its
        // trigger edge (right-aligned for align=end when it stays clear of the
        // rail, else left-aligned), held inside its box's width, or GAP above
        // it when the band between the sticky top and the dock has no room for
        // it underneath and more room above, capped to the room on that side
        // with scroll so it never opens behind the composer, behind the sticky
        // top or off a short desktop window.
        follow(h, a) {
          const w = this.el.offsetWidth, tall = this.followHeight()
          const tops = [...document.querySelectorAll("[data-band=top]")].filter(shown).map(e => e.getBoundingClientRect().bottom)
          const boundary = this.el.dataset.topBoundary && document.querySelector(this.el.dataset.topBoundary)
          if (boundary && shown(boundary)) tops.push(boundary.getBoundingClientRect().bottom)
          const docks = [...document.querySelectorAll("[data-band=bottom]")].filter(shown).map(e => e.getBoundingClientRect().top)
          // A phone on its side has two lines of room between them, so what opens from above the
          // dock covers it there. What opens from the dock itself opens upward, as elsewhere.
          const dock = Math.min(window.innerHeight, ...docks)
          const over = coarse() && window.innerHeight < 500 && a.bottom <= dock
          const lo = Math.max(0, ...tops) + GAP, hi = (over ? window.innerHeight : dock) - GAP
          const below = hi - (a.bottom + GAP), above = a.top - GAP - lo
          const up = tall > below && above > below
          // With data-whole it covers its anchor before it hides a part of itself.
          const cover = "whole" in this.el.dataset && tall > Math.max(above, below)
          const room = Math.max(6 * GAP, Math.floor(cover ? hi - lo : up ? above : below))
          const height = Math.min(tall, room)
          const viewMax = window.innerWidth - 2 * GAP - w - h.left
          const boxMax = h.width - w - GAP
          const rightBound = h.width >= w + GAP ? Math.min(boxMax, viewMax) : viewMax
          const anchor = this.anchor()
          const main = anchor?.closest?.("#main")
          const safeLeft = main ? Math.max(GAP, main.getBoundingClientRect().left + GAP) : GAP
          const minLeft = h.width >= w + GAP ? Math.max(0, safeLeft - h.left) : safeLeft - h.left
          const alignEnd = this.el.dataset.align !== "start"
          const endLeft = a.right - h.left - w
          const startLeft = a.left - h.left
          const preferred = alignEnd && endLeft >= minLeft ? endLeft : startLeft
          const left = Math.max(Math.min(minLeft, rightBound), Math.min(preferred, rightBound))
          const css = {
            left: Math.round(left) + "px",
            right: "auto",
            top: Math.round(cover ? (up ? lo : hi - height) - h.top : up ? Math.max(lo - h.top, a.top - h.top - GAP - height) : a.bottom - h.top + GAP) + "px",
            "margin-top": "0"
          }
          if (tall > room) {
            css["max-height"] = room + "px"
            css["overflow-y"] = "auto"
          }
          return css
        },
        // The first of the elements it names that shows: a narrow header leaves some out.
        anchor() {
          const named = this.el.dataset.anchor ? [...document.querySelectorAll(this.el.dataset.anchor)] : []
          return named.find(shown) || named[0]
        },
        followHeight() {
          if (!this.el.style.maxHeight) return this.el.offsetHeight

          // A capped flex picker shrinks its scrolling body. Measure without
          // the old cap and restore any scroll positions the resize reset.
          const style = this.el.getAttribute("style")
          const scroll = [this.el, ...this.el.querySelectorAll("*")]
            .map(el => [el, el.scrollTop]).filter(([, top]) => top !== 0)
          this.el.style.removeProperty("max-height")
          const height = this.el.offsetHeight
          this.el.setAttribute("style", style)
          for (const [el, top] of scroll) el.scrollTop = top
          return height
        },
        // A context menu opens at its point (data-x, data-y): its top left
        // corner there, moved left as far as it must to stay GAP inside the
        // viewport. When the band between the sticky top and the dock has no
        // room under the point it opens above it, or above data-up, the top
        // of the button it opened from, so it never covers that button, and
        // it is capped at that band's height, so it never opens behind the
        // composer or off the screen.
        point() {
          const list = this.el.querySelector("[role=menu]")
          if (!list || !this.isOpen) return
          if (ctxSheet()) {
            this.paint(list, {})
            return
          }
          const tops = [...document.querySelectorAll("[data-band=top]")].filter(shown).map(e => e.getBoundingClientRect().bottom)
          const docks = [...document.querySelectorAll("[data-band=bottom]")].filter(shown).map(e => e.getBoundingClientRect().top)
          const lo = Math.max(0, ...tops) + GAP, hi = Math.min(window.innerHeight, ...docks) - GAP
          const room = Math.max(6 * GAP, hi - lo)
          this.paint(list, {"max-height": Math.round(room) + "px"})
          const x = Number(this.el.dataset.x) || 0, y = Number(this.el.dataset.y) || 0
          const w = list.offsetWidth, h = list.offsetHeight
          const anchored = "up" in this.el.dataset
          const up = Math.min(hi, anchored ? Number(this.el.dataset.up) : y)
          const left = Math.max(GAP, Math.min(x, window.innerWidth - w - GAP))
          const below = Math.max(lo, y), downRoom = hi - below, upRoom = up - lo
          const above = h > downRoom && (!anchored || upRoom > downRoom)
          const available = anchored ? Math.max(GAP, above ? upRoom : downRoom) : room
          const top = above ? Math.max(lo, up - Math.min(h, available)) : below
          this.paint(list, {"max-height": Math.round(available) + "px", left: Math.round(left) + "px", top: Math.round(top) + "px"})
        },
        paint(el, css) {
          const style = Object.entries(css).map(([k, v]) => k + ": " + v).join("; ")
          if (style === (el.getAttribute("style") || "")) return
          if (style) this.js().setAttribute(el, "style", style)
          else this.js().removeAttribute(el, "style")
        },
        // A menu's list stops at the edge of the viewport, or of the box that
        // scrolls it, and scrolls past it; a combobox's stops there too, or
        // at its token when that is less. A menu that opens down and would
        // not fit under its trigger opens above it when there is more room
        // there, so a menu near the bottom of a phone sheet shows its items.
        cap() {
          const list = this.el.querySelector("[role=menu], [role=listbox]"), trigger = this.trigger()
          if (!list || !trigger) return
          const popup = this.combo() ? list.parentElement : list
          const anchor = this.combo() && this.el.dataset.anchor && document.querySelector(this.el.dataset.anchor)
          if (anchor) return this.capCombo(popup, anchor)
          const r = trigger.getBoundingClientRect(), box = this.box()
          const marked = "up" in this.el.dataset
          const top = marked ? (popup.offsetParent || trigger).getBoundingClientRect().top : r.top
          const inset = marked && popup !== list ? popup.offsetHeight - list.offsetHeight : 0
          const below = box.bottom - r.bottom - 2 * GAP, above = top - box.top - 2 * GAP - inset
          const flip = !marked && this.menu() && list.scrollHeight + 2 > below && above > below
          const up = marked || flip
          const px = (up ? Math.max(0, Math.floor(above)) : Math.max(Math.round(below), 6 * GAP)) + "px"
          const css = {"max-height": this.combo() ? "min(var(--o-layout-combobox), " + px + ")" : px}
          if (up && above <= GAP) css.visibility = "hidden"
          if (flip) Object.assign(css, {top: "auto", bottom: "100%", "margin-top": "0", "margin-bottom": "calc(var(--o-spacing) * 1.5)"})
          if (this.menu()) Object.assign(css, this.sideways(list, box))
          this.paint(list, css)
        },
        // A labelled field opens beyond the label and input together. The
        // limit includes the popup's own padding and border.
        capCombo(popup, anchor) {
          const r = anchor.getBoundingClientRect(), box = this.box(true)
          const above = r.top - box.top - 2 * GAP, below = box.bottom - r.bottom - 2 * GAP
          const flip = !("up" in this.el.dataset) && popup.offsetHeight > below && above > below
          const up = flip || "up" in this.el.dataset
          const css = {"max-height": Math.max(0, Math.floor(up ? above : below)) + "px"}
          if (flip) Object.assign(css, {top: "auto", bottom: "100%", "margin-top": "0", "margin-bottom": "calc(var(--o-spacing) * 1.5)"})
          this.paint(popup, css)
        },
        // A menu wider than the room on its side of the trigger slides back
        // inside the box, so its labels are never cut.
        sideways(list, box) {
          list.style.removeProperty("left")
          list.style.removeProperty("right")
          const at = (list.offsetParent || this.el).getBoundingClientRect().left
          const left = at + list.offsetLeft, right = left + list.offsetWidth
          const to = Math.max(box.left + GAP, Math.min(left, box.right - GAP - list.offsetWidth))
          if (right <= box.right - GAP + 1 && left >= box.left) return {}
          return {left: Math.round(to - at) + "px", right: "auto"}
        },
        // The viewport, cut to the nearest box that scrolls this layer, which
        // clips a list that runs past it. A fixed box lets it out of any
        // box further up.
        box(insideSheet = false) {
          const view = {top: headerBottom(), bottom: window.innerHeight, left: 0, right: document.documentElement.clientWidth}
          for (let el = this.el.parentElement; el && el !== document.body; el = el.parentElement) {
            const style = getComputedStyle(el)
            // A sheet in the page's flow draws no box, so it cuts nothing.
            if (style.display === "contents") continue
            if (/(auto|scroll)/.test(style.overflowY) || (insideSheet && el.classList.contains("o-sheet"))) {
              const b = el.getBoundingClientRect()
              return {
                top: Math.max(view.top, b.top), bottom: Math.min(view.bottom, b.bottom),
                left: Math.max(view.left, b.left), right: Math.min(view.right, b.right)
              }
            }
            if (style.position === "fixed") break
          }
          return view
        },
        // Never yank #main's scroll for a sticky inline panel (e.g. fact_panel
        // on /memory) or a panel already visible inside #main's viewport.
        reveal() {
          if (!this.isOpen) return
          if (getComputedStyle(this.el).position === "sticky") return
          const scroller = this.el.closest("#main")
          const bounds = scroller ? scroller.getBoundingClientRect() : {top: 0, bottom: window.innerHeight}
          const r = this.el.getBoundingClientRect()
          if (r.height === 0 || (r.top >= bounds.top && r.top < bounds.bottom)) return
          this.el.scrollIntoView({block: "nearest", behavior: still() ? "auto" : "smooth"})
        },
        resizeDrawer() {
          const edge = this.edge = this.el.querySelector(":scope > [data-drawer-resize]")
          if (!edge) return
          const key = "ontic:drawer-width:" + this.el.id
          try {
            const saved = Number(localStorage.getItem(key))
            if (Number.isFinite(saved) && saved > 0) this.drawerWidth = saved
          } catch (_) {}

          const save = width => {
            this.drawerWidth = width
            this.layout()
            if (width) this.drawerWidth = this.el.offsetWidth
            try {
              if (width) localStorage.setItem(key, this.drawerWidth)
              else localStorage.removeItem(key)
            } catch (_) {}
          }
          edge.addEventListener("dblclick", () => save(null))
          edge.addEventListener("keydown", e => {
            if (e.metaKey || e.ctrlKey || e.altKey) return
            if (e.key === "Enter") return save(null)
            if (e.key !== "ArrowLeft" && e.key !== "ArrowRight") return
            e.preventDefault()
            save(this.el.offsetWidth + (e.key === "ArrowLeft" ? 16 : -16))
          })

          let drag
          const widthAt = e => Math.max(1, drag.width + drag.x - e.clientX)
          edge.addEventListener("pointerdown", e => {
            if (phone() || drag || e.button !== 0 || !e.isPrimary) return
            try { edge.setPointerCapture(e.pointerId) } catch (_) { return }
            drag = {id: e.pointerId, x: e.clientX, width: this.el.offsetWidth, previous: this.drawerWidth}
          })
          edge.addEventListener("pointermove", e => {
            if (drag?.id !== e.pointerId || phone()) return
            this.drawerWidth = widthAt(e)
            this.layout()
          })
          const restore = () => {
            this.drawerWidth = drag.previous
            drag = null
            this.layout()
          }
          edge.addEventListener("pointerup", e => {
            if (drag?.id !== e.pointerId) return
            if (phone() || drag.x === e.clientX) restore()
            else {
              save(widthAt(e))
              drag = null
            }
            try { edge.releasePointerCapture(e.pointerId) } catch (_) {}
          })
          edge.addEventListener("lostpointercapture", e => {
            if (drag?.id === e.pointerId) restore()
          })
        },
        sheetPanel() {
          return "x" in this.el.dataset ? this.el.querySelector("[role=menu]") : this.el
        },
        sheetScrim() {
          if ("x" in this.el.dataset) return this.el.querySelector("[data-ctx-scrim]")
          const prev = this.el.previousElementSibling
          return prev?.hasAttribute("data-scrim") ? prev : null
        },
        grab() {
          const panel = this.sheetPanel()
          const grab = panel?.querySelector(":scope > [data-sheet-grab]")
          if (!grab) return
          const isCtx = "x" in this.el.dataset
          grabs.set(grab, event => {
            if (this.sheetDrag) return this.sheetDrag.cancel()
            if (event.target.closest("button")) return
            if (event.pointerType === "touch" && !event.isPrimary) return
            if (isCtx ? !ctxSheet() : !phone()) return
            const {pointerId} = event
            try { grab.setPointerCapture(pointerId) } catch (_) {}
            const startY = event.clientY
            const startH = panel.getBoundingClientRect().height
            const detents = !isCtx && (this.el.dataset.detents || "").split(" ").filter(Boolean).length > 0
            // The ask window beside marks on the page: low at first, high once dragged up
            // (assets/js/ink.js, app.css).
            const rise = !isCtx && this.el.dataset.rise
            const most = detents || rise ? vh() * this.tall() : startH
            const height = e => Math.min(most, Math.max(0, startH - (e.clientY - startY)))
            panel.style.transition = "none"
            // Keep recent motion only. A pause before lifting cancels a flick.
            const samples = [event]
            const sample = e => {
              while (samples.length && e.timeStamp - samples[0].timeStamp > 100) samples.shift()
              samples.push(e)
              const dy = e.clientY - samples[0].clientY
              return Math.abs(dy) < 12 ? 0 : dy / Math.max(1, e.timeStamp - samples[0].timeStamp)
            }
            const move = e => {
              if (e.pointerId !== pointerId) return
              sample(e)
              if (isCtx) {
                const dy = Math.max(0, e.clientY - startY)
                panel.style.translate = "0 " + Math.round(dy) + "px"
                const scrim = this.sheetScrim()
                if (scrim) {
                  scrim.style.transition = "none"
                  scrim.style.opacity = String(Math.max(0, 1 - dy / Math.max(120, startH)))
                }
              } else {
                panel.style.height = height(e) + "px"
              }
            }
            // Left to itself a mouse press selects the sheet's text, and Safari answers the next
            // press by dragging that text: the bar then hears no more moves and no release.
            const press = e => e.preventDefault()
            const end = () => {
              this.sheetDrag = null
              grab.removeEventListener("mousedown", press)
              grab.removeEventListener("pointermove", move)
              grab.removeEventListener("pointerup", up)
              grab.removeEventListener("pointercancel", cancel)
              panel.style.transition = ""
              const scrim = this.sheetScrim()
              if (scrim) scrim.style.transition = ""
            }
            const up = e => {
              if (e.pointerId !== pointerId) return
              end()
              const velocity = sample(e)
              if (isCtx) {
                const dy = Math.max(0, e.clientY - startY)
                const scrim = this.sheetScrim()
                if (velocity > 0.45 || dy > Math.min(140, startH * 0.3)) {
                  if (!still()) {
                    panel.style.translate = "0 100%"
                    if (scrim) scrim.style.opacity = "0"
                  }
                  return this.close()
                }
                panel.style.translate = ""
                if (scrim) scrim.style.opacity = ""
                return
              }
              const h = height(e)
              const upFlick = (detents || rise) && velocity < -0.5
              const higher = upFlick || h > startH + 40, lower = velocity > 0.5 || h < startH - 40
              if ((rise === "low" && higher) || (rise === "high" && lower)) {
                this.el.dataset.rise = higher ? "high" : "low"
                panel.style.height = ""
                return this.layout()
              }
              if (velocity > 0.5 || (!upFlick && h < (detents ? vh() * 0.32 : startH / 2))) return this.close()
              if (detents) this.detent = !upFlick && this.medium() && h / vh() <= 0.78 ? 0.64 : this.tall()
              panel.style.height = ""
              this.layout()
              announce()
            }
            // A drag the browser cancels settles back where it started.
            const reset = () => {
              end()
              panel.style.height = ""
              panel.style.translate = ""
              const scrim = this.sheetScrim()
              if (scrim) scrim.style.opacity = ""
              this.layout()
            }
            const cancel = e => {
              if (e.pointerId === pointerId) reset()
            }
            this.sheetDrag = {grab, cancel: reset}
            grab.addEventListener("mousedown", press)
            grab.addEventListener("pointermove", move)
            grab.addEventListener("pointerup", up)
            grab.addEventListener("pointercancel", cancel)
          })
        },
        // Swipe down on an open phone context menu bottom sheet or phone .o-sheet's
        // header / scrolled-to-top body to close it smoothly. Horizontal swipes pass
        // through for panel tab switching, and gallery lightboxes / zoomed images keep
        // their own touches.
        swipeDown() {
          const isCtx = "x" in this.el.dataset
          const panel = this.sheetPanel()
          if (!panel || (!isCtx && !panel.classList.contains("o-sheet"))) return
          const activeViewport = () => isCtx ? ctxSheet() : phone()
          const SKIP = "[data-sheet-grab], [data-gallery], #about-body, [data-zoomed='true'], .o-slide, input, textarea, select, [contenteditable], canvas, iframe, [role=slider], [role=separator], .o-terminal, .o-terminal-keys"
          const findScroller = target => {
            for (let el = target; el && el !== panel; el = el.parentElement) {
              if (el.scrollHeight > el.clientHeight + 1 && /(auto|scroll)/.test(getComputedStyle(el).overflowY)) return el
            }
            if (panel.scrollHeight > panel.clientHeight + 1 && /(auto|scroll)/.test(getComputedStyle(panel).overflowY)) return panel
            return null
          }
          let pull = null
          const clearStyles = () => {
            panel.style.transition = ""
            panel.style.translate = ""
            const scrim = this.sheetScrim()
            if (scrim) {
              scrim.style.transition = ""
              scrim.style.opacity = ""
            }
          }
          this.pullReset = () => {
            if (!pull) return
            pull = null
            clearStyles()
          }
          const zoomed = () => (window.visualViewport?.scale ?? 1) > 1.01
          const onStart = e => {
            if (!this.isOpen || !activeViewport() || this.inline() || this.sheetDrag || zoomed()) return
            if (e.touches.length !== 1) { this.pullReset(); return }
            if (!isCtx && document.querySelector(".o-slide:not([hidden])")) return
            const t = e.target
            if (!(t instanceof Element) || t.closest(SKIP)) return
            const scroller = findScroller(t)
            const touch = e.touches[0]
            pull = {
              x: touch.clientX,
              y: touch.clientY,
              scroller,
              atTop: !scroller || scroller.scrollTop <= 1,
              locked: false,
              startDy: 0,
              dy: 0,
              height: panel.getBoundingClientRect().height || vh(),
              samples: [{y: touch.clientY, at: e.timeStamp}],
            }
          }
          const onMove = e => {
            if (!pull) return
            if (e.touches.length !== 1 || !this.isOpen || !activeViewport() || zoomed()) { this.pullReset(); return }
            if (!isCtx && document.querySelector(".o-slide:not([hidden])")) { this.pullReset(); return }
            const touch = e.touches[0]
            const dx = touch.clientX - pull.x
            const dy = touch.clientY - pull.y
            if (!pull.locked) {
              // Claim clear downward-from-top drags before Mobile Safari starts native
              // rubber-banding, while leaving upward scroll and sideways/diagonal tab
              // swipes (panel_swipe.js) untouched.
              if (pull.atTop && (!pull.scroller || pull.scroller.scrollTop <= 1) && dy > 4 && dy > Math.abs(dx) * 1.5) {
                if (e.cancelable) e.preventDefault()
              }
              if (Math.hypot(dx, dy) < 10) return
              if (dy <= Math.abs(dx) * 1.5 || dy < 0) { pull = null; return }
              if (!pull.atTop || (pull.scroller && pull.scroller.scrollTop > 1)) { pull = null; return }
              pull.locked = true
              pull.startDy = dy
              panel.style.transition = "none"
              const scrim = this.sheetScrim()
              if (scrim) scrim.style.transition = "none"
            }
            if (e.cancelable) e.preventDefault()
            const offset = Math.max(0, dy - pull.startDy)
            pull.dy = offset
            const now = e.timeStamp
            pull.samples = [...pull.samples.filter(s => now - s.at <= 100), {y: touch.clientY, at: now}]
            panel.style.translate = "0 " + Math.round(offset) + "px"
            const scrim = this.sheetScrim()
            if (scrim) scrim.style.opacity = String(Math.max(0, 1 - offset / Math.max(120, pull.height)))
          }
          const onEnd = e => {
            if (!pull) return
            const state = pull
            pull = null
            if (!state.locked) return
            const first = state.samples[0]
            const last = state.samples.at(-1)
            const v = first && last && Math.abs(last.y - first.y) >= 12
              ? (last.y - first.y) / Math.max(1, last.at - first.at)
              : 0
            panel.style.transition = ""
            const scrim = this.sheetScrim()
            if (scrim) scrim.style.transition = ""
            const close = e.type === "touchend" && (v > 0.45 || state.dy > Math.min(150, state.height * 0.28))
            if (close) {
              if (!still()) {
                panel.style.translate = "0 100%"
                if (scrim) scrim.style.opacity = "0"
              }
              this.close()
              if (!this.el.dataset.close) {
                setTimeout(() => { if (!this.isOpen) clearStyles() }, 260)
              }
            } else {
              panel.style.translate = ""
              if (scrim) scrim.style.opacity = ""
            }
          }
          const ac = new AbortController()
          panel.addEventListener("touchstart", onStart, {passive: true, signal: ac.signal})
          panel.addEventListener("touchmove", onMove, {passive: false, signal: ac.signal})
          panel.addEventListener("touchend", onEnd, {passive: true, signal: ac.signal})
          panel.addEventListener("touchcancel", onEnd, {passive: true, signal: ac.signal})
          this.swipeDownOff = () => { ac.abort(); this.pullReset() }
        }
      }
    </script>
    """
  end

  @doc "Opens a sheet the browser holds (one rendered with no `close`)."
  @spec open_sheet(JS.t(), String.t()) :: JS.t()
  def open_sheet(js \\ %JS{}, id) do
    js = JS.set_attribute(js, {"data-state", "open"}, to: "#" <> id)
    if id == "palette", do: JS.dispatch(js, "overlay:focus", to: "#palette"), else: js
  end

  @doc "Closes a sheet or menu the browser holds; focus goes back to its trigger."
  @spec close_sheet(JS.t(), String.t()) :: JS.t()
  def close_sheet(js \\ %JS{}, id),
    do: JS.set_attribute(js, {"data-state", "closed"}, to: "#" <> id)

  @doc """
  Pushes an event whose answer may patch the page, after a `close_sheet/2`. A
  phone sheet steps back over its history entry as it closes, and would undo a
  patch that came first.
  """
  @spec after_close(JS.t(), String.t(), map()) :: JS.t()
  def after_close(js, event, value),
    do: JS.dispatch(js, "ontic:after-close", detail: %{event: event, value: value})

  defp close_js(event) when is_binary(event), do: JS.push(event)
  defp close_js(%JS{} = js), do: js

  defp scrim_desk(:drawer), do: nil
  defp scrim_desk(:dialog), do: nil
  defp scrim_desk(:inline), do: "panel:hidden"
  defp scrim_desk(_desk), do: "desk:hidden"

  defp sheet_desk(:popover, _align, width, true),
    do: [
      "desk:absolute desk:top-0 desk:left-0 desk:animate-pop-in desk:rounded-xl desk:border desk:border-line desk:shadow-pop",
      if(width == :panel, do: "desk:w-(--o-layout-panel)", else: "desk:w-(--o-layout-pop)")
    ]

  defp sheet_desk(:popover, align, width, _follow),
    do: [
      "desk:absolute desk:top-full desk:mt-2 desk:animate-pop-in desk:rounded-xl desk:border desk:border-line desk:shadow-pop",
      if(width == :panel, do: "desk:w-(--o-layout-panel)", else: "desk:w-(--o-layout-pop)"),
      if(align == :start, do: "desk:left-0", else: "desk:right-6")
    ]

  defp sheet_desk(:dialog, _align, width, _follow),
    do: [
      "o-dialog desk:fixed desk:top-1/2 desk:left-1/2 desk:-translate-x-1/2 desk:-translate-y-1/2 desk:max-h-5/6 desk:max-w-full desk:rounded-xl desk:border desk:border-line desk:shadow-sheet",
      if(width == :panel, do: "desk:w-(--o-layout-panel)", else: "desk:w-(--o-layout-pop)")
    ]

  defp sheet_desk(:drawer, _align, _width, _follow), do: drawer()

  defp sheet_desk(:inline, _align, _width, _follow),
    do: [
      drawer(),
      "o-inline panel:sticky panel:inset-auto panel:top-under-tabs panel:z-auto panel:max-h-under-tabs panel:shrink-0 panel:self-start panel:rounded-xl panel:border panel:shadow-hairline"
    ]

  defp sheet_desk(:none, _align, _width, _follow), do: "desk:hidden"
  defp sheet_desk(:flow, _align, _width, _follow), do: "o-flow"

  defp drawer,
    do:
      "o-drawer desk:fixed desk:inset-y-0 desk:right-0 desk:w-(--o-layout-drawer) desk:border-l desk:border-line desk:shadow-sheet"

  @doc """
  A menu (ontic.web.shell.req.sheets_and_menus): a trigger and a list of
  items under it, or above it, full width, with `up`. The list is
  `#<id>-menu`, named by `label`, which heads it when `title`.

  The `trigger` slot is `#<id>-button`: with `icon` an icon button named
  by the slot's `label`, otherwise a button that draws the slot's content
  beside a chevron (`chevron`, up and down unless a compact trigger names
  the down one), its look from the slot's `class`. Each `item` is a
  link with `navigate`, a file picker's label with `for`, and otherwise a
  button that runs `on_pick`, an event name or a JS command. `checked`
  makes it a menuitemradio with a check, `icon` leads it, and `value`
  lands on it as data-value; `heading` sets a muted label and a hairline
  over the item, starting a group. `page` puts an item on a second page
  of the menu, hidden until a `stay` item turns to it with `menu_page/2`
  (Older versions), and opening the menu turns it back to its first. A
  pick closes the menu unless the item is `stay`; the `note` slot
  is a line under the items, set off by a hairline. The list's edge is
  `edge`, so a menu opened inside a raised sheet stands apart from it. A button item carries data-control, so one whose
  pick sends an event dims while the socket is down, as the other shared
  controls do.

  The browser holds it: it renders closed and the trigger toggles it. The
  .Overlay hook, the one `sheet/1` runs, sets aria-expanded on the trigger,
  focuses the checked or first item, moves through the items with the
  arrows, Home and End, closes on Escape, Tab or a pointer down outside
  (never on a toast), and gives focus back to the trigger. The list is
  capped at the room the viewport, or the box that scrolls the menu,
  leaves beside the trigger and scrolls past it. A list that opens down
  and does not fit under its trigger opens above it when there is more
  room there.
  """
  attr :id, :string, required: true
  attr :label, :string, required: true, doc: "names the list"
  attr :title, :boolean, default: false, doc: "heads the list with its label"
  attr :up, :boolean, default: false
  attr :class, :any, default: nil

  attr :phone_open, :any,
    default: nil,
    doc: "command that opens a phone sheet in place of the menu"

  attr :phone_target, :string, default: nil, doc: "id of the phone sheet"

  slot :trigger, required: true do
    attr :label, :string, required: true
    attr :icon, :string
    attr :class, :any
    attr :chevron, :string, doc: "the chevron beside the content, up and down by default"
    attr :hide_chevron, :boolean
  end

  slot :item, required: true do
    attr :id, :string
    attr :heading, :any, doc: "a muted label over this item that starts a group"
    attr :icon, :string
    attr :shortcut, :string
    attr :action, :string, doc: "an action of OnticWeb.Shortcuts, whose key it shows"
    attr :on_pick, :any
    attr :navigate, :string
    attr :for, :string
    attr :checked, :boolean
    attr :value, :string, doc: "carried as data-value"
    attr :class, :any
    attr :disabled, :boolean, doc: "a button item that cannot be picked now"
    attr :stay, :boolean, doc: "a pick keeps the menu open, as one that opens a page of it"

    attr :page, :string,
      doc: "the page of the menu the item sits on, hidden until `menu_page/2` turns to it"
  end

  slot :note

  def menu(assigns) do
    menu_toggle = toggle_menu(assigns.id, assigns.item)

    assigns =
      assign(assigns,
        menu_toggle: assigns.phone_open && menu_toggle,
        toggle: if(assigns.phone_open, do: JS.dispatch("overlay:toggle"), else: menu_toggle)
      )

    ~H"""
    <div
      id={@id}
      phx-hook=".Overlay"
      data-kind="menu"
      data-state="closed"
      data-trigger={"#" <> @id <> "-button"}
      data-up={@up}
      data-menu-toggle={@menu_toggle}
      data-phone-open={@phone_open}
      data-phone-target={@phone_target}
      class={["relative", @class]}
    >
      <%= for trigger <- @trigger do %>
        <.icon_button
          :if={trigger[:icon]}
          id={@id <> "-button"}
          icon={trigger.icon}
          label={trigger.label}
          expanded={false}
          aria-haspopup="menu"
          aria-controls={@id <> "-menu"}
          phx-click={@toggle}
          class={trigger[:class]}
        />
        <button
          :if={!trigger[:icon]}
          id={@id <> "-button"}
          type="button"
          aria-haspopup="menu"
          aria-expanded="false"
          aria-controls={@id <> "-menu"}
          aria-label={trigger.label}
          phx-click={@toggle}
          class={["cursor-pointer", trigger[:class]]}
        >
          {render_slot(trigger)}
          <.icon
            :if={!trigger[:hide_chevron]}
            name={trigger[:chevron] || "hero-chevron-up-down-micro"}
            class="ml-auto size-4 shrink-0 text-icon"
          />
        </button>
      <% end %>
      <div
        id={@id <> "-menu"}
        role="menu"
        aria-label={@label}
        class={[
          "o-menu absolute layer-menu max-h-menu animate-pop-in overflow-y-auto overscroll-contain rounded-xl border border-edge bg-raised p-1.5 shadow-pop",
          if(@up,
            do: "inset-x-0 bottom-full mb-1.5",
            else: "top-full right-0 mt-1.5 w-max min-w-full max-w-(--o-layout-pop)"
          )
        ]}
      >
        <p :if={@title} class="px-2.5 pt-1.5 pb-1 text-meta font-semibold text-graphite">{@label}</p>
        <%= for item <- @item do %>
          <p
            :if={item[:heading]}
            role="presentation"
            data-page={item[:page]}
            class={[
              "mt-1 border-t border-line px-2.5 pt-2 pb-1 text-caption font-semibold text-graphite",
              item[:page] && "hidden"
            ]}
          >
            {item.heading}
          </p>
          <.menu_item item={item} menu={@id} />
        <% end %>
        <p
          :for={note <- @note}
          class="mt-1 border-t border-line px-2.5 pt-1.5 pb-1.5 text-caption text-pretty text-graphite"
        >
          {render_slot(note)}
        </p>
      </div>
    </div>
    """
  end

  attr :item, :map, required: true
  attr :menu, :string, required: true

  attr :close, :any,
    default: nil,
    doc: "what a pick runs after on_pick; closes the menu by default"

  defp menu_item(assigns) do
    item = assigns.item

    assigns =
      assign(assigns,
        pick:
          if(item[:stay],
            do: pick_js(item[:on_pick]),
            else:
              item[:on_pick] |> pick_js() |> then_js(assigns.close || close_sheet(assigns.menu))
          ),
        checked: Map.get(item, :checked),
        page: item[:page],
        classes: [
          "menu-item",
          item[:page] && "hidden",
          # The room the check takes on the checked item, so labels line up.
          Map.get(item, :checked) == false && "pr-9",
          item[:class]
        ]
      )

    ~H"""
    <.link
      :if={@item[:navigate] || @item[:patch]}
      id={@item[:id]}
      navigate={@item[:navigate]}
      patch={@item[:patch]}
      phx-click={@item[:patch] && @pick}
      role="menuitem"
      data-value={@item[:value]}
      class={@classes}
    >
      <.menu_item_body item={@item} checked={@checked} />
    </.link>
    <a
      :if={!@item[:navigate] && !@item[:patch] && @item[:href]}
      id={@item[:id]}
      href={@item.href}
      download={@item[:download]}
      target={!@item[:download] && "_blank"}
      rel="noopener noreferrer"
      role="menuitem"
      phx-click={@pick}
      class={@classes}
    >
      <.menu_item_body item={@item} checked={@checked} />
    </a>
    <label
      :if={!@item[:navigate] && !@item[:patch] && !@item[:href] && @item[:for]}
      id={@item[:id]}
      for={@item.for}
      role="menuitem"
      tabindex="-1"
      phx-click={close_sheet(@menu)}
      data-value={@item[:value]}
      class={@classes}
    >
      <.menu_item_body item={@item} checked={@checked} />
    </label>
    <button
      :if={!@item[:navigate] && !@item[:patch] && !@item[:href] && !@item[:for]}
      id={@item[:id]}
      type="button"
      role={if(@checked == nil, do: "menuitem", else: "menuitemradio")}
      aria-checked={@checked != nil && to_string(@checked)}
      phx-click={@pick}
      data-value={@item[:value]}
      data-page={@page}
      data-copy-menu={@item[:copy]}
      data-copy-here={@item[:copy_here]}
      data-copy-image={@item[:copy_image]}
      data-control
      disabled={@item[:disabled]}
      class={[@classes, "disabled:cursor-not-allowed disabled:opacity-50"]}
    >
      <.menu_item_body item={@item} checked={@checked} />
    </button>
    """
  end

  attr :item, :map, required: true
  attr :checked, :any, required: true

  defp menu_item_body(assigns) do
    ~H"""
    <.icon :if={@item[:icon]} name={@item.icon} class="size-4 shrink-0 text-icon" />
    <span :if={@item[:label]} class="min-w-0 flex-1 wrap-anywhere">{@item.label}</span>
    {if !@item[:label], do: render_slot(@item)}
    <.kbd :if={@item[:shortcut]}>{@item.shortcut}</.kbd>
    <.shortcut_key :if={@item[:action]} action={@item.action} hint />
    <.icon :if={@checked} name="hero-check-mini" class="ml-auto size-4 shrink-0 text-ink" />
    """
  end

  # Opening or closing a menu with pages turns it back to its first.
  defp toggle_menu(id, items) do
    js = if Enum.any?(items, & &1[:page]), do: show_page(id, "main"), else: %JS{}
    JS.toggle_attribute(js, {"data-state", "open", "closed"}, to: "#" <> id)
  end

  @doc """
  Turns menu `id` to `page` in place: the items and headings of that page
  show and every other page's hide, and focus goes to its first item. A
  `stay` item's `on_pick` runs it, as Older versions and its Back do.
  """
  @spec menu_page(String.t(), String.t()) :: JS.t()
  def menu_page(id, page), do: id |> show_page(page) |> JS.focus_first(to: "#" <> id <> "-menu")

  # The first page's items carry no data-page, so a menu with no pages
  # carries nothing extra; turning to another page hides every row of the
  # list but that page's.
  defp show_page(id, "main") do
    list = "#" <> id <> "-menu"

    %JS{}
    |> JS.add_class("hidden", to: "#{list} > [data-page]")
    |> JS.remove_class("hidden", to: "#{list} > :not([data-page])")
  end

  defp show_page(id, page) do
    list = "#" <> id <> "-menu"

    %JS{}
    |> JS.add_class("hidden", to: "#{list} > :not([data-page='#{page}'])")
    |> JS.remove_class("hidden", to: "#{list} > [data-page='#{page}']")
  end

  defp pick_js(nil), do: %JS{}
  defp pick_js(event) when is_binary(event), do: JS.push(event)
  defp pick_js(%JS{} = js), do: js

  defp then_js(%JS{ops: first}, %JS{ops: next}), do: %JS{ops: first ++ next}

  @doc """
  A context menu (ontic.web.shell.req.context_menus): the list a right
  click, Shift+F10 or the Menu key opens where the pointer is, over a rail
  row or a thread's message. The page renders it only while it is open,
  with `x` and `y` the point in the viewport (and `up`, the top of a
  button it opened from), so a page at rest carries none of it. The .Overlay hook places the list at that point in point
  mode, held inside the viewport and the band between the sticky top
  (`[data-band=top]`) and the dock (`[data-band=bottom]`), and runs it as
  `menu/1`'s list: focus on the first item, the arrows, Home and End, and
  Escape, Tab or a tap outside (never on a toast) run `close`, an event
  or a JS command, and focus goes back to what they pressed. A finger's tap
  outside only closes it, and presses nothing below.

  Each item is `menu/1`'s, with `on_pick` run before `close`, or alone
  with `stay`, for an item that opens another page of the menu in place,
  or `navigate`, a link to the page the item opens, or `href`, a page
  outside Ontic it opens in a new tab, closing the menu.
  `copy` writes its text to the clipboard inside the click, so the
  browser allows it, and `separated` sets a hairline over the item with
  no label, as a destructive action at the bottom takes. The `note` slot
  sits under the items, as a refusal does. The list is opaque raised
  with its `edge`, on layer-menu.

  Annotate page closes every context menu under its own hairline
  (ontic.web.shell.req.page_annotator): it closes the menu and snaps the
  page under it. `annotate` false leaves it out, for the page's own menu,
  which draws it as an item.
  """
  attr :id, :string, required: true
  attr :label, :string, required: true, doc: "names the list"
  attr :x, :integer, required: true
  attr :y, :integer, required: true
  attr :close, :any, required: true, doc: "the event or JS that closes it"
  attr :key, :string, default: nil, doc: "a new key focuses the first item, as a new page does"

  attr :up, :integer,
    default: nil,
    doc: "the top of the button it opened from, which it opens above when short of room"

  attr :opener, :string,
    default: nil,
    doc: "the id of the row or button it opened on, which reads aria-expanded while it is open"

  attr :annotate, :boolean, default: true, doc: "ends with Annotate page"
  attr :layer, :atom, default: :menu, values: [:menu, :top], doc: ":top opens over a sheet"

  attr :items, :list, default: []

  slot :item do
    attr :id, :string
    attr :heading, :any, doc: "a muted label over this item that starts a group"
    attr :separated, :boolean, doc: "a hairline over this item with no label"
    attr :icon, :string
    attr :shortcut, :string
    attr :action, :string, doc: "an action of OnticWeb.Shortcuts, whose key it shows"
    attr :group, :atom
    attr :on_pick, :any
    attr :copy, :string, doc: "text a pick writes to the clipboard"

    attr :copy_here, :boolean,
      doc: "`copy` is a path, written with the address the owner's browser is on"

    attr :patch, :string
    attr :navigate, :string, doc: "the page a pick opens, as a link"
    attr :href, :string, doc: "a page outside Ontic a pick opens in a new tab"
    attr :stay, :boolean, doc: "a pick keeps the menu open, as one that opens a page of it"
    attr :checked, :boolean
    attr :class, :any
  end

  slot :note, doc: "a line under the items, such as a refusal"

  def context_menu(assigns) do
    assigns =
      assign(assigns,
        close_js: close_js(assigns.close),
        ordered: ctx_groups(assigns.item ++ assigns.items)
      )

    ~H"""
    <div
      id={@id}
      phx-hook=".Overlay"
      data-kind="menu"
      data-state="open"
      data-close={@close_js}
      data-x={@x}
      data-y={@y}
      data-up={@up}
      data-key={@key}
      data-opener={@opener}
    >
      <div
        data-ctx-scrim
        aria-hidden="true"
        class={[
          "o-ctx-scrim fixed inset-0 bg-scrim desk:hidden phone-side:block",
          if(@layer == :top, do: "layer-toast", else: "layer-menu")
        ]}
      >
      </div>
      <div
        id={@id <> "-menu"}
        role="menu"
        aria-label={@label}
        class={[
          "o-menu fixed top-0 left-0 max-h-menu w-max min-w-56 max-w-(--o-layout-pop) animate-pop-in overflow-y-auto overscroll-contain rounded-xl border border-edge bg-raised p-1.5 shadow-pop",
          if(@layer == :top, do: "layer-toast", else: "layer-menu")
        ]}
      >
        <div
          data-sheet-grab
          aria-hidden="true"
          class="sticky top-0 flex h-8 shrink-0 cursor-grab touch-none items-center justify-center bg-raised desk:hidden phone-side:flex"
        >
          <span class="h-1 w-9 rounded-full bg-line-strong"></span>
        </div>
        <%= for item <- @ordered do %>
          <p
            :if={item[:heading]}
            role="presentation"
            class="border-line px-2.5 pt-2 pb-1 text-caption font-semibold text-graphite not-first:mt-1 not-first:border-t"
          >
            {item.heading}
          </p>
          <div
            :if={item[:separated] && !item[:heading]}
            role="separator"
            class="my-1 border-t border-line"
          >
          </div>
          <.menu_item item={item} menu={@id} close={@close_js} />
        <% end %>
        <div :if={@annotate} role="separator" class="my-1 border-t border-line"></div>
        <.menu_item
          :if={@annotate}
          item={
            %{
              id: @id <> "-annotate",
              icon: "hero-camera-mini",
              on_pick: snap_page(),
              label: "Annotate page",
              action: "annotate"
            }
          }
          menu={@id}
          close={@close_js}
        />
        <.menu_item
          :if={@annotate}
          item={
            %{
              id: @id <> "-part",
              icon: "hero-cursor-arrow-rays-mini",
              on_pick: snap_page(%JS{}, :part),
              label: "Comment on a part"
            }
          }
          menu={@id}
          close={@close_js}
        />
        <div :for={note <- @note} class="mt-1 border-t border-line px-1 pt-1.5 pb-0.5">
          {render_slot(note)}
        </div>
      </div>
    </div>
    """
  end

  @doc """
  The image that a browser named in a right click on it (`assets/js/images.js`): where its whole
  file is on this Ontic, its name, and the button that opens it, nil in the viewer. Nil for none.
  """
  @spec image(term()) :: %{src: String.t(), name: String.t(), open: String.t() | nil} | nil
  def image(%{"src" => "/" <> rest = src} = params) do
    if not String.starts_with?(rest, ["/", "\\"]) do
      open = params["open"]

      %{
        src: src,
        name: if(is_binary(params["name"]), do: params["name"], else: "Image"),
        open: if(is_binary(open) and open =~ ~r/\A[A-Za-z][\w-]*\z/, do: open)
      }
    end
  end

  def image(_none), do: nil

  @doc "What a right click on `image/1` leads the menu `id` with."
  @spec image_items(String.t(), map() | nil) :: [map()]
  def image_items(_id, nil), do: []

  def image_items(id, image) do
    open =
      image.open &&
        %{
          id: id <> "-image-open",
          group: :open,
          icon: "hero-arrows-pointing-out-mini",
          label: "Open",
          on_pick: JS.dispatch("click", to: "#" <> image.open)
        }

    download = %{
      id: id <> "-image-download",
      group: :open,
      icon: "hero-arrow-down-tray-mini",
      label: "Download",
      href: image.src,
      download: image.name
    }

    copy = %{
      id: id <> "-image-copy",
      group: :open,
      icon: "hero-photo-mini",
      label: "Copy image",
      copy_image: image.src
    }

    Enum.filter([copy, open, download], & &1)
  end

  @doc """
  Copy image and Download at the top of an open image, whose whole file is at `src`. How the
  copy went shows under them for a moment.
  """
  attr :id, :string, required: true
  attr :src, :string, required: true
  attr :name, :string, required: true

  def image_actions(assigns) do
    ~H"""
    <div data-image-actions class="relative flex shrink-0 items-center gap-1">
      <.icon_button
        id={@id <> "-copy"}
        icon="hero-document-duplicate-mini"
        label="Copy image"
        data-copy-image={@src}
      />
      <.icon_button
        id={@id <> "-download"}
        icon="hero-arrow-down-tray-mini"
        label="Download"
        href={@src}
        download={@name}
      />
      <span
        data-copy-label
        aria-live="polite"
        class="pointer-events-none absolute top-full right-0 mt-1 rounded-sm bg-safe-ink px-2 py-0.5 text-caption font-semibold whitespace-nowrap text-safe-canvas shadow-tip empty:hidden"
        phx-no-format
      ></span>
    </div>
    """
  end

  @doc "Orders context menu items, keeping page actions last and visible group boundaries intact."
  @spec ctx_groups([map()]) :: [map()]
  def ctx_groups(items) do
    groups = Enum.group_by(items, &ctx_group/1)
    actions = Map.get(groups, :act, [])
    divided_actions? = Enum.any?(actions, &(&1[:heading] || &1[:separated]))

    for group <- [:open, :act, :copy, :danger, :page],
        {item, index} <- Enum.with_index(Map.get(groups, group, [])),
        reduce: [] do
      acc ->
        item =
          cond do
            acc == [] ->
              Map.delete(item, :separated)

            index == 0 and (group == :danger or (group == :copy and divided_actions?)) ->
              Map.put(item, :separated, true)

            true ->
              item
          end

        [item | acc]
    end
    |> Enum.reverse()
  end

  defp ctx_group(%{group: group}) when group in [:open, :act, :copy, :danger, :page], do: group
  defp ctx_group(%{copy: copy}) when is_binary(copy), do: :copy

  defp ctx_group(item) do
    if item[:navigate] || item[:patch] || item[:href], do: :open, else: :act
  end

  @doc "Builds the open menu for a row whose items were resolved by its owner."
  @spec row_context(map(), String.t(), [map()]) :: map() | nil
  def row_context(_params, _label, []), do: nil

  def row_context(params, label, items) do
    %{
      opener: params["opener"] || params["row"],
      x: row_point(params["x"]),
      y: row_point(params["y"]),
      up: if(is_integer(params["up"]), do: params["up"]),
      label: label,
      items: items
    }
  end

  defp row_point(n) when is_integer(n), do: n
  defp row_point(_), do: 0

  @doc "Draws a list's context menu, when it has one open."
  attr :id, :string, required: true
  attr :ctx, :map, default: nil
  attr :close, :any, default: "ctx_close"
  attr :layer, :atom, default: :menu

  def row_context(assigns) do
    ~H"""
    <.context_menu
      :if={@ctx}
      id={@id}
      label={@ctx.label}
      x={@ctx.x}
      y={@ctx.y}
      up={@ctx[:up]}
      opener={@ctx.opener}
      items={@ctx.items}
      close={@close}
      layer={@layer}
    />
    """
  end

  @doc "Opens a row's right-click menu with a tap."
  attr :id, :string, required: true
  attr :row, :any, default: true, doc: "the row's id, for a button beside its row"
  attr :class, :any, default: nil

  def row_menu_button(assigns) do
    ~H"""
    <.icon_button
      id={@id}
      icon="hero-ellipsis-horizontal-micro"
      label="Row actions"
      size="sm"
      aria-haspopup="menu"
      expanded={false}
      data-row-menu={@row}
      class={@class}
    />
    """
  end

  @doc """
  Snaps the page they are on and opens it in the annotator, or with `:part`
  turns on the picker, so they tap the part to comment on first. It works
  from any control on any page (`OnticWeb.PageSnap`).
  """
  @spec snap_page(JS.t(), :page | :part) :: JS.t()
  def snap_page(js \\ %JS{}, what \\ :page),
    do: JS.dispatch(js, "ontic:snap", detail: %{part: what == :part})

  @doc """
  The one listener behind a list's context menus
  (ontic.web.shell.req.row_menus): a box around the rows that match
  `rows`, a CSS selector over rows that carry an id. A right click on one,
  or Shift+F10 or the Menu key on a focused one, sends `ctx_open` with the
  row's id and the point (under the row from the keyboard) to whatever
  owns the box, the page or its component. The owner keeps one `ctx`
  assign, nil at rest, and renders `context_menu/1` only while it is open,
  outside any stream, so a list at rest carries nothing for its menus.
  Shift with the right click, and a right click on text they selected inside
  the row, keep the browser's own menu. The box takes no box of its own
  (`contents`) unless `class` gives it one.

  A button in a row marked `data-row-menu` opens the same menu under
  itself, so a phone, which has no right click, loses nothing. A button
  beside its row names the row's id in `data-row-menu`, and `data-menu-page`
  opens one page of the menu. With `data-tap-only` that button is the one way a
  finger opens it, and a long press opens no row's menu.
  """
  attr :id, :string, required: true
  attr :rows, :string, required: true, doc: "the CSS selector of the rows that open a menu"
  attr :class, :any, default: "contents"
  attr :rest, :global
  slot :inner_block, required: true

  def row_menus(assigns) do
    ~H"""
    <div id={@id} phx-hook=".RowMenu" data-rows={@rows} data-row-menus class={@class} {@rest}>
      {render_slot(@inner_block)}
    </div>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".RowMenu">
      import {pushAside} from "@/js/push_aside.js"
      // A row's context menu opens where the pointer is, or under the row
      // from the keyboard. Shift with a right click leaves the browser's own
      // menu. The page reads what the row needs when it opens.
      const picked = row => {
        const s = window.getSelection?.()
        return s && !s.isCollapsed && s.toString().trim() !== "" && row.contains(s.anchorNode)
      }
      export default {
        mounted() {
          const open = (event, x, y) => {
            const row = event.target.closest?.(this.el.dataset.rows)
            if (!row || !row.id || !this.el.contains(row) || picked(row)) return
            event.preventDefault()
            if (!x && !y) { const r = row.getBoundingClientRect(); x = r.left + 16; y = r.bottom }
            // A row that the browser drew itself says what it is, since the server never saw it.
            const {localMatch, key, label} = row.dataset
            const own = localMatch ? {path: key, label} : {}
            pushAside("ctx_open", {row: row.id, x: Math.round(x), y: Math.round(y), ...own}, this.el)
          }
          this.el.addEventListener("contextmenu", event => {
            if (event.defaultPrevented || (event.shiftKey && event.button === 2)) return
            if (event.pointerType === "touch" && "tapOnly" in this.el.dataset) return
            open(event, event.clientX, event.clientY)
          })
          // Browsers on a Mac send no contextmenu for these keys.
          this.el.addEventListener("keydown", event => {
            if (event.defaultPrevented || event.repeat) return
            if (event.key === "ContextMenu" || (event.key === "F10" && event.shiftKey)) open(event)
          })
          this.el.addEventListener("click", event => {
            const more = event.target.closest?.("[data-row-menu]")
            if (more?.closest("[data-row-menus]") !== this.el) return
            const row = more.dataset.rowMenu
              ? document.getElementById(more.dataset.rowMenu)
              : more.closest(this.el.dataset.rows)
            if (!row || !row.id || !this.el.contains(row)) return
            const r = more.getBoundingClientRect()
            const at = {
              row: row.id, opener: more.id, x: Math.round(r.left), y: Math.round(r.bottom + 4), up: Math.round(r.top - 4),
              page: more.dataset.menuPage
            }
            pushAside("ctx_open", at, this.el)
          })
        },
      }
    </script>
    """
  end

  @doc """
  A handle they drag to size what sits beside it
  (ontic.web.shell.req.rail_width, ontic.web.shell.req.rail_split): a
  separator that takes focus. A drag or the arrow keys size `target`, the DOM id
  of the box, and a double click or Enter gives the box back its own size. The
  .Resize hook keeps the size in localStorage under `key` and applies it when
  the handle mounts.

  With `axis={:x}` it sizes a width in px between `min` and `max`. The box grows as
  the handle moves right, and its right edge never passes 45 percent of the
  window, so what stands beside it keeps the larger part. With `var` the size
  goes to that custom property on the document root instead of the box's own
  style, so everything that reads the token follows it. With `grows={:left}` it
  stands on the left edge of a box at the window's right side, which grows as the
  handle moves left, up to `max`.

  With `axis={:y}` the handle stands on the box's top edge, and the box grows as it
  moves up. The size is a share of the positioned box around it, in percent, so
  it holds in a window of any height. It goes to `var`, and the box's own CSS
  sets its bounds. Home and End go to them.
  """
  attr :id, :string, required: true
  attr :target, :string, required: true, doc: "the DOM id of the box it sizes"
  attr :key, :string, required: true, doc: "the localStorage key that keeps the size"
  attr :label, :string, required: true
  attr :axis, :atom, default: :x, values: [:x, :y]
  attr :min, :integer, default: nil
  attr :max, :integer, default: nil
  attr :var, :string, default: nil, doc: "a root custom property that takes the size"
  attr :grows, :atom, default: :right, values: [:right, :left]
  attr :class, :any, default: nil
  slot :inner_block

  def resize_handle(assigns) do
    ~H"""
    <div
      id={@id}
      phx-hook=".Resize"
      phx-mounted={
        JS.ignore_attributes(["aria-valuenow", "aria-valuemin", "aria-valuemax", "aria-valuetext"])
      }
      role="separator"
      aria-orientation={if(@axis == :y, do: "horizontal", else: "vertical")}
      aria-controls={@target}
      aria-label={@label}
      tabindex="0"
      data-resize-target={@target}
      data-key={@key}
      data-min={@min}
      data-max={@max}
      data-var={@var}
      data-grows={@grows}
      class={[
        "touch-none select-none",
        if(@axis == :y, do: "cursor-row-resize", else: "cursor-col-resize"),
        @class
      ]}
    >
      {render_slot(@inner_block)}
    </div>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".Resize">
      const STEP = 16
      export default {
        mounted() {
          const el = this.el
          // A height is kept as a share of the box around it, a width in px.
          this.tall = el.getAttribute("aria-orientation") === "horizontal"
          this.back = el.dataset.grows === "left"
          this.apply(this.saved())
          const at = e => this.tall ? -e.clientY : this.back ? -e.clientX : e.clientX
          el.addEventListener("pointerdown", e => {
            if (e.button !== 0 || !e.isPrimary || !this.box()) return
            try { el.setPointerCapture(e.pointerId) } catch (_) { return }
            e.preventDefault()
            this.drag = {id: e.pointerId, at: at(e), size: this.size(), kept: this.kept}
          })
          el.addEventListener("pointermove", e => {
            if (this.drag?.id === e.pointerId) this.apply(this.value(this.drag.size + at(e) - this.drag.at))
          })
          const end = e => {
            if (this.drag?.id !== e.pointerId) return
            const moved = this.drag.at !== at(e)
            this.drag = null
            if (moved) this.save(this.value(this.size()))
          }
          const drop = e => {
            if (!this.tall) return end(e)
            if (this.drag?.id !== e.pointerId) return
            this.apply(this.drag.kept)
            this.drag = null
          }
          el.addEventListener("pointerup", end)
          el.addEventListener("pointercancel", drop)
          if (this.tall) el.addEventListener("lostpointercapture", drop)
          el.addEventListener("dblclick", () => this.save(null))
          el.addEventListener("keydown", e => {
            if (e.metaKey || e.ctrlKey || e.altKey || !this.box()) return
            const size = this.size()
            const to = this.tall
              ? {ArrowUp: size + STEP, ArrowDown: size - STEP, Home: 0, End: this.frame()}[e.key]
              : {[this.back ? "ArrowRight" : "ArrowLeft"]: size - STEP, [this.back ? "ArrowLeft" : "ArrowRight"]: size + STEP}[e.key]
            if (e.key !== "Enter" && to === undefined) return
            e.preventDefault()
            if (e.key === "Enter") return this.save(null)
            // A size of nothing would read as a reset, so the least is 1.
            const next = this.value(Math.max(to, 1))
            if (!this.tall) return this.save(next)
            // CSS bounds a height, so what is kept is what it came to.
            this.apply(next)
            this.save(this.value(this.size()))
          })
          // A fold leaves the last reading behind.
          if (this.tall) el.addEventListener("focus", () => this.apply(this.kept))
          // From the saved size, so a window that was narrow for a while gives it back.
          this.resized = () => this.apply(this.saved() ?? this.kept)
          window.addEventListener("resize", this.resized)
        },
        updated() { this.apply(this.kept) },
        destroyed() { window.removeEventListener("resize", this.resized) },
        box() { return document.getElementById(this.el.dataset.resizeTarget) },
        frame() { return this.box().offsetParent?.clientHeight || 0 },
        size() { return this.tall ? this.box().getBoundingClientRect().height : this.box().offsetWidth },
        value(px) {
          if (!this.tall) return px
          return this.frame() ? Math.round(Math.max(px, 1) / this.frame() * 10000) / 100 : this.kept
        },
        most() {
          const {min, max} = this.el.dataset
          if (this.back) return Number(max)
          const start = this.box().getBoundingClientRect().left
          return Math.max(Number(min), Math.min(Number(max) || Infinity, window.innerWidth * 0.45 - start))
        },
        saved() {
          try {
            const size = Number(localStorage.getItem(this.el.dataset.key))
            return Number.isFinite(size) && size > 0 ? size : null
          } catch (_) { return null }
        },
        save(size) {
          this.apply(size)
          try {
            if (this.kept) localStorage.setItem(this.el.dataset.key, this.kept)
            else localStorage.removeItem(this.el.dataset.key)
          } catch (_) {}
        },
        apply(size) {
          const box = this.box(), {min} = this.el.dataset, root = document.documentElement
          if (!box) return
          if (this.tall) return this.share(size)
          const most = this.most()
          this.kept = size ? Math.round(Math.max(Number(min), Math.min(size, most))) : null
          if (this.el.dataset.var) {
            if (this.kept) root.style.setProperty(this.el.dataset.var, this.kept + "px")
            else root.style.removeProperty(this.el.dataset.var)
          } else if (this.kept) {
            box.style.setProperty("width", this.kept + "px")
            box.style.setProperty("max-width", "none")
          } else {
            box.style.removeProperty("width")
            box.style.removeProperty("max-width")
          }
          this.el.setAttribute("aria-valuemin", min)
          this.el.setAttribute("aria-valuemax", Math.round(most))
          this.el.setAttribute("aria-valuenow", this.size())
        },
        share(size) {
          const {style} = document.documentElement, name = this.el.dataset.var
          this.kept = size || null
          const css = this.kept ? this.kept + "%" : ""
          if (style.getPropertyValue(name) !== css) style.setProperty(name, css)
          // The phone hides the box, which then has no size to read.
          if (!this.frame()) return
          const now = Math.round(this.size() / this.frame() * 100)
          this.el.setAttribute("aria-valuenow", now)
          this.el.setAttribute("aria-valuetext", now + "%")
        },
      }
    </script>
    """
  end

  ## Combobox

  @doc """
  A combobox (ontic.web.shell.req.combobox): a list under a field, or
  above it with `up`, that filters as they type and pick with the keys,
  while focus stays in the field. `for` selects the field it serves, and
  `label` names the list (`#<id>-list`, role listbox).

  Its options arrive as data: `options` renders them with the page, and
  `event` names a `push_event` that replaces them, `%{hash: h, options:
  [...]}`, which the list skips when `hash` has not changed. Until either
  gives it options it shows `loading` beside a spinner; when none matches
  it shows `empty`. An option is a map with `value` (what a pick puts in
  the field), `label`, and optionally `hint`, `description`, `tag` (one
  muted word on its right), `group` (a heading over each run of options
  that share it, shown while the field holds no query) and `keys` (more
  names it answers to, such as aliases).

  With `prefix` it opens while the field's text starts with `prefix` and
  holds no space yet, filters by what follows it, and a pick writes
  `prefix`, the value and a space in place of that word, keeping the text
  after it. Without one it filters by the whole text and a pick writes
  the value. Either way the pick sends `input` on the field, then
  `combobox:pick` with the value. A `combobox:open` event on `#<id>`
  opens it from a button: an empty field gets `prefix`, and a field with
  other text lists everything, and a pick then puts the command in front
  of that text. A `combobox:close` event closes the list without editing the field.

  With `anywhere` it also opens on a word that starts with one of
  `sigils` (default `prefix`) after a space or a line break mid-sentence
  (ontic.web.threads.req.mid_sentence_skills): the word before the caret
  is the query, and only options marked `anywhere` list. Mid-sentence it
  opens once a letter follows the sigil and something matches, so a path
  such as /tmp or a price such as $100 never flashes an empty list, and
  it stays shut inside inline code or an open fence and while an IME
  composes. A pick replaces only that word with the sigil they typed, the
  value and a space (`setRangeText`), so the text around it stays.

  With `browse`, for a field that always holds a value, such as a time, it
  opens on every option, scrolled to the one the field holds or the last one
  before it, and filters once they type. Tab leaves without picking a slot.
  Enter picks a slot after they move to it with the arrow keys, Home or End.

  The .Combobox hook filters with no layout read, so a keystroke never
  measures the page (ontic.web.threads.req.typing_off_layout). It marks
  the active option aria-selected, which lights `current_bar(:row)`, and
  points the field's aria-activedescendant at it. ArrowDown and ArrowUp
  move through the options and wrap, Home and End go to the ends, and
  Tab or Enter picks; Enter with nothing matching, or Shift Enter, is the
  field's own. A tap picks without taking focus from the field. The
  .Overlay hook, the one `sheet/1` and `menu/1` run, closes it on Escape
  in the field or a pointer down outside it and the field, sets
  aria-expanded on the field, and caps the list on open at the room beside
  the field or the layout-combobox token, whichever is less. A button with
  aria-controls on the list reads aria-expanded too while it is open.
  """
  attr :id, :string, required: true
  attr :label, :string, required: true, doc: "names the list"
  attr :for, :string, required: true, doc: "a selector for the field it serves"
  attr :anchor, :string, default: nil, doc: "the field group the popup must clear"
  attr :prefix, :string, default: nil, doc: "opens while the field's text starts with it"
  attr :anywhere, :boolean, default: false, doc: "also opens on a sigil word mid-sentence"
  attr :sigils, :string, default: nil, doc: "the sigils a word may start with; default prefix"
  attr :options, :list, default: nil, doc: "options rendered with the page"
  attr :event, :string, default: nil, doc: "a push_event that replaces the options"
  attr :empty, :string, default: "Nothing matches."
  attr :loading, :string, default: "Loading"
  attr :up, :boolean, default: false

  attr :browse, :boolean,
    default: false,
    doc: "opens on every option at the field's value, for a field that always holds one"

  attr :class, :any, default: "relative", doc: "places the list's anchor box; it must position"

  def combobox(assigns) do
    assigns =
      assign(
        assigns,
        :encoded,
        assigns.options && Phoenix.json_library().encode!(assigns.options)
      )

    ~H"""
    <div
      id={@id}
      phx-hook=".Overlay"
      data-kind="combobox"
      data-state="closed"
      data-trigger={@for}
      data-anchor={@anchor}
      data-up={@up}
      data-sigils={@sigils}
      class={@class}
    >
      <div
        id={@id <> "-pop"}
        phx-hook=".Combobox"
        phx-update="ignore"
        data-for={@for}
        data-prefix={@prefix}
        data-anywhere={@anywhere}
        data-browse={@browse}
        data-event={@event}
        data-options={@encoded}
        class={[
          "o-menu absolute inset-x-0 layer-menu animate-pop-in rounded-xl border border-edge bg-raised p-1.5 shadow-pop",
          @anchor && "pointer-events-auto flex flex-col overflow-y-auto",
          if(@up, do: "bottom-full mb-1.5", else: "top-full mt-1.5")
        ]}
      >
        <ul
          id={@id <> "-list"}
          role="listbox"
          aria-label={@label}
          class="max-h-combobox min-h-0 shrink overflow-y-auto overscroll-contain empty:hidden"
        >
        </ul>
        <p
          id={@id <> "-empty"}
          data-combobox-empty
          role="status"
          hidden
          class="px-2.5 py-2 text-meta text-graphite"
        >
          {@empty}
        </p>
        <p
          id={@id <> "-loading"}
          data-combobox-loading
          role="status"
          hidden
          class="flex items-center gap-2 px-2.5 py-2 text-meta text-graphite"
        >
          <OnticWeb.Components.Controls.spinner size="sm" /> {@loading}
        </p>
        <template data-option>
          <li
            role="option"
            aria-selected="false"
            class={[
              "flex min-h-(--o-hit) cursor-pointer flex-col justify-center gap-0.5 rounded-md px-2.5 py-1.5 text-left outline-none transition-colors duration-(--o-dur-fast) hover:bg-hover desk:min-h-(--o-control)",
              OnticWeb.Components.Controls.current_bar(:row)
            ]}
          >
            <span class="flex min-w-0 items-baseline gap-2">
              <span
                data-label
                class={[
                  "shrink-0 text-body-sm font-semibold text-ink",
                  if(@browse, do: "tabular-nums", else: "font-mono")
                ]}
              >
              </span>
              <span data-hint class="min-w-0 truncate font-mono text-meta text-graphite"></span>
              <span data-tag class="ml-auto shrink-0 text-caption text-graphite"></span>
            </span>
            <span data-description class="truncate text-meta text-ink-2"></span>
          </li>
        </template>
        <template data-group>
          <li role="presentation" class="px-2.5 pt-1.5 pb-1 text-meta font-semibold text-graphite">
          </li>
        </template>
      </div>
    </div>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".Combobox">
      // The list of Surfaces.combobox/1. Its options come from data-options
      // or the push_event data-event names (skipped when the hash repeats).
      // It filters as the field changes and draws rows from the templates
      // with no layout read, so typing never measures the page
      // (ontic.web.threads.req.typing_off_layout). It opens and closes by
      // flipping data-state on the .Overlay element around it, which owns
      // Escape and the outside tap. Its keys run on document in the capture
      // phase, ahead of the field's own (the composer's Enter sends), and
      // only while it is open.
      export default {
        mounted() {
          this.root = this.el.parentElement
          this.list = this.el.querySelector("[role=listbox]")
          this.empty = this.el.querySelector("[data-combobox-empty]")
          this.loading = this.el.querySelector("[data-combobox-loading]")
          this.row = this.el.querySelector("template[data-option]")
          this.head = this.el.querySelector("template[data-group]")
          this.prefix = this.el.dataset.prefix || ""
          this.anywhere = this.el.dataset.anywhere !== undefined
          this.mid = false
          this.browse = this.el.dataset.browse !== undefined
          this.navigated = false
          this.composing = false
          this.options = this.el.dataset.options ? JSON.parse(this.el.dataset.options) : null
          this.hash = null
          if (this.el.dataset.event) {
            this.handleEvent(this.el.dataset.event, ({hash, options}) => {
              if (hash && hash === this.hash) return
              this.hash = hash
              this.options = options || []
              if (this.open()) this.draw(this.query() ?? "")
            })
          }
          this.input = document.querySelector(this.el.dataset.for)
          if (!this.input) return
          if (this.input.tagName === "INPUT") this.input.setAttribute("role", "combobox")
          this.input.setAttribute("aria-controls", this.list.id)
          this.input.setAttribute("aria-autocomplete", "list")
          this.input.setAttribute("aria-expanded", "false")
          this.picking = false
          this.onInput = () => this.changed()
          this.onFocus = () => { if (!this.prefix && !this.picking) this.openList() }
          this.onClick = () => { if (!this.prefix && !this.open()) this.openList() }
          this.onKey = e => this.key(e)
          this.onCompose = e => { this.composing = e.type === "compositionstart" }
          this.input.addEventListener("compositionstart", this.onCompose)
          this.input.addEventListener("compositionend", this.onCompose)
          this.input.addEventListener("input", this.onInput)
          this.input.addEventListener("focus", this.onFocus)
          this.input.addEventListener("click", this.onClick)
          document.addEventListener("keydown", this.onKey, true)
          this.root.addEventListener("combobox:open", () => this.force())
          this.root.addEventListener("combobox:close", () => this.hide())
          // A tap picks and leaves focus in the field.
          this.list.addEventListener("pointerdown", e => e.preventDefault())
          this.list.addEventListener("click", e => {
            const option = e.target.closest("[role=option]")
            if (option) this.pick(option)
          })
          this.watch = new MutationObserver(() => {
            this.light()
            if (!this.open()) this.closed()
          })
          this.watch.observe(this.root, {attributes: true, attributeFilter: ["data-state"]})
        },
        destroyed() {
          this.watch?.disconnect()
          this.input?.removeEventListener("input", this.onInput)
          this.input?.removeEventListener("compositionstart", this.onCompose)
          this.input?.removeEventListener("compositionend", this.onCompose)
          this.input?.removeEventListener("focus", this.onFocus)
          this.input?.removeEventListener("click", this.onClick)
          document.removeEventListener("keydown", this.onKey, true)
        },
        open() { return this.root.dataset.state === "open" },
        // A button that opens the list (aria-controls, the phone's / button)
        // reads aria-expanded while it is open, so it lights ink.
        light() {
          const open = String(this.open())
          document.querySelectorAll(`button[aria-controls="${this.list.id}"]`)
            .forEach(b => this.js().setAttribute(b, "aria-expanded", open))
        },
        show() { if (!this.open()) this.js().setAttribute(this.root, "data-state", "open") },
        hide() { if (this.open()) this.js().setAttribute(this.root, "data-state", "closed") },
        closed() {
          this.forced = false
          this.navigated = false
          this.input.removeAttribute("aria-activedescendant")
        },
        // The word being typed: with a prefix, what follows it while no
        // space has come; without one, the whole text. Null when closed.
        query() {
          const text = this.input.value
          if (!this.prefix) return text.trim()
          if (this.anywhere) {
            const token = this.token()
            this.mid = !!token && !token.lead
            return token ? token.word : null
          }
          if (!text.startsWith(this.prefix)) return null
          const word = text.slice(this.prefix.length)
          return /\s/.test(word) ? null : word
        },
        // The sigils sit on the patched root, not the ignored list, so a
        // harness switch on the same socket changes them.
        sigils() { return this.root.dataset.sigils || this.prefix },
        // The sigil word that ends at the caret: at the start of the field,
        // or after a space or line break, never inside code or mid-IME.
        token() {
          if (this.composing) return null
          const caret = this.input.selectionStart ?? this.input.value.length
          const before = this.input.value.slice(0, caret)
          const m = before.match(/(^|\s)([\/$@])([\p{L}_][\p{L}\p{N}_:-]*)?$/u)
          if (!m || !this.sigils().includes(m[2]) || this.inCode(before)) return null
          const start = m.index + m[1].length
          const lead = before.slice(0, start).trim() === ""
          const word = m[3] || ""
          if (!lead && !word) return null
          return {start, caret, sigil: m[2], word, lead}
        },
        // Whether the caret sits in an open fence or an inline code span.
        inCode(before) {
          const fences = before.match(/^ {0,3}(```|~~~)/gm) || []
          if (fences.length % 2 === 1) return true
          const prose = before.replace(/^ {0,3}(```|~~~)[\s\S]*?^ {0,3}\1/gm, "")
          return (prose.match(/`/g) || []).length % 2 === 1
        },
        // Mid-sentence it shows only words that match, never an empty list.
        quiet(query) { return this.mid && (this.options === null || !this.matches(query).length) },
        openList() {
          const query = this.query()
          if (query === null || this.quiet(query)) return
          this.forced = false
          this.draw(this.browse ? "" : query)
          this.show()
          if (this.browse) this.at(query)
        },
        // Browsing starts at the option the field holds, lit, or at the last
        // one before its value, with none lit, so Enter never swaps it.
        at(value) {
          const options = [...this.list.querySelectorAll("[role=option]")]
          options.forEach(o => o.setAttribute("aria-selected", "false"))
          this.input.removeAttribute("aria-activedescendant")
          const held = options.find(o => o.dataset.value === value)
          if (held) this.activate(held, false)
          const near = held || options.filter(o => o.dataset.value <= value).pop()
          // The list shows on the next frame, once .Overlay has capped it.
          if (near) requestAnimationFrame(() => {
            this.list.scrollTop += near.getBoundingClientRect().top - this.list.getBoundingClientRect().top
          })
        },
        changed() {
          const query = this.query()
          if (query === null || this.quiet(query)) { this.forced = false; return this.hide() }
          this.forced = false
          this.draw(query)
          this.show()
        },
        // A button opens it: an empty field gets the prefix, other text
        // lists everything.
        force() {
          this.input.focus({preventScroll: true})
          if (this.prefix && this.input.value === "") {
            this.input.value = this.prefix
            this.input.dispatchEvent(new Event("input", {bubbles: true}))
            return
          }
          const query = this.query()
          this.forced = query === null
          if (this.forced) this.mid = false
          this.draw(query ?? "")
          this.show()
        },
        matches(query) {
          const q = query.toLowerCase()
          const options = this.mid ? this.options.filter(o => o.anywhere) : this.options
          if (!q) return options
          const rank = o => {
            const name = String(o.value).toLowerCase()
            const keys = (o.keys || []).map(k => String(k).toLowerCase())
            if (name.startsWith(q)) return 0
            if (keys.some(k => k.startsWith(q))) return 1
            if (name.includes(q) || keys.some(k => k.includes(q))) return 2
            if ((o.description || "").toLowerCase().includes(q)) return 3
            return 4
          }
          return options
            .map((o, i) => [rank(o), i, o])
            .filter(([r]) => r < 4)
            .sort((a, b) => a[0] - b[0] || a[1] - b[1])
            .map(([, , o]) => o)
        },
        draw(query) {
          this.navigated = false
          this.input.removeAttribute("aria-activedescendant")
          if (this.options === null) {
            this.list.replaceChildren()
            this.empty.hidden = true
            this.loading.hidden = false
            return
          }
          this.loading.hidden = true
          const found = this.matches(query)
          const rows = []
          let group
          found.forEach((o, i) => {
            if (!query && o.group && o.group !== group) {
              const head = this.head.content.firstElementChild.cloneNode(true)
              head.textContent = o.group
              rows.push(head)
            }
            group = o.group
            const row = this.row.content.firstElementChild.cloneNode(true)
            row.id = this.el.id + "-" + i
            row.dataset.value = o.value
            row.querySelector("[data-label]").textContent = o.label ?? o.value
            for (const field of ["hint", "tag", "description"]) {
              const slot = row.querySelector("[data-" + field + "]")
              if (o[field]) slot.textContent = o[field]
              else slot.remove()
            }
            rows.push(row)
          })
          this.list.replaceChildren(...rows)
          this.empty.hidden = found.length > 0
          const first = this.list.querySelector("[role=option]")
          if (first && !this.browse) this.activate(first, false)
        },
        activate(option, scroll = true) {
          this.list.querySelector("[aria-selected=true]")?.setAttribute("aria-selected", "false")
          option.setAttribute("aria-selected", "true")
          this.input.setAttribute("aria-activedescendant", option.id)
          if (scroll) option.scrollIntoView({block: "nearest"})
        },
        key(e) {
          if (e.target !== this.input || !this.open() || e.isComposing || e.keyCode === 229) return
          const options = [...this.list.querySelectorAll("[role=option]")]
          const at = options.findIndex(o => o.getAttribute("aria-selected") === "true")
          const go = i => {
            e.preventDefault()
            e.stopImmediatePropagation()
            if (options.length) {
              this.navigated = true
              this.activate(options[(i + options.length) % options.length])
            }
          }
          switch (e.key) {
            case "ArrowDown": return go(at + 1)
            case "ArrowUp": return go(at < 0 ? -1 : at - 1)
            case "Home": return go(0)
            case "End": return go(-1)
            case "Tab":
              if (this.browse) return this.hide()
            case "Enter":
              if (e.shiftKey || e.metaKey || e.ctrlKey || e.altKey || at < 0 || (this.browse && !this.navigated)) return
              e.preventDefault()
              e.stopImmediatePropagation()
              this.pick(options[at])
          }
        },
        pick(option) {
          const value = option.dataset.value
          const token = this.anywhere && !this.forced ? this.token() : null
          if (token) return this.place(value, token)
          let text = value
          let caret = value.length
          if (this.prefix) {
            const now = this.input.value
            const word = this.forced ? "" : (now.slice(this.prefix.length).match(/^\S*/) || [""])[0]
            const rest = this.forced ? now : now.slice(this.prefix.length + word.length)
            const head = this.prefix + value
            text = head + (/^\s/.test(rest) ? rest : " " + rest)
            caret = head.length + 1
          }
          this.picking = true
          this.forced = false
          this.input.value = text
          this.input.setSelectionRange?.(caret, caret)
          this.input.focus({preventScroll: true})
          this.input.dispatchEvent(new Event("input", {bubbles: true}))
          this.hide()
          this.picking = false
          this.root.dispatchEvent(new CustomEvent("combobox:pick", {bubbles: true, detail: {value}}))
        },
        // Replaces only the word at the caret, keeping the sigil they typed
        // and the text around it.
        place(value, {start, caret, sigil}) {
          const after = this.input.value.slice(caret)
          const end = caret + (after.match(/^\S*/) || [""])[0].length
          const spaced = /^\s/.test(this.input.value.slice(end))
          this.picking = true
          this.input.focus({preventScroll: true})
          this.input.setRangeText(sigil + value + (spaced ? "" : " "), start, end, "end")
          if (spaced) this.input.setSelectionRange(this.input.selectionEnd + 1, this.input.selectionEnd + 1)
          this.input.dispatchEvent(new Event("input", {bubbles: true}))
          this.hide()
          this.picking = false
          this.root.dispatchEvent(new CustomEvent("combobox:pick", {bubbles: true, detail: {value}}))
        },
      }
    </script>
    """
  end

  ## Refusals

  @doc """
  A refused change, inside the card whose control was refused: the shield,
  then what the rule refused and the way out (`#<id>-text`). It is role
  alert, on well with ink words, never a red wash: a rule's refusal is not
  a failure, so it carries no Diagnose.
  """
  attr :id, :string, required: true
  attr :class, :any, default: nil
  slot :inner_block, required: true

  def refusal(assigns) do
    ~H"""
    <div
      id={@id}
      role="alert"
      class={[
        "flex items-start gap-2.5 rounded-lg bg-well px-3.5 py-2.5 text-body-sm text-ink",
        @class
      ]}
    >
      <.icon name="hero-shield-exclamation-mini" class="mt-0.5 size-4.5 shrink-0 text-stuck-ink" />
      <p id={@id <> "-text"} class="min-w-0 flex-1 wrap-break-word">{render_slot(@inner_block)}</p>
    </div>
    """
  end

  ## Objects

  # How strongly a button speaks; the card keeps its strongest one.
  @intent_rank %{irreversible: 4, primary: 3, recovery: 2, secondary: 1, reversible: 1}

  @doc """
  An object they act on, as Home draws it (docs/design/STYLE.md, Component
  catalog). One head holds its `mark`, its `title` (a toggle when the
  object folds) and its `lamp`; an optional `body` follows under a
  hairline, then any `field` the actions need, such as a short name.

  Each `actions` entry is one small button: its attrs go to
  `<.button size="sm">` and its inner block is the label. A card shows at
  most one button that is not tertiary, so no button is louder than the
  title it acts on: it keeps the strongest intent (irreversible, then
  primary, recovery and bordered, the first of equals) and draws the rest
  tertiary. A `safe` button, the Deny beside an irreversible call, keeps
  its look, since it pairs with that call, and so do `alike` ones, the options
  of a decision that the agent leaves open.

  With no body and no field the card is one row: the actions end the
  head, and take a row of their own when the title would get less than
  320 px beside them, or when its lamp is wide (`wide_lamp`). The lamp drops below the title when the title would
  get less than 240 px beside it. On the phone the actions always take their
  own row and share its width. A one-row card has nothing to disclose, so a fold
  toggle in its title draws no chevron.
  """
  attr :id, :string, required: true

  attr :raised, :boolean,
    default: false,
    doc: "it waits on their call: a stronger edge and a shadow"

  attr :wide_lamp, :boolean,
    default: false,
    doc: "its lamp names a machine too, so on the desk even one button takes a row of its own"

  attr :banded, :boolean,
    default: false,
    doc: "its body is never empty. One that holds a live component has to say so"

  attr :class, :any, default: nil
  attr :rest, :global
  slot :mark
  slot :title, required: true
  slot :lamp
  slot :body
  slot :field
  slot :chat, doc: "questions about it, between its body and its buttons"
  slot :note, doc: "the note that goes along with a button"

  slot :actions,
    validate_attrs: false,
    doc: "one small button each, its attrs passed to <.button>"

  def object_card(assigns) do
    banded? =
      assigns.banded or assigns.field != [] or assigns.chat != [] or filled?(assigns.body)

    assigns =
      assign(assigns,
        banded?: banded?,
        buttons: drawn_buttons(assigns.actions)
      )

    ~H"""
    <section
      id={@id}
      tabindex="-1"
      data-object-card
      data-rows={if(@banded?, do: "2", else: "1")}
      class={[
        "group/card max-w-(--o-layout-object) scroll-mt-4 overflow-hidden rounded-obj border bg-raised outline-none focus-visible:ring-2 focus-visible:ring-focus",
        if(@raised, do: "border-line-strong shadow-raise", else: "border-line"),
        @class
      ]}
      {@rest}
    >
      <div
        id={@id <> "-head"}
        class="flex flex-wrap items-start gap-2 px-4 py-2.5 desk:items-center"
      >
        <div class={[
          "flex min-w-0 grow items-start gap-2 max-desk:has-data-row-toggle:pr-8 desk:items-center",
          if(!@banded? and length(@buttons) > 1, do: "basis-full", else: "basis-80"),
          @wide_lamp && !@banded? && "desk:basis-full"
        ]}>
          <span :if={@mark != []} class="flex shrink-0 max-desk:pt-0.5">{render_slot(@mark)}</span>
          <div class="flex min-w-0 flex-1 flex-col items-start gap-1 desk:flex-row desk:flex-wrap desk:items-center desk:gap-x-2">
            <div class="w-full min-w-0 desk:grow desk:basis-60">{render_slot(@title)}</div>
            <span
              :if={@lamp != []}
              class="flex max-w-full flex-wrap items-center gap-2 desk:shrink-0 desk:flex-nowrap"
            >
              {render_slot(@lamp)}
            </span>
          </div>
        </div>
        <.card_buttons
          :if={!@banded? and @buttons != []}
          id={@id <> "-controls"}
          buttons={@buttons}
          class={[
            "ml-auto max-desk:basis-full",
            length(@buttons) > 1 && "basis-full justify-end pt-1",
            @wide_lamp && "desk:basis-full desk:pt-1"
          ]}
        />
      </div>
      <div
        :if={@banded?}
        id={@id <> "-body"}
        class="grid min-w-0 grid-cols-1 gap-3 border-t border-line px-4 py-3"
      >
        {render_slot(@body)}
        {render_slot(@chat)}
        <div
          :if={@field != [] or @note != [] or @buttons != []}
          data-card-foot
          data-own-words={@note != []}
          class="grid min-w-0 grid-cols-1 gap-3"
        >
          {render_slot(@field)}
          {render_slot(@note)}
          <.card_buttons :if={@buttons != []} id={@id <> "-controls"} buttons={@buttons} />
        </div>
      </div>
    </section>
    """
  end

  attr :id, :string, required: true
  attr :buttons, :list, required: true
  attr :class, :any, default: nil

  defp card_buttons(assigns) do
    ~H"""
    <div id={@id} class={["flex flex-wrap items-center justify-end gap-2", @class]}>
      <.button
        :for={{entry, intent, attrs} <- @buttons}
        size="sm"
        intent={intent}
        class={[
          "max-desk:max-w-full max-desk:flex-auto max-desk:py-1.5 max-desk:whitespace-normal",
          entry[:class]
        ]}
        {attrs}
      >
        {render_slot(entry)}
      </.button>
    </div>
    """
  end

  # Each action with the intent it draws: the strongest bordered or filled
  # one keeps its own, the rest go tertiary. A safe one and options that are alike keep theirs.
  defp drawn_buttons(entries) do
    keep =
      entries
      |> Enum.with_index()
      |> Enum.reject(fn {e, _i} -> e[:safe] || intent(e) == :tertiary end)
      |> Enum.max_by(fn {e, i} -> {@intent_rank[intent(e)], -i} end, fn -> nil end)
      |> then(&(&1 && elem(&1, 1)))

    for {entry, i} <- Enum.with_index(entries) do
      own = intent(entry)

      drawn =
        if entry[:safe] || entry[:alike] || own == :tertiary || i == keep,
          do: own,
          else: :tertiary

      {entry, drawn, Map.drop(entry, [:__slot__, :inner_block, :intent, :class, :alike])}
    end
  end

  defp intent(entry), do: Map.get(entry, :intent, :secondary)

  # A slot counts as filled only when it renders more than whitespace and
  # comments: whitespace between conditional children still makes a slot
  # entry, and dev's HEEx annotations are comments.
  defp filled?([]), do: false

  defp filled?(slot) do
    Phoenix.Component.__render_slot__(nil, slot, nil)
    |> Phoenix.HTML.Safe.to_iodata()
    |> IO.iodata_to_binary()
    |> String.replace(~r/<!--.*?-->/s, "")
    |> String.trim() != ""
  end

  ## Reveal

  @doc """
  The one Reveal hook. It brings an element into the band between the
  sticky top (every visible `[data-band=top]`: the shell's top stack, a
  page's bar, a thread's header) and the dock (every visible `[data-band=bottom]`: the
  composer's dock, the tab bar), clear of what hangs under the top (`[data-reveal-clear]`),
  top first when it is taller than the band
  and not at all when it already sits inside, honoring the element's
  scroll-margin-top. A thread's turn always goes to the top, so its answer shows.
  What is farther than two screens away stands there at once, with no glide through all that
  lies between. Once the scroll arrives it measures again and sets the place right, unless they
  scrolled themselves. It focuses the element without scrolling and flashes
  its ring once the scroll arrives (.o-reveal in app.css). Before it
  scrolls it sends `ontic:reveal` on window, so a thread's ThreadScroll
  stops holding the newest entry in view.

  `target` reveals that element when the hook mounts and again whenever
  `key` changes; `on` names a pushed event whose `id` names the element
  to reveal and whose optional `ring` names a selector inside it to focus
  and ring instead, such as their prompt's bubble in a full-width thread row.
  Its optional `row` names the element whose section to reveal when no
  element has that id. With `top` it goes to the top also when it already sits inside, for rows
  that took the place of others.
  """
  attr :id, :string, required: true

  attr :target, :string,
    default: nil,
    doc: "the id of the element to reveal on mount, carried as data-reveal"

  attr :key, :any, default: nil, doc: "a new value reveals target again"
  attr :on, :string, default: nil, doc: "a pushed event whose id names what to reveal"

  def reveal(assigns) do
    ~H"""
    <span
      id={@id}
      phx-hook=".Reveal"
      data-reveal={@target}
      data-key={@key}
      data-on={@on}
      hidden
    >
    </span>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".Reveal">
      const GAP = 12
      const shown = el => { const r = el.getBoundingClientRect(); return r.width > 0 && r.height > 0 }
      const scrolls = el => /(auto|scroll)/.test(getComputedStyle(el).overflowY) && el.scrollHeight > el.clientHeight
      export default {
        mounted() {
          this.key = this.el.dataset.key
          if (this.el.dataset.on) this.handleEvent(this.el.dataset.on, ({id, ring, row, top}) => this.later(id, ring, row, top))
          if (this.el.dataset.reveal) this.later(this.el.dataset.reveal)
        },
        updated() {
          if (!this.el.dataset.reveal || this.el.dataset.key === this.key) return
          this.key = this.el.dataset.key
          this.later(this.el.dataset.reveal)
        },
        destroyed() {
          this.gone = true
          this.done && this.done()
        },
        // Two frames, so layout and the browser's scroll anchoring settle
        // before the target is measured; an anchoring step would cancel a
        // smooth scroll already under way.
        later(id, ring, row, top) {
          const find = () => document.getElementById(id) || document.getElementById(row)?.querySelector("section")
          requestAnimationFrame(() => requestAnimationFrame(() => {
            if (this.gone) return
            const target = find()
            const fold = target?.closest("details:not([open])")
            if (fold) fold.open = true
            this.reveal(target, ring, top)
          }))
        },
        scroller(target) {
          for (let p = target.parentElement; p && p !== document.body; p = p.parentElement) if (scrolls(p)) return p
          return document.getElementById("main") || document.scrollingElement
        },
        band(target, scroller) {
          const tops = [...document.querySelectorAll("[data-band=top], [data-reveal-clear]")].filter(shown).map(e => e.getBoundingClientRect().bottom)
          const bottoms = [...document.querySelectorAll("[data-band=bottom]")].filter(shown).map(e => e.getBoundingClientRect().top)
          const margin = parseFloat(getComputedStyle(target).scrollMarginTop) || 0
          const base = scroller === document.scrollingElement ? 0 : scroller.getBoundingClientRect().top
          return {top: Math.max(base + margin, ...tops), bottom: Math.min(window.innerHeight, ...bottoms)}
        },
        reveal(target, selector, top) {
          if (!target) return
          // A reveal still scrolling gives way to this one: its listeners go
          // and it flashes nothing.
          this.done && this.done()
          const scope = target.closest("[data-reveal-scope]")
          const scroller = scope || this.scroller(target)
          // A turn goes to the top, so what followed its prompt shows too.
          const first = ["thread-turn-reveal", "rail-reveal"].includes(this.el.id)
          // Nor does the switch that a turn began with stay hidden above it.
          const over = target.previousElementSibling
          const lead = first && over?.dataset.row === "switch-divider" ? over : target
          const away = () => {
            const band = scope ? scope.getBoundingClientRect() : this.band(target, scroller)
            const {bottom, height} = target.getBoundingClientRect()
            const box = {top: lead.getBoundingClientRect().top, bottom, height}
            if (!top && box.top >= band.top && box.bottom <= band.bottom) return 0
            return first || box.height > band.bottom - band.top - 2 * GAP || box.top < band.top
              ? box.top - band.top - GAP
              : box.bottom - band.bottom + GAP
          }
          const delta = away()
          if (this.el.id === "thread-find-reveal") selector = "[data-bubble], .md-prose, [data-sent-body], [data-system-body]"
          const ring = (selector && target.querySelector(selector)) || target
          // An input can keep focus by naming this Reveal in data-preserve-focus.
          if (document.activeElement?.dataset.preserveFocus !== this.el.id) {
            if (!ring.hasAttribute("tabindex")) this.js().setAttribute(ring, "tabindex", "-1")
            ring.focus({preventScroll: true})
          }
          if (Math.abs(delta) < 1) return this.flash(ring)
          // A scroller that keeps a thread at its newest entry lets go first.
          if (!scope) window.dispatchEvent(new CustomEvent("ontic:reveal"))
          // A long smooth scroll can run past a second, so the scroll has
          // arrived at scrollend or once 150 ms pass with no scroll event.
          const still = window.matchMedia("(prefers-reduced-motion: reduce)").matches
          // Each reveal ends through its own done, never a later one's.
          let settle = setTimeout(() => arrive(), 300)
          const onScroll = () => { clearTimeout(settle); settle = setTimeout(() => arrive(), 150) }
          // Rows get their real height only as they come near, so a long scroll can
          // miss. It is set right on arrival, unless they scroll themselves by then.
          let theirs = false
          const take = () => { theirs = true }
          const inputs = ["wheel", "touchstart", "pointerdown", "keydown"]
          for (const input of inputs) window.addEventListener(input, take, {passive: true, capture: true})
          const done = () => {
            clearTimeout(settle)
            for (const input of inputs) window.removeEventListener(input, take, {capture: true})
            scroller.removeEventListener("scroll", onScroll)
            scroller.removeEventListener("scrollend", arrive)
            if (this.done === done) this.done = null
          }
          const arrive = () => {
            done()
            const left = theirs || !target.isConnected ? 0 : away()
            if (Math.abs(left) >= 1) scroller.scrollBy({top: left, behavior: "instant"})
            this.flash(ring)
          }
          this.done = done
          scroller.addEventListener("scroll", onScroll, {passive: true})
          scroller.addEventListener("scrollend", arrive)
          // A long way is no glide: every turn between would fly past, and the browser may
          // not paint them in time and show none.
          const far = Math.abs(delta) > 2 * window.innerHeight
          scroller.scrollBy({top: delta, behavior: still || far ? "instant" : "smooth"})
        },
        flash(target) {
          // Find marks the words themselves, so a ring around them says it twice.
          if (this.el.id === "thread-find-reveal" && window.CSS?.highlights?.get("thread-find")?.size) return
          this.js().removeClass(target, "o-reveal")
          void target.offsetWidth
          this.js().addClass(target, "o-reveal")
          target.addEventListener("animationend", () => this.js().removeClass(target, "o-reveal"), {once: true})
        }
      }
    </script>
    """
  end

  @doc """
  The annotator (ontic.web.shell.req.page_annotator,
  ontic.web.threads.req.widget_annotator): a wide drawer that draws on a
  picture of a page of Ontic's, or of a widget when `snap.widget?`.
  `OnticWeb.PageSnap` renders it on every page while it is open, in a dialog
  the browser holds in its top layer, so it covers whatever was open.

  Pen, Circle, Box and Arrow draw in the chosen color over a contrasting
  halo. Strokes keep the image's own pixels. Undo reverses the last edit
  and Clear takes them all. For a page the toolbar adds Viewport and Full page
  and a button that picks a part. A Viewport picture fits its stage whole while
  a full page scrolls. `about` names the picked part above the comment, `find`
  and `destination` hold where it goes. Send sends it there at once, and Add to
  message, where there is a composer, puts it on one. With `snap.quote`, words
  they selected, it is a small dialog with no picture.

  The hook takes its image from `annotator:image` on #annotator-body,
  `{src, boxes}` with each box in image pixels, shows `annotator:wait` and
  `annotator:failed`, and sends `annotator:area`, `annotator:part`,
  `annotator:drawing` after each change and `annotator:attach` with the PNG
  and the comment.
  """
  attr :snap, :map, required: true, doc: "%{part, title, widget?}, with width and theme"
  attr :close, :any, required: true
  attr :send_off, :boolean, default: false, doc: "no thread is picked yet"
  attr :composer, :boolean, default: true, doc: "it can go on a message first"
  slot :about
  slot :find, doc: "over the buttons: how they find another thread"
  slot :destination

  def annotator(assigns) do
    assigns =
      assign(assigns,
        page: !assigns.snap.widget?,
        words: assigns.snap[:quote] != nil,
        what: if(assigns.snap.widget?, do: "widget", else: "page")
      )

    ~H"""
    <dialog
      id="annotator-layer"
      phx-hook="TopLayer"
      phx-mounted={JS.ignore_attributes("open")}
      aria-labelledby="annotator-title"
      class="fixed inset-0 m-0 h-dvh max-h-none w-full max-w-none overflow-hidden bg-transparent p-0 text-ink backdrop:bg-transparent"
    >
      <.sheet
        id="annotator"
        data-keys-dialog
        close={@close}
        desk={if(@words, do: :dialog, else: :drawer)}
        detents={if(@words, do: [], else: [:large])}
        pad={false}
        class={!@words && "o-wide-drawer"}
        width={if(@words, do: :panel, else: :pop)}
        focus={@words && "#annotator-comment"}
        aria-labelledby="annotator-title"
      >
        <div
          id="annotator-body"
          phx-hook="Annotator"
          data-part={@snap.part}
          data-title={@snap.title}
          data-width={@snap[:width]}
          data-theme={@snap[:theme]}
          data-about={@about != []}
          data-send-off={@send_off}
          class="flex min-h-0 flex-1 flex-col"
        >
          <div
            id="annotator-bar"
            data-less
            hidden={@words}
            phx-update="ignore"
            class="group/bar flex shrink-0 flex-wrap items-center gap-x-2 gap-y-1 border-b border-line px-4 py-2 max-desk:justify-center max-desk:gap-x-1 max-desk:px-1"
          >
            <h2
              id="annotator-title"
              class={[
                "min-w-0 flex-1 basis-40 truncate text-body-sm font-semibold text-ink",
                @page && "max-desk:sr-only"
              ]}
            >
              {@snap.title}
            </h2>
            <.segmented
              :if={@page}
              id="annotator-area"
              label="How much of the page"
              size="sm"
              class="max-desk:order-4 max-desk:group-data-less/bar:hidden"
              lit_by={:aria}
              value="viewport"
              options={[
                %{
                  value: "viewport",
                  tooltip: "Viewport",
                  label: area_label("Viewport", "hero-device-phone-mobile-mini")
                },
                %{
                  value: "full",
                  tooltip: "Full page",
                  label: area_label("Full page", "hero-document-text-mini")
                }
              ]}
            />
            <.segmented
              id="annotator-tool"
              label="Drawing tool"
              size="sm"
              lit_by={:aria}
              value="pen"
              options={[
                %{
                  value: "pen",
                  tooltip: "Pen",
                  label: tool_label("M4 16 16 4a2.83 2.83 0 0 1 4 4L8 20l-5 1z M14 6l4 4")
                },
                %{
                  value: "circle",
                  tooltip: "Circle",
                  label: tool_label("M21 12a9 9 0 1 1-18 0 9 9 0 1 1 18 0Z")
                },
                %{value: "box", tooltip: "Box", label: tool_label("M3 5h18v14H3z")},
                %{value: "arrow", tooltip: "Arrow", label: tool_label("M4 20 20 4M7 4h13v13")}
              ]}
            />
            <.segmented
              id="annotator-color"
              label="Stroke color"
              size="sm"
              class="max-desk:order-3 max-desk:group-data-less/bar:hidden"
              lit_by={:aria}
              value="annotate"
              options={
                for {token, name} <- [
                      {"annotate", "Pink"},
                      {"switch-on", "Blue"},
                      {"live-ink", "Green"},
                      {"ink", "Ink"},
                      {"canvas", "Canvas"}
                    ],
                    do: %{value: token, tooltip: name, label: swatch(token)}
              }
            />
            <div class="flex items-center max-desk:order-2">
              <.icon_button
                id="annotator-undo"
                icon="hero-arrow-uturn-left"
                label="Undo"
                title="Undo"
                size="sm"
                disabled
                data-annotate="undo"
              />
              <.icon_button
                id="annotator-clear"
                icon="hero-trash"
                label="Clear all"
                title="Clear all"
                size="sm"
                data-annotate="clear"
              />
              <.icon_button
                id="annotator-camera"
                icon="hero-camera"
                label="Capture annotator"
                title="Capture annotator"
                size="sm"
                hidden
                data-annotate="camera"
              />
              <.icon_button
                :if={@page}
                id="annotator-part"
                icon="hero-cursor-arrow-rays"
                label="Comment on a part"
                title="Comment on a part"
                size="sm"
                data-annotate="part"
              />
              <.icon_button
                id="annotator-more"
                icon="hero-swatch"
                label="Color and picture"
                title="Color and picture"
                size="sm"
                class="desk:hidden"
                aria-expanded="false"
                data-annotate="more"
              />
            </div>
            <div
              id="annotator-import"
              class="max-desk:order-5 max-desk:group-data-less/bar:hidden"
              hidden
            >
              <.button
                id="annotator-use"
                type="button"
                size="sm"
                intent={:secondary}
                data-annotate="use"
                title="Choose a screenshot or paste an image"
                aria-label="Use screenshot"
                class="max-desk:border-0! max-desk:px-3!"
              >
                <.icon name="hero-photo" class="size-5 desk:hidden" />
                <span class="max-desk:hidden">Use screenshot</span>
              </.button>
              <.input
                bare
                type="file"
                id="annotator-file"
                name="screenshot"
                value={nil}
                accept="image/*"
                hidden
              />
            </div>
          </div>
          <div
            id="annotator-stage"
            phx-update="ignore"
            hidden={@words}
            data-annotate-stage
            class="min-h-0 flex-1 overflow-auto bg-well p-3 max-desk:p-2"
          >
            <div data-annotate-wait class="grid h-full min-h-40 place-items-center">
              <span class="flex items-center gap-2 text-meta text-ink-2">
                <.spinner size="sm" /> Taking a snapshot of the {@what}
              </span>
            </div>
            <div data-annotate-failed hidden class="rounded-obj bg-raised p-3">
              <.failure id="annotator-failure" failure={annotator_failure(@page)}>
                Could not take a picture of this {@what}. Add your own, or send your words without one.
                <:retry>
                  <.button
                    id="annotator-retry"
                    type="button"
                    intent={:tertiary}
                    size="sm"
                    data-annotate="retry"
                  >
                    Retry
                  </.button>
                </:retry>
              </.failure>
              <.button
                type="button"
                size="sm"
                id="annotator-add"
                data-annotate="use"
                class="mt-3 max-desk:w-full"
              >
                <.icon name="hero-photo" class="size-5" /> Add a screenshot
              </.button>
            </div>
            <p
              data-annotate-hint
              hidden
              class="pb-1.5 text-center text-caption text-graphite desk:hidden!"
            >
              One finger draws, two scroll.
            </p>
            <canvas
              id="annotator-canvas"
              tabindex="-1"
              data-annotate-canvas
              hidden
              aria-label="Snapshot to draw on"
              class="mx-auto block h-auto max-w-full desk:data-fit:max-h-full cursor-crosshair touch-none rounded-obj border border-edge bg-canvas"
            >
            </canvas>
          </div>
          <%!-- On the phone the keyboard can leave less than this needs. Then it scrolls under
               where it goes and Send. --%>
          <div
            id="annotator-foot"
            class="grid shrink-0 gap-3 border-t border-line px-4 pt-3 max-desk:shrink max-desk:gap-2 max-desk:overflow-y-auto max-desk:overscroll-contain max-desk:pt-2 desk:pb-3"
          >
            <div id="annotator-import-error" phx-update="ignore" hidden role="alert">
              <.failure id="annotator-import-failure" failure={annotator_failure(@page)}>
                Could not read this image. Try a PNG or JPEG.
              </.failure>
            </div>
            <div id="annotator-camera-error" phx-update="ignore" hidden role="alert">
              <.failure id="annotator-camera-failure" failure={annotator_failure(@page)}>
                Could not capture the annotator. Try the camera again.
              </.failure>
            </div>
            {render_slot(@about)}
            <div id="annotator-earlier" phx-update="ignore" hidden>
              <.button
                id="annotator-earlier-back"
                type="button"
                intent={:tertiary}
                size="sm"
                data-annotate="earlier"
              >
                <.icon name="hero-arrow-uturn-left-mini" class="size-4 shrink-0" />
                {if(@words, do: "Bring back your last comment", else: "Bring back your last drawing")}
              </.button>
            </div>
            <div id="annotator-comment-box" phx-update="ignore">
              <.input
                type="textarea"
                id="annotator-comment"
                name="annotator-comment"
                value=""
                rows="2"
                placeholder="What should change?"
                aria-label="Your comment"
                bare
                class="block max-desk:max-h-24 max-desk:min-h-(--o-hit)"
              />
            </div>
            {render_slot(@find)}
            <div
              id="annotator-unsent"
              phx-update="ignore"
              data-annotate-unsent
              hidden
            >
              <.failure
                id="annotator-unsent-failure"
                failure={
                  %{
                    what: "Sending a page snapshot to a thread",
                    error: "The snapshot did not reach the thread.",
                    modules: ["OnticWeb.SnapController", "OnticWeb.PageSnap"]
                  }
                }
              >
                <span data-annotate-why>It did not reach the thread. Try again.</span>
              </.failure>
            </div>
            <div class="flex flex-wrap items-center justify-end gap-2 bg-raised max-desk:sticky max-desk:bottom-0 max-desk:pb-safe-sheet">
              <div
                :if={@destination != []}
                class="flex flex-wrap items-center gap-2 max-desk:grid max-desk:basis-full desk:mr-auto"
              >
                {render_slot(@destination)}
              </div>
              <.button
                id="annotator-cancel"
                type="button"
                intent={:tertiary}
                size="sm"
                data-annotate="cancel"
              >
                Cancel
              </.button>
              <.button
                :if={@composer}
                id="annotator-attach"
                type="button"
                size="sm"
                data-annotate="attach"
                disabled
              >
                Add to message
              </.button>
              <.button
                id="annotator-send"
                type="button"
                intent={:primary}
                size="sm"
                data-annotate="send"
                disabled
              >
                Send
              </.button>
            </div>
          </div>
        </div>
      </.sheet>
    </dialog>
    """
  end

  defp area_label(words, icon) do
    assigns = %{words: words, icon: icon}

    ~H"""
    <span class="max-desk:hidden">{@words}</span>
    <.icon name={@icon} class="size-4 desk:hidden" />
    """
  end

  defp swatch(token) do
    assigns = %{token: token}

    ~H"""
    <span
      aria-hidden="true"
      class="block size-4 rounded-full border border-edge"
      style={"background-color: var(--o-#{@token})"}
    >
    </span>
    """
  end

  defp tool_label(path) do
    assigns = %{path: path}

    ~H"""
    <span class="flex items-center gap-1">
      <svg
        aria-hidden="true"
        class="size-4 shrink-0"
        viewBox="0 0 24 24"
        fill="none"
        stroke="currentColor"
        stroke-width="2"
        stroke-linecap="round"
        stroke-linejoin="round"
      >
        <path d={@path} />
      </svg>
    </span>
    """
  end

  defp annotator_failure(false) do
    %{
      what: "Snap and draw on a widget",
      error: "The widget's snapshot did not come back.",
      modules: ["Ontic.Parts.Snap", "OnticWeb.ThreadLive"]
    }
  end

  defp annotator_failure(true) do
    %{
      what: "A snapshot of this page",
      error: "The page's snapshot did not come back.",
      modules: ["Ontic.Parts.Snap.Browser", "OnticWeb.SnapController"]
    }
  end
end
