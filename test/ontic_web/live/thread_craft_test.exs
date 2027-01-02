defmodule OnticWeb.ThreadCraftTest do
  # Stage UX4a: the thread's quiet chrome. The empty thread centered over the
  # composer, Copy reply as a quiet icon, switch dividers as history, the
  # grouped model menu, and the phone composer's two rows. The browser proof
  # covers how they look; these hold what the server sends and app.css.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads

  import Phoenix.LiveViewTest
  import Ontic.RuntimeCase, only: [eventually: 2]

  alias Ontic.{FakeHarness, Stamp, Threads}
  alias OnticWeb.ThreadComponents

  setup :register_and_log_in_owner

  setup do
    owner = self()
    Ontic.ToolsHelpers.clean_secrets(%{})
    seeded = Ontic.ToolsHelpers.seed!()
    FakeHarness.setup()
    on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)
    %{s: seeded}
  end

  defp page(conn, path) do
    {:ok, view, _html} = live(conn, path)

    assert eventually(
             fn -> :sys.get_state(view.pid).socket.assigns[:loading_history] == nil end,
             5_000
           )

    view
  end

  defp doc(html), do: LazyHTML.from_fragment(html)
  defp text(doc, selector), do: doc |> LazyHTML.query(selector) |> LazyHTML.text()

  defp classes(doc, selector) do
    doc |> LazyHTML.query(selector) |> LazyHTML.attribute("class") |> Enum.join(" ")
  end

  # What a command at the edge presses is a control of the page, most of them More's.
  defp edge(view) do
    d = view |> render() |> doc()

    for button <- LazyHTML.query(d, "#thread-commands-strip button") do
      [id] = LazyHTML.attribute(button, "id")
      [label] = LazyHTML.attribute(button, "aria-label")
      assert text(button, ".o-commands-tip") |> String.trim() == label

      with [press] <- LazyHTML.attribute(button, "phx-click") do
        [["dispatch", %{"event" => "click", "to" => to}]] = Jason.decode!(press)
        assert has_element?(view, to), "#{id} presses #{to}"
      end

      id
    end
  end

  @tag spec: "ontic.web.threads.req.edge_commands"
  test "the thread's commands stand at the right edge, and the open one is lit", %{conn: conn} do
    view = page(conn, ~p"/chat/triage-pm")

    assert ["edge-turns", "edge-find", "edge-artifacts", "edge-watch-pr", "edge-copy-link" | rest] =
             edge(view)

    assert ["edge-annotate" | rest] = rest
    assert List.last(rest) == "edge-info"
    assert has_element?(view, "#thread-col > #thread-commands:first-child")
    strip = "#thread-commands-strip[role=toolbar][aria-orientation=vertical]"
    assert has_element?(view, strip <> " #edge-turns[tabindex='0']:not([title])")
    d = view |> render() |> doc()
    assert d |> LazyHTML.query(strip <> " button[tabindex='0']") |> Enum.count() == 1
    assert has_element?(view, "#edge-copy-link[data-copy='/chat/triage-pm'][data-copy-here]")

    view |> element("#thread-info") |> render_click()
    assert has_element?(view, "#edge-info[aria-expanded=true][data-open]")
    assert has_element?(view, "#edge-artifacts[aria-expanded=false]:not([data-open])")
  end

  @tag spec: [
         "ontic.web.threads.req.empty_thread",
         "ontic.web.threads.req.phone_nav",
         "ontic.web.threads.req.composer_switch"
       ]
  test "empty thread clears on first message, dock stays opaque in flow, and model menu groups harnesses",
       %{conn: conn} do
    {:ok, standalone} = Threads.create_standalone(%{}, by: :owner)
    alone = page(conn, "/chat/" <> standalone.id)
    assert has_element?(alone, "#thread-body > #thread-empty")
    refute has_element?(alone, "#since-card")

    empty = alone |> render() |> doc()
    assert classes(empty, "#thread-empty") =~ "justify-center"
    refute classes(empty, "#thread-empty") =~ "border"
    assert LazyHTML.query(empty, "#thread-empty [data-mark]") |> Enum.count() == 1
    refute text(empty, "#thread-empty") =~ "session"

    alone
    |> element("#composer")
    |> render_hook("send", %{"text" => "Plan the week", "message_id" => "m-empty"})

    assert eventually(fn -> has_element?(alone, "#entries", "Plan the week") end, 5_000)

    assert eventually(
             fn -> :sys.get_state(alone.pid).socket.assigns.loading_history == nil end,
             5_000
           )

    refute has_element?(alone, "#thread-empty")

    view = page(conn, ~p"/chat/triage-pm")
    d = view |> render() |> doc()

    refute has_element?(view, "#composer-threads")
    assert classes(d, "#composer-dock") =~ "bg-canvas"
    refute classes(d, "#dock-band") =~ "absolute"
    assert has_element?(view, "#composer-dock > #dock-band > #ask-pill")
    assert has_element?(view, "#turn-index-toggle .hero-queue-list-mini")

    heading = "#composer-model-picker-menu p[role=presentation]"
    assert text(d, heading) =~ "Other harnesses"
    assert LazyHTML.query(d, heading <> " + [role=menuitem] [data-harness]") |> Enum.count() == 1

    assert text(d, "#composer-effort-picker-menu p:last-child") =~
             "Default runs at the model's own level."

    assert String.trim(
             text(d, "#composer-model-picker-button > span.max-desk\\:hidden:not([data-profile])")
           ) ==
             "Claude Opus"

    assert text(d, "#composer-model-picker-button > span.desk\\:hidden:not([data-domain])")
           |> String.trim() == "Opus"

    css = File.read!("assets/css/app.css")
    refute css =~ ~r/#composer-effort-picker \.o-menu \{\s*left: auto;/

    assert css =~
             ~r/#composer-card:has\(> #composer-tools > :not\(input\)\) #composer-field \{\s*order: -2;/
  end

  @tag spec: [
         "ontic.web.threads.req.composer_switch",
         "ontic.web.threads.req.composer_keys_and_draft",
         "ontic.web.threads.req.turn_jump",
         "ontic.web.shell.req.keyboard_viewport"
       ]
  test "the phone composer is two rows with nothing beside it and no key hints on touch",
       %{conn: conn} do
    view = page(conn, ~p"/chat/triage-pm")
    d = view |> render() |> doc()

    # Field and Send, then one tools row; Send stays outside the tools.
    assert has_element?(view, "#composer-card > #composer-field + #composer-tools")
    assert classes(d, "#composer-tools") == "contents"

    for tool <- ~w(#composer-switch #composer-slash #composer-add-image) do
      assert has_element?(view, "#composer-card > #composer-tools > " <> tool), tool
    end

    assert has_element?(view, "#composer-card > #composer-send")
    refute has_element?(view, "#composer-switch.max-desk\\:flex-wrap")
    assert classes(d, "#composer-model-picker-button > span.desk\\:hidden") =~ "truncate"

    # Jump to a turn and Session info live in More, not beside the card.
    refute has_element?(view, "#turn-index-dock")
    refute has_element?(view, "#composer-context")
    assert has_element?(view, "#thread-more #turn-index-toggle")
    assert has_element?(view, "#thread-more #more-thread-info")

    # The workers lead the dock on the phone, so chips sit on the card.
    assert classes(d, "#composer > #composer-above") =~ "max-desk:-order-1"
    # Key hints follow the test that makes Return add a line (app.js).
    assert classes(d, "#composer-hint") =~ "phone-keys:hidden"

    view
    |> element("#composer")
    |> render_hook("send", %{"text" => "!hang", "message_id" => "m-phone-rows"})

    assert eventually(fn -> has_element?(view, "#composer-running-hint") end, 5_000)
    running = view |> render() |> doc()
    assert classes(running, "#composer-running-hint") =~ "phone-keys:hidden"
    refute render(view) =~ "pointer-coarse:hidden"

    css = File.read!("assets/css/app.css")
    assert css =~ "@custom-variant phone-keys (&:where(:root[data-phone-keys] *));"
    refute css =~ "#composer-context"
    assert css =~ ~r/#composer-tools:has\(> :not\(input\)\) \{\s*display: flex;\s*flex: 1 0 100%;/
    assert css =~ ~r/#composer-tools > #composer-switch \{\s*flex: 1 1 0;\s*min-width: 0;/
    refute css =~ ~r/#composer-quota-slot \{\s*order: 1;/

    # A narrow tools row draws the effort's barbell alone, so nothing overlaps.
    assert has_element?(view, "#composer-effort-picker-button [data-effort-word]")
    assert css =~ ~r/container: composer-tools \/ inline-size;/

    assert css =~
             ~r/@container composer-tools \(width < 19rem\) \{\s*#composer-effort-picker-button > \[data-effort-glyph\] \{\s*display: block;/

    # Beside Fast at 320 px the model's name, the gauge's window and Fast's
    # padding give way, so no trigger spills its chevron.
    assert has_element?(view, "#composer-model-picker-button > [data-model-word]")

    assert css =~
             ~r/#composer-tools:has\(#composer-fast\) #composer-quota \[data-quota-window\],\s*#composer-tools:has\(#composer-fast\) #composer-model-picker-button > \[data-model-word\] \{\s*display: none;/

    # A thread with no switch keeps its commands and Attach under Send.
    assert css =~
             ~r/#composer-tools:not\(:has\(> #composer-switch\)\) \{\s*justify-content: flex-end;/

    # The strips step aside on any touch keyboard, landscape included. Where a new thread runs stays.
    assert css =~
             ~r/^:root\[data-keyboard-open\] :is\(#thread-autonomy-pill, #thread-guard, #thread-worker, #composer-above:not\(:has\(#new-where\)\), #command-test\),$/m

    # Portrait resizes-content shrinks height below 500px; the landscape header hide stays off narrow phones.
    assert css =~ "@media (pointer: coarse) and (width >= 35rem) and (height < 500px)"
    assert css =~ ":root[data-keyboard-open] .pb-safe-sheet"

    js = File.read!("assets/js/app.js")
    assert js =~ "height >= 80"
    assert js =~ ~s|new Event("ontic:viewport")|
    assert js =~ ~s{document.getElementById("shell") && (scrollY > 0 || offsetTop > 0)}
    assert js =~ "window.scrollTo(0, 0)"
    assert js =~ ~s|window.addEventListener("scroll", schedule, {passive: true})|

    # Portrait phone keyboard reclaims #dock-band, tightens composer padding to 3 lines,
    # skips sheet height transition lag, and keeps Workbench footers compact without nesting scroll on flowing cards.
    assert css =~
             ~r/@media \(width < 47\.5625rem\) \{\s*:root\[data-keyboard-open\] \.o-sheet \{\s*transition-property: translate, display;/

    assert css =~
             ~r/:root\[data-keyboard-open\] #dock-band \{\s*position: absolute;\s*inset-inline: var\(--o-sp-3\);\s*bottom: calc\(100% \+ var\(--o-sp-1_5\)\);\s*min-height: 0;\s*margin-bottom: 0;/

    assert css =~
             ~r/:root\[data-keyboard-open\] #composer-card \{\s*padding-block: var\(--o-sp-1\);\s*row-gap: var\(--o-sp-0_5\);/

    assert css =~
             ~r/:root\[data-keyboard-open\] \.o-workbench-item :is\(\[data-card-foot\], \[id\$="-controls"\]:not\(\[data-card-foot\] \*\), \[id\$="-answered"\]\) \{\s*padding-block: var\(--o-sp-2\);\s*gap: var\(--o-sp-2\);/

    assert css =~
             ~r/:root\[data-keyboard-open\] \.o-workbench-stage:not\(\[data-foot-flows\]\) \.o-workbench-item \[data-card-foot\] \{\s*max-height: calc\(var\(--o-vv-h, 100dvh\) \* 0\.36\);/

    assert css =~
             ~r/:root\[data-keyboard-open\] \.o-sheet\.o-workbench\[data-fullscreen="true"\] \{\s*inset-block: var\(--o-vv-top, 0px\) auto;\s*min-height: var\(--o-vv-h, 100dvh\);\s*max-height: var\(--o-vv-h, 100dvh\);/

    # Lock document overscroll so pulling at the top of a thread never reloads Safari.
    assert css =~ ~r/:root \{\s*color-scheme: light dark;\s*overscroll-behavior-y: none;/
    assert css =~ ~r/body \{\s*overscroll-behavior-y: none;/
    assert has_element?(view, "main#main.overscroll-y-contain")

    # Send menu anchors above #composer-card instead of over #composer-input.
    assert css =~ ~r/#composer-more \{\s*position: static;\s*\}/

    # Short touch landscape viewports keep Workbench and Inspector usable and keep phone-side off narrow portrait keyboards.
    assert css =~
             "@custom-variant phone-side (@media (pointer: coarse) and (width >= 35rem) and (height < 500px));"

    assert css =~
             ~r/@media \(pointer: coarse\) and \(height < 32rem\) \{\s*:root\[data-room="over"\] \.o-sheet\.o-workbench:not\(\[data-fullscreen\]\),\s*:root\[data-room="over"\] \.o-sheet\.o-inspector:not\(\.o-panel-wide\) \{\s*inset-block: var\(--o-sp-2\);\s*\}\s*:root\[data-room="over"\] \.o-panel-bar \{\s*inset-block-start: calc\(var\(--o-sp-2\) \+ 1px\);/

    # Keep #instance-menu and #rail-settings-sheet outside the narrow landscape scroller.
    refute has_element?(view, "#rail-toolbar.phone-side\\:overflow-y-auto")
    assert has_element?(view, "#rail-toolbar-scroll.phone-side\\:overflow-y-auto")
    refute has_element?(view, "#rail-toolbar-scroll #instance-menu")
    refute has_element?(view, "#rail-toolbar-scroll #rail-settings")

    ask_pill =
      OnticWeb.HookSource.read!("lib/ontic_web/components/thread_components.ex", ".AskPill")

    assert ask_pill =~ ~s|window.addEventListener("ontic:layers", this.queue)|
    assert ask_pill =~ ~s|window.visualViewport?.addEventListener("resize", this.queue)|

    zoom =
      OnticWeb.HookSource.read!("lib/ontic_web/components/thread_components.ex", ".ImageZoom")

    assert zoom =~ ~s|import {attachImageViewer} from "@/js/image_gallery.js"|
    assert zoom =~ "attachImageViewer(this.el)"

    gallery_js = File.read!("assets/js/image_gallery.js")
    assert gallery_js =~ ~r/addEventListener\(\s*"gesturestart"/
    assert gallery_js =~ ~r/addEventListener\(\s*"touchmove"/
    assert gallery_js =~ "if (clamped <= 1.05) return fit({keepPinch, keepWheelZoom})"
    refute gallery_js =~ "if (clamped <= 1.05) return fit()"
  end

  @tag spec: ["ontic.web.threads.req.switch_dividers", "ontic.web.threads.req.copy_reply"]
  test "switch dividers read as quiet history and Copy reply stays a quiet icon shown on hover" do
    at = ~U[2026-12-09 10:26:00.000000Z]

    d =
      render_component(&ThreadComponents.entry/1,
        entry: %{type: :switch, harness: :codex, model: "gpt-6.2-sol", effort: :high, at: at}
      )
      |> doc()

    divider = "[data-entry=switch-divider][data-harness=codex][role=separator]"
    assert LazyHTML.query(d, divider) |> Enum.count() == 1
    assert LazyHTML.query(d, divider <> " > .o-switch-line") |> Enum.count() == 2
    refute classes(d, divider <> " *") =~ "shadow-xs"
    assert text(d, divider) =~ ~r/·\s+#{Stamp.stamp(at)}/
    assert [label] = d |> LazyHTML.query(divider) |> LazyHTML.attribute("aria-label")
    assert label =~ "Switched to Codex"

    reply = %{
      type: :agent,
      id: "msg-m-2",
      text: "Here is the result.",
      at: nil,
      done: true,
      head?: true,
      reply_run: "run-m-2"
    }

    r = render_component(&ThreadComponents.entry/1, entry: reply) |> doc()
    button = "#msg-m-2-copy[aria-label='Copy reply'][phx-hook$=CopyReply][data-run=run-m-2]"
    assert LazyHTML.query(r, "#msg-m-2-head .o-copy-row > " <> button) |> Enum.count() == 1
    assert LazyHTML.query(r, "#msg-m-2-head [data-msg-more=run-m-2]") |> Enum.count() == 1
    assert classes(r, "#msg-m-2-copy") =~ "size-6"
    refute text(r, ".o-copy-row") =~ "Copy reply"

    css = File.read!("assets/css/app.css")

    assert css =~
             ~r/\.o-switch-line \{[^}]*color-mix\(in srgb, currentColor var\(--o-mix-[a-z-]+\), var\(--o-line\)\)/

    [_, rule] = String.split(css, "@media (hover: hover) and (pointer: fine) {", parts: 2)

    assert rule =~
             "#entries[data-last-row] > [data-copy-row]:not([data-newest-copy]) .o-copy-row {\n    opacity: 0;"
  end
end
