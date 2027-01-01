defmodule OnticWeb.Components.SurfacesTest do
  # What holds or floats over content, as it renders: the toast and its
  # stack, the ask pill, the sheet in each placement, the menu, the refusal
  # and the Reveal hook's element. Anything fixed, sticky or absolute takes
  # an opaque fill and a named layer.
  use ExUnit.Case, async: true

  @moduletag :web_pages

  import Phoenix.Component, only: [sigil_H: 2]
  import Phoenix.LiveViewTest

  alias OnticWeb.Components.Surfaces
  alias Phoenix.LiveView.JS

  @app_css Path.expand("../../../assets/css/app.css", __DIR__)
  @alpha ~w(bg-hover bg-track bg-glass bg-turn-wash bg-turn-flash bg-live-wash bg-stuck-wash bg-safe-wash)

  defp doc(rendered), do: rendered |> rendered_to_string() |> LazyHTML.from_fragment()
  defp has?(html, selector), do: LazyHTML.query(html, selector) |> Enum.any?()

  # The JS command an attribute carries, as its ops.
  defp ops(html, selector, attribute) do
    html |> LazyHTML.query(selector) |> LazyHTML.attribute(attribute) |> hd() |> Jason.decode!()
  end

  defp classes(html, selector) do
    html
    |> LazyHTML.query(selector)
    |> LazyHTML.attribute("class")
    |> Enum.flat_map(&String.split/1)
  end

  # Every element whose own classes place it fixed, sticky or absolute,
  # with the alpha fills it carries.
  defp see_through(html) do
    for node <- LazyHTML.query(html, "[class]"),
        [class] = LazyHTML.attribute(node, "class"),
        list = String.split(class),
        Enum.any?(list, &(&1 in ~w(fixed sticky absolute))),
        alpha = Enum.filter(list, &(&1 in @alpha)),
        alpha != [],
        do: {class, alpha}
  end

  @tag spec: ["ontic.web.shell.req.toast_undo", "ontic.web.shell.req.placement"]
  test "a toast owns Undo and Dismiss at the hit size, and one with no reverse draws no Undo" do
    assigns = %{}

    undo =
      doc(~H"""
      <Surfaces.toast id="t" undo="undo" undo_value={%{change: "c-1"}} dismiss="dismiss">
        Saved.
      </Surfaces.toast>
      """)

    assert has?(undo, "#t[role=status] #t-text")
    assert has?(undo, "#t-undo[phx-click=undo][phx-value-change=c-1][data-kind=safe]")
    assert "min-h-(--o-hit)" in classes(undo, "#t-undo")
    assert has?(undo, "#t-dismiss[aria-label=Dismiss][phx-click=dismiss]")
    assert "max-desk:size-(--o-hit)" in classes(undo, "#t-dismiss")
    assert "bg-safe-ink" in classes(undo, "#t")

    next =
      doc(~H"""
      <Surfaces.toast id="n" dismiss="dismiss">
        Saved.
        <:action id="n-run" click="run">Run now</:action>
      </Surfaces.toast>
      """)

    assert has?(next, "#n-run[phx-click=run]")
    assert classes(next, "#n-run") == classes(undo, "#t-undo")
    refute has?(next, "#n-undo")

    plain =
      doc(~H"""
      <Surfaces.toast id="e" kind={:error} dismiss="dismiss">No.</Surfaces.toast>
      """)

    assert has?(plain, "#e[role=alert] .hero-exclamation-circle-mini")
    refute has?(plain, "#e-undo")
  end

  @tag spec: [
         "ontic.web.shell.req.sheets_and_menus",
         "ontic.web.threads.req.session_info_in_view"
       ]
  test "a sheet the server opens comes open on the shared hook with its close, focus and anchor" do
    assigns = %{}

    sheet =
      doc(~H"""
      <Surfaces.sheet
        id="p"
        close="cancel"
        keep="#trigger"
        focus="#go"
        anchor="#picker"
        role="alertdialog"
      >
        <button id="go">Go</button>
      </Surfaces.sheet>
      """)

    assert has?(
             sheet,
             "section#p[role=alertdialog][phx-hook$=Overlay][data-state=open][tabindex='-1']"
           )

    assert has?(
             sheet,
             "#p[data-keep='#trigger'][data-focus='#go'][data-anchor='#picker'][data-align=end]"
           )

    assert [["push", %{"event" => "cancel"}]] = ops(sheet, "#p", "data-close")
    assert has?(sheet, "#p > [data-sheet-grab].desk\\:hidden")
    refute has?(sheet, "#p[data-detents]")

    # The phone's bottom sheet, the desk's popover under its trigger, on
    # layer-sheet over a scrim the desk never shows.
    assert ~w(o-sheet layer-sheet bg-raised max-desk:fixed max-desk:bottom-0 max-desk:rounded-t-sheet desk:absolute desk:top-full desk:right-6) --
             classes(sheet, "#p") == []

    assert ~w(o-scrim fixed inset-0 layer-sheet bg-scrim desk:hidden) --
             classes(sheet, "#p-scrim") ==
             []

    assert has?(sheet, "#p-scrim[aria-hidden=true]")
    assert see_through(sheet) == []

    dialog =
      doc(~H"""
      <Surfaces.sheet id="dlg" close="close" desk={:dialog} width={:panel} detents={[:large]}>
        <p>Modal form</p>
      </Surfaces.sheet>
      """)

    assert ~w[o-sheet layer-sheet bg-raised desk:fixed desk:top-1/2 desk:left-1/2 desk:-translate-x-1/2 desk:-translate-y-1/2 desk:w-(--o-layout-panel) max-desk:h-11/12] --
             classes(dialog, "#dlg") == []

    refute "desk:hidden" in classes(dialog, "#dlg-scrim")
    assert see_through(dialog) == []
  end

  @tag spec: ["ontic.web.shell.req.sheets_and_menus", "ontic.web.shell.req.more_sheet"]
  test "a sheet the browser holds renders closed, names its trigger, and opens and closes by data-state" do
    assigns = %{}

    held =
      doc(~H"""
      <Surfaces.sheet id="m" desk={:none} trigger="#tab-more" pad={false}>
        <a href="/look">Look</a>
      </Surfaces.sheet>
      <button id="open" phx-click={Surfaces.open_sheet("m")}>More</button>
      <a id="shut" phx-click={Surfaces.close_sheet("m")}>Look</a>
      """)

    assert has?(held, "section#m[phx-hook$=Overlay][data-state=closed][data-trigger='#tab-more']")
    refute has?(held, "#m[data-close]")
    assert "desk:hidden" in classes(held, "#m") and "desk:hidden" in classes(held, "#m-scrim")

    assert [["set_attr", %{"attr" => ["data-state", "open"], "to" => "#m"}]] =
             ops(held, "#open", "phx-click")

    assert [["set_attr", %{"attr" => ["data-state", "closed"], "to" => "#m"}]] =
             ops(held, "#shut", "phx-click")
  end

  @tag spec: "ontic.web.shell.req.sheets_and_menus"
  test "a preopen stand-in shows before the reply, the server's sheet takes its place, and a push draws no scrim" do
    assigns = %{}

    held =
      doc(~H"""
      <Surfaces.sheet id="i-opening" desk={:none} preopen detents={[:medium, :large]}>
        <p>Tabs</p>
      </Surfaces.sheet>
      <Surfaces.sheet id="i" close="close_i" stand_in="i-opening" detents={[:medium, :large]}>
        <p>Inspector</p>
      </Surfaces.sheet>
      <Surfaces.sheet id="p" close="close_p" desk={:drawer} stacked>
        <p>Peek</p>
      </Surfaces.sheet>
      """)

    # The stand-in waits closed; a tap that names it as JS.push's loading
    # target shows it at 64 percent at once, and the server's sheet takes over.
    assert has?(held, "section#i-opening[data-state=closed][data-preopen]")
    assert "max-desk:h-sheet-medium" in classes(held, "#i-opening")
    assert has?(held, "section#i[data-state=open][data-stand-in=i-opening]")
    refute has?(held, "#i[data-preopen]")
    css = File.read!(@app_css)
    loading = ~S"\.o-sheet\[data-preopen\]\.phx-click-loading:not\(\[data-cancelled\]\)"
    assert css =~ ~r/#{loading} \{\s*display: revert-layer/
    assert css =~ ~r/\.o-scrim:has\(\+ #{loading}\)/

    assert css =~
             ~r/\.o-sheet\[data-handoff\],\s*\.o-scrim:has\(\+ \.o-sheet\[data-handoff\]\) \{\s*animation: none/

    # Pushed over an open sheet, it draws no scrim of its own on the phone.
    assert "max-desk:hidden" in classes(held, "#p-scrim")
    refute "max-desk:hidden" in classes(held, "#i-scrim")

    # Each phone sheet owns a history entry at the page's own address, which
    # the back gesture pops to close it (test/browser/phone/wave13_sheets.js).
    overlay = OnticWeb.HookSource.read!("lib/ontic_web/components/surfaces.ex", ".Overlay")

    assert overlay =~
             ~s<history.pushState({...(history.state || {}), onticSheet: entry}, "", location.href)>

    assert overlay =~ ~s|window.addEventListener("popstate"|
    assert overlay =~ ~s|this.el.classList.contains("phx-click-loading")|

    # A stand-in hands over only an entry history still holds, and the
    # control that opened it; one closed while it waits cancels the sheet
    # that arrives in its place.
    assert overlay =~ ~s|if (entries.includes(standIn.entry)) this.entry = standIn.entry|
    assert overlay =~ ~s|this.back = standIn.back|
    assert overlay =~ ~s|this.mark(this.el, "data-cancelled", true)|
    assert overlay =~ ~s|if (standIn?.hasAttribute("data-cancelled"))|

    # A detail pushed inside a sheet owns an entry the back gesture pops.
    assert overlay =~ ~s|this.el.querySelector("[data-sheet-step]")|
    assert overlay =~ ~s|this.el.querySelector("[data-sheet-step] [data-sheet-back]")?.click()|

    # History steps back over released entries one at a time, stays on an
    # entry no sheet holds, and steps back over one a reload lands on.
    assert overlay =~
             ~s{if (settling || moving || !released.has(history.state?.onticSheet)) return}

    assert overlay =~ ~s|if (released.has(at) && entries.length) return history.back()|
    assert overlay =~ ~s|if (at && keep < 0) return|
    assert overlay =~ ~s|if (history.state?.onticSheet) history.back()|

    # A pushed sheet opens at the detent of the sheet under it, and a
    # sheet's list of choices moves on the arrows, Home and End.
    assert has?(held, "section#p[data-stacked]")
    refute has?(held, "section#i[data-stacked]")
    assert overlay =~ ~s|this.detent = under.detent|
    assert overlay =~ ~s|const list = !this.menu() && this.el.querySelector("[data-choices]")|

    # A sheet around a picker leaves the arrows, Home and End to its text fields.
    assert overlay =~ ~s|list.closest(".o-sheet") === this.el|
  end

  @tag spec: "ontic.web.shell.req.sheets_and_menus"
  test "a menu renders closed: an ARIA trigger, a capped list that scrolls, and items whose pick closes it" do
    assigns = %{}

    menu =
      doc(~H"""
      <Surfaces.menu id="m" label="Run on" title>
        <:trigger label="Switch harness" class="border border-line-strong">Claude</:trigger>
        <:item
          value="claude:personal"
          checked={true}
          on_pick={JS.push("pick", value: %{pair: "claude:personal"})}
        >
          Claude
        </:item>
        <:item value="codex:team" checked={false} on_pick="pick" heading="Other harnesses">
          Codex
        </:item>
        <:note>Switching ends the live session.</:note>
      </Surfaces.menu>
      """)

    assert has?(
             menu,
             "div#m[phx-hook$=Overlay][data-kind=menu][data-state=closed][data-trigger='#m-button']"
           )

    assert has?(
             menu,
             "button#m-button[aria-haspopup=menu][aria-expanded=false][aria-controls=m-menu][aria-label='Switch harness']"
           )

    # A menu of one page only toggles; one with pages turns back to its first.
    assert [
             ["toggle_attr", %{"attr" => ["data-state", "open", "closed"], "to" => "#m"}]
           ] = ops(menu, "#m-button", "phx-click")

    assert LazyHTML.text(LazyHTML.query(menu, "#m-menu[role=menu][aria-label='Run on'] > p")) =~
             "Run on"

    assert ~w(o-menu absolute layer-menu max-h-menu overflow-y-auto overscroll-contain bg-raised) --
             classes(menu, "#m-menu") == []

    assert has?(
             menu,
             "#m-menu [role=menuitemradio][aria-checked=true][data-value='claude:personal']"
           )

    # An unchecked item keeps the check's room, so the labels line up.
    refute has?(menu, "[data-value='codex:team'] .hero-check-mini")
    assert "pr-9" in classes(menu, "[data-value='codex:team'][aria-checked=false]")

    assert [
             ["push", %{"event" => "pick"}],
             ["set_attr", %{"attr" => ["data-state", "closed"], "to" => "#m"}]
           ] = ops(menu, "[data-value='codex:team']", "phx-click")

    assert LazyHTML.text(LazyHTML.query(menu, "#m-menu p:last-child")) =~
             "Switching ends the live session."

    # The list's edge stands apart from a raised sheet it opens in, and a
    # hairline sets off a group's heading and the note from the items.
    assert ~w(border-edge) -- classes(menu, "#m-menu") == []
    assert ~w(border-t border-line) -- classes(menu, "#m-menu p:last-child") == []

    assert has?(menu, "#m-menu p[role=presentation].border-t + [data-value='codex:team']")

    assert LazyHTML.text(LazyHTML.query(menu, "#m-menu p[role=presentation]")) =~
             "Other harnesses"

    assert has?(menu, "#m-button .hero-chevron-up-down-micro")

    assert see_through(menu) == []
  end

  @tag spec: "ontic.web.shell.req.combobox"
  test "a combobox renders closed on the shared hook, with a labelled list, its options as data and its empty and loading lines" do
    assigns = %{options: [%{value: "implement", label: "/implement", tag: "Ontic"}]}

    box =
      doc(~H"""
      <Surfaces.combobox
        id="c"
        label="Commands"
        for="#field"
        prefix="/"
        options={@options}
        event="c:options"
        empty="No command matches."
        loading="Loading commands"
        up
        class="absolute inset-x-0 top-0"
      />
      """)

    assert has?(
             box,
             "div#c[phx-hook$=Overlay][data-kind=combobox][data-state=closed][data-trigger='#field'][data-up]"
           )

    assert has?(
             box,
             "#c > #c-pop.o-menu[phx-hook$=Combobox][phx-update=ignore][data-for='#field'][data-prefix='/'][data-event='c:options']"
           )

    assert [json] = box |> LazyHTML.query("#c-pop") |> LazyHTML.attribute("data-options")
    assert [%{"value" => "implement", "label" => "/implement"}] = Jason.decode!(json)

    assert ~w(absolute layer-menu bg-raised border-edge bottom-full) -- classes(box, "#c-pop") ==
             []

    assert ~w(max-h-combobox overflow-y-auto overscroll-contain) --
             classes(box, "#c-list[role=listbox][aria-label=Commands]") == []

    assert LazyHTML.text(LazyHTML.query(box, "#c-empty[role=status][hidden]")) =~
             "No command matches."

    assert has?(box, "#c-loading[role=status][hidden] [data-spinner]")
    assert LazyHTML.text(LazyHTML.query(box, "#c-loading")) =~ "Loading commands"

    # The row a pick or the keys light: an option, unselected, at the hit
    # size, its bar lit by aria-selected.
    [_, template] = String.split(LazyHTML.to_html(box), "<template data-option=\"\">", parts: 2)
    [template, _] = String.split(template, "</template>", parts: 2)
    row = LazyHTML.from_fragment(template)
    assert has?(row, "li[role=option][aria-selected=false]")

    assert ~w|min-h-(--o-hit) current:before:bg-ink hover:bg-hover| --
             classes(row, "li[role=option]") == []

    assert has?(row, "[data-label].font-mono")
    assert see_through(box) == []

    css = File.read!(@app_css)
    assert css =~ ~r/@utility max-h-combobox \{\s*max-height: min\(var\(--o-layout-combobox\)/

    assert Enum.any?(Ontic.Look.Seed.tokens(), &(&1.name == "layout-combobox"))
  end

  @tag spec: "ontic.web.shell.req.context_menus"
  test "a context menu opens at its point on the shared hook, opaque, with Copy and a pick that closes it" do
    assigns = %{}

    menu =
      doc(~H"""
      <Surfaces.context_menu
        id="c"
        label="Thread actions"
        x={320}
        y={480}
        up={430}
        close="c_close"
        opener="row-1"
      >
        <:item id="c-copy" copy="t-123" on_pick={JS.push("copied")}>Copy thread ID</:item>
        <:item id="c-page" stay on_pick={JS.push("page")}>Move to project</:item>
        <:item id="c-open" navigate="/projects" shortcut="↵">Open project</:item>
        <:item id="c-archive" group={:danger} on_pick="archive">Archive thread</:item>
        <:note>No room there.</:note>
      </Surfaces.context_menu>
      """)

    assert has?(
             menu,
             "#c[phx-hook$=Overlay][data-kind=menu][data-state=open][data-x='320'][data-y='480'][data-up='430'][data-opener=row-1]"
           )

    assert ops(menu, "#c", "data-close") == [["push", %{"event" => "c_close"}]]
    assert has?(menu, "#c > #c-menu[role=menu][aria-label='Thread actions']")
    assert ~w(o-menu fixed layer-menu bg-raised border-edge) -- classes(menu, "#c-menu") == []
    refute Enum.any?(classes(menu, "#c-menu"), &String.starts_with?(&1, "z-"))
    assert see_through(menu) == []

    assert has?(menu, "#c-copy[role=menuitem][data-copy-menu=t-123]")
    # app.js stops a [data-copy] click in capture, so the pick would never run.
    refute has?(menu, "#c-copy[data-copy]")

    assert ops(menu, "#c-copy", "phx-click") == [
             ["push", %{"event" => "copied"}],
             ["push", %{"event" => "c_close"}]
           ]

    assert ops(menu, "#c-page", "phx-click") == [["push", %{"event" => "page"}]]
    assert has?(menu, "#c-open kbd")

    assert LazyHTML.attribute(LazyHTML.query(menu, "[role=menuitem]"), "id") ==
             ~w(c-open c-page c-copy c-archive c-annotate c-part)

    assert has?(menu, "[role=separator] + #c-archive")
    # Every context menu ends with Annotate page and Comment on a part, which close it and snap.
    assert has?(menu, "[role=separator] + #c-annotate[role=menuitem]")
    assert has?(menu, "#c-annotate + #c-part[role=menuitem]")

    assert [["dispatch", %{"event" => "ontic:snap", "detail" => %{"part" => false}}], ["push", _]] =
             ops(menu, "#c-annotate", "phx-click")

    assert [["dispatch", %{"event" => "ontic:snap", "detail" => %{"part" => true}}], ["push", _]] =
             ops(menu, "#c-part", "phx-click")

    assert has?(menu, "#c > [data-ctx-scrim].bg-scrim.desk\\:hidden")
    assert has?(menu, "#c-menu > [data-sheet-grab].desk\\:hidden")

    assert LazyHTML.text(LazyHTML.query(menu, "#c-menu")) =~ "No room there."

    overlay = OnticWeb.HookSource.read!("lib/ontic_web/components/surfaces.ex", ".Overlay")
    assert overlay =~ ~s{if ("x" in this.el.dataset) return this.point()}
    assert overlay =~ "[data-band=top]"
    assert overlay =~ "[data-band=bottom]"
    assert overlay =~ "navigator.clipboard?.writeText(here + item.dataset.copyMenu)"
    assert overlay =~ ~s{this.js().setAttribute(el, "aria-expanded", "true")}
  end

  @tag spec: "ontic.web.threads.req.mid_sentence_skills"
  test "a combobox opted in anywhere opens on a sigil word mid-sentence, quietly, and a pick replaces only that word" do
    assigns = %{}

    box =
      doc(~H"""
      <Surfaces.combobox id="c" label="Commands" for="#field" prefix="/" anywhere sigils="/$" />
      """)

    # The sigils sit on the patched root, not the ignored list, so a
    # harness switch on the same socket reaches the hook.
    assert has?(box, "#c[data-sigils='/$'] > #c-pop[data-prefix='/'][data-anywhere]")

    hook = OnticWeb.HookSource.read!("lib/ontic_web/components/surfaces.ex", ".Combobox")

    # The word before the caret, after a space or the start, a letter or
    # underscore first, never inside code or while an IME composes.
    assert hook =~ ~S"(^|\s)([\/$@])([\p{L}_][\p{L}\p{N}_:-]*)?$"
    assert hook =~ "if (this.composing) return null"
    assert hook =~ "this.inCode(before)"
    assert hook =~ "sigils() { return this.root.dataset.sigils || this.prefix }"
    refute hook =~ "this.sigils ="
    # Mid-sentence it lists only options marked anywhere, and only when one matches.
    assert hook =~ "this.mid ? this.options.filter(o => o.anywhere) : this.options"
    assert hook =~ "this.mid && (this.options === null || !this.matches(query).length)"
    # A pick keeps the sigil they typed and the text around it, with native undo.
    assert hook =~ "this.input.setRangeText(sigil + value"
  end

  @tag spec: "ontic.web.shell.req.object_card"
  test "an object card with no body is one row, and it keeps one button that is not tertiary" do
    assigns = %{none: false}

    html =
      doc(~H"""
      <Surfaces.object_card id="one">
        <:title>Open the Handover tab</:title>
        <:lamp>Your call</:lamp>
        <:body>
          <!-- <OnticWeb.Probe> -->
          <p :if={@none}>Nothing to say.</p>
        </:body>
        <:actions id="one-open" navigate="/projects/triage">Open</:actions>
      </Surfaces.object_card>
      <Surfaces.object_card id="two" raised>
        <:title>Review the ticket</:title>
        <:body>
          <p>It lists two facts.</p>
        </:body>
        <:actions id="two-open" type="button">Open ticket</:actions>
        <:actions id="two-hand" type="button">Hand to PM</:actions>
        <:actions id="two-deny" type="button" safe>Deny</:actions>
        <:actions id="two-ok" type="button" intent={:irreversible}>Approve</:actions>
      </Surfaces.object_card>
      <Surfaces.object_card id="three">
        <:title>Two bordered</:title>
        <:actions id="three-a" type="button">Open ticket</:actions>
        <:actions id="three-b" type="button" intent={:tertiary}>Copy</:actions>
        <:actions id="three-c" type="button">Mark handled</:actions>
      </Surfaces.object_card>
      """)

    # A body of whitespace and comments draws no band: the actions end the head.
    assert has?(html, "#one[data-rows='1'] #one-head #one-controls a#one-open[href]")
    refute has?(html, "#one-body")
    assert "min-h-(--o-control-sm)" in classes(html, "#one-open")

    # The head wraps instead of crushing the title: the title keeps 320 px
    # and the actions take their own row, right-aligned, when it lacks that.
    refute "desk:flex-nowrap" in classes(html, "#one-head")
    assert "flex-wrap" in classes(html, "#one-head")
    assert "basis-80" in classes(html, "#one-head > div:first-child")
    assert "ml-auto" in classes(html, "#one-controls")

    # The lamp takes a line of its own before the title gets under 240 px.
    assert "desk:flex-wrap" in classes(html, "#one-head > div:first-child > div")
    assert "desk:basis-60" in classes(html, "#one-head > div:first-child > div > div")

    wide =
      doc(~H"""
      <Surfaces.object_card id="wide" wide_lamp>
        <:title>Write your questions</:title>
        <:lamp>annex</:lamp>
        <:actions id="wide-open" type="button">Open on annex</:actions>
      </Surfaces.object_card>
      """)

    # A machine's name in the lamp sends even one button to the row below, on the desk.
    assert "desk:basis-full" in classes(wide, "#wide-head > div:first-child")
    assert "desk:basis-full" in classes(wide, "#wide-controls")
    refute "desk:basis-full" in classes(html, "#one-controls")

    # With a body the actions sit under it, still small.
    assert has?(html, "#two[data-rows='2'] #two-body #two-controls #two-ok")
    refute has?(html, "#two-head #two-controls")
    assert "min-h-(--o-control-sm)" in classes(html, "#two-ok")
    assert "shadow-raise" in classes(html, "#two")

    # The strongest keeps its intent and the rest go tertiary; the safe Deny
    # beside an irreversible call keeps its look.
    assert has?(html, "#two-ok[data-intent=irreversible][data-kind=turn]")
    assert has?(html, "#two-open[data-intent=tertiary]")
    assert has?(html, "#two-hand[data-intent=tertiary]")
    assert "border-safe-ink" in classes(html, "#two-deny")

    # Of equals, the first keeps its border.
    assert has?(html, "#three-a[data-kind=quiet]")
    assert has?(html, "#three-b[data-kind=ghost]")
    assert has?(html, "#three-c[data-kind=ghost]")

    non_tertiary =
      for id <- ~w(one-open two-open two-hand two-ok three-a three-b three-c),
          not has?(html, "##{id}[data-intent=tertiary]"),
          do: id

    assert non_tertiary == ~w(one-open two-ok three-a)
  end

  @tag spec: "ontic.web.shell.req.settings_footer"
  test "a follow popover opens above its anchor and caps height with scroll on short windows" do
    overlay = OnticWeb.HookSource.read!("lib/ontic_web/components/surfaces.ex", ".Overlay")
    [_, follow] = String.split(overlay, "follow(h, a) {", parts: 2)
    [follow, _] = String.split(follow, "point() {", parts: 2)

    assert follow =~ "tall = this.followHeight()"

    assert follow =~
             ~s|this.el.style.removeProperty("max-height")\n          const height = this.el.offsetHeight|

    assert follow =~ "const up = tall > below && above > below"
    assert follow =~ ~s|css["max-height"] = room + "px"|
    assert follow =~ ~s|css["overflow-y"] = "auto"|
  end

  @tag spec: "ontic.web.shell.req.rail_width"
  test "a resize handle is a focusable separator that tells its hook what to size and where to keep it" do
    html =
      render_component(&Surfaces.resize_handle/1,
        id: "edge",
        target: "rail",
        var: "--o-layout-side",
        min: 260,
        max: 480,
        key: "ontic:test-width",
        label: "Resize the sidebar"
      )

    doc = LazyHTML.from_fragment(html)
    found? = fn selector -> doc |> LazyHTML.query(selector) |> Enum.any?() end

    assert found?.(
             "#edge[role=separator][aria-orientation=vertical][tabindex='0'][aria-controls=rail]" <>
               "[data-key='ontic:test-width'][data-var='--o-layout-side'][data-min='260'][data-max='480']"
           )

    assert found?.("#edge[aria-label='Resize the sidebar'][phx-hook]")
  end

  @tag spec: "ontic.web.shell.req.rail_split"
  test "a handle on the y axis is a horizontal separator that leaves the bounds to CSS" do
    doc =
      render_component(&Surfaces.resize_handle/1,
        id: "edge",
        target: "pane",
        axis: :y,
        var: "--o-test-share",
        key: "ontic:test-share",
        label: "Resize the pane"
      )
      |> LazyHTML.from_fragment()

    assert doc
           |> LazyHTML.query(
             "#edge[role=separator][aria-orientation=horizontal][tabindex='0'][aria-controls=pane]" <>
               "[data-var='--o-test-share']:not([data-min]):not([data-max])"
           )
           |> Enum.count() == 1
  end

  @tag spec: ["ontic.web.shell.req.sheets_and_menus", "ontic.web.shell.req.placement"]
  test "anchored follow popovers avoid desk:right-6 collisions, drawers/dialogs sync motion, and sticky inline panels never yank scroll" do
    assigns = %{}

    html =
      doc(~H"""
      <Surfaces.sheet
        id="more"
        width={:panel}
        trigger="#more-toggle"
        anchor="#more-toggle"
        follow
        role="dialog"
      >
        <p>Actions</p>
      </Surfaces.sheet>
      <Surfaces.sheet id="peek" close="close_peek" desk={:drawer} role="dialog">
        <p>Peek</p>
      </Surfaces.sheet>
      <Surfaces.sheet id="fact" close="close_fact" desk={:inline} role="dialog">
        <p>Fact</p>
      </Surfaces.sheet>
      <Surfaces.sheet id="watch" close="close_watch" desk={:dialog} width={:panel} role="dialog">
        <p>Watch</p>
      </Surfaces.sheet>
      """)

    refute "desk:right-6" in classes(html, "#more")
    refute "desk:top-full" in classes(html, "#more")
    assert "o-drawer" in classes(html, "#peek")
    assert "o-drawer" in classes(html, "#fact")
    assert "o-inline" in classes(html, "#fact")
    assert "o-dialog" in classes(html, "#watch")
    refute "desk:animate-pop-in" in classes(html, "#watch")

    overlay = OnticWeb.HookSource.read!("lib/ontic_web/components/surfaces.ex", ".Overlay")
    assert overlay =~ ~s|const live = !!viewport && viewport.height >= 80|
    assert overlay =~ ~s|const zoomed = !!viewport && viewport.scale > 1.01|
    assert overlay =~ ~s|if (unzoomed?.kb && !editing()) unzoomed = null|

    assert overlay =~
             ~s|if (unzoomed && unzoomed.docW === docW) return unzoomed|

    assert overlay =~ ~s|const layoutH = docH >= 80 ? docH : fallbackH|

    assert overlay =~
             ~s|const trackViewport = () => { if ((window.visualViewport?.scale ?? 1) <= 1.01) metrics() }|

    assert overlay =~ ~s|window.addEventListener("ontic:viewport", trackViewport)|

    assert overlay =~
             ~s|const {height, offsetTop: vvTop, innerHeight: viewInnerH, live, kb} = metrics()|

    assert overlay =~ ~s|addEventListener("ontic:viewport", this.onResize)|
    assert overlay =~ ~s|removeEventListener("ontic:viewport", this.onResize)|
    assert overlay =~ ~s|this.el.addEventListener("focusin", this.onFocusIn)|
    assert overlay =~ ~s|this.el.removeEventListener("focusin", this.onFocusIn)|
    assert overlay =~ ~s|document.addEventListener("focusout", this.onFocusOut)|
    assert overlay =~ ~s|document.removeEventListener("focusout", this.onFocusOut)|
    assert overlay =~ ~s|const top = kb ? vvTop : Math.max(headerBottom(), vvTop)|

    assert overlay =~
             ~s|if (detents.length) css.height = (kb ? Math.max(0, Math.floor(height - GAP)) : Math.round(height * this.detent)) + "px"|

    assert overlay =~ ~s<this.kbdField !== focused || this.kbdKey !== revealKey>
    assert overlay =~ ~s|const scroller = focused.closest(".overflow-y-auto, .overflow-auto")|
    assert overlay =~ ~s|scroller.scrollTop += ab.bottom - (sb.bottom - pad)|
    assert overlay =~ ~s|if (getComputedStyle(this.el).position === "sticky") return|
    assert overlay =~ ~s|const alignEnd = this.el.dataset.align !== "start"|
    assert overlay =~ ~s|css.left = "auto"|
    assert overlay =~ ~s|css.right = "auto"|
    assert overlay =~ ~s|this.el.classList.add("o-drawer-closing")|
    assert overlay =~ ~s|closest?.("[data-overlay-close]")|
    assert overlay =~ ~s|getPropertyValue("--o-dur-press")|
    assert overlay =~ ~s|open.slice(at + 1).some(above =>|

    css = File.read!(@app_css)
    assert css =~ ".o-sheet[data-anchor] {\n    z-index: 45;"
    assert css =~ "@keyframes o-drawer-in"
    assert css =~ "@keyframes o-drawer-out"
    assert css =~ "@keyframes o-fade-out"
    assert css =~ ".o-sheet.o-drawer.o-drawer-closing:not([data-keys-dialog])"
    assert css =~ "@keyframes o-dialog-in"
    assert css =~ ".o-sheet.o-inline {\n    animation: none;"
  end
end
