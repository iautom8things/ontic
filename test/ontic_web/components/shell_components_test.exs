defmodule OnticWeb.ShellComponentsTest do
  # The rail's entries and the phone's places in each state
  # (ontic.web.shell.req.current_state): current carries aria-current and
  # its mark, a parent reads ink with no mark, and the rest take hover.
  use ExUnit.Case, async: true

  @moduletag :web_pages

  import Phoenix.Component, only: [sigil_H: 2]
  import Phoenix.LiveViewTest

  alias Ontic.Agents.Presence
  alias OnticWeb.ShellComponents

  defp doc(rendered), do: rendered |> rendered_to_string() |> LazyHTML.from_fragment()
  defp has?(html, selector), do: LazyHTML.query(html, selector) |> Enum.any?()

  defp has?(html, selector, text),
    do: html |> LazyHTML.query(selector) |> Enum.any?(&(LazyHTML.text(&1) =~ text))

  defp classes(html, selector) do
    html
    |> LazyHTML.query(selector)
    |> LazyHTML.attribute("class")
    |> Enum.flat_map(&String.split/1)
  end

  @bar ~w(current:before:w-0.75 current:before:bg-ink)

  @tag spec: "ontic.web.shell.req.current_state"
  test "a nav row is current with the ink bar, a parent with ink text alone, the rest with hover" do
    assigns = %{}

    html =
      doc(~H"""
      <ShellComponents.nav_row id="cur" navigate="/a" current>A</ShellComponents.nav_row>
      <ShellComponents.nav_row id="par" navigate="/b" parent>B</ShellComponents.nav_row>
      <ShellComponents.nav_row id="rest" navigate="/c">C</ShellComponents.nav_row>
      <ShellComponents.nav_row id="row" patch="/d" size="thread" data-presence="idle">
        D
      </ShellComponents.nav_row>
      """)

    assert has?(html, "a#cur[href='/a'][aria-current=page][data-state=current].text-ink")
    assert @bar -- classes(html, "#cur") == []
    refute "hover:bg-hover" in classes(html, "#cur")

    # A parent carries no aria-current, so app.css's current variant draws
    # no bar on it, and hover never draws one either.
    assert has?(html, "a#par[data-state=parent]:not([aria-current]).text-ink")
    assert "hover:bg-hover" in classes(html, "#par")

    assert has?(html, "a#rest[data-state=rest]:not([aria-current]).text-ink-2")
    assert "hover:bg-hover" in classes(html, "#rest")

    refute Enum.any?(
             classes(html, "a"),
             &(&1 in ~w(bg-canvas bg-well ring-line ring-line-strong))
           )

    assert has?(
             html,
             "a#row[data-phx-link=patch][data-presence=idle][data-state=rest].min-h-\\(--o-row-lg\\)"
           )
  end

  @tag spec: [
         "ontic.web.shell.req.current_state",
         "ontic.web.shell.req.more_sheet",
         "ontic.web.shell.req.places_dock"
       ]
  test "a phone tab, or a More entry, puts its icon in an ink pill when current" do
    assigns = %{}

    html =
      doc(~H"""
      <ShellComponents.tab_item
        id="t1"
        navigate="/threads"
        icon="hero-chat-bubble-left-right"
        label="Threads"
        current
      >
        <:badge><span id="t1-badge">3</span></:badge>
      </ShellComponents.tab_item>
      <ShellComponents.tab_item id="t2" icon="hero-ellipsis-horizontal" label="More" phx-click="more" />
      <ShellComponents.tab_item
        id="r1"
        layout={:row}
        navigate="/look"
        icon="hero-swatch"
        label="Look"
        current
      />
      <ShellComponents.tab_item
        id="r2"
        layout={:row}
        href="/logout"
        method="delete"
        icon="hero-arrow-right-start-on-rectangle"
        label="Log out"
      />
      """)

    assert has?(
             html,
             "a#t1[href='/threads'][aria-current=page][data-state=current] span.bg-ink.text-canvas .hero-chat-bubble-left-right"
           )

    assert has?(html, "#t1 span.bg-ink #t1-badge")
    # The count sits inside the tab bar's top hairline at 390 px, clear of
    # the icon, ringed in canvas so orange never touches the ink pill.
    badge = classes(html, "#t1 span.bg-ink > span.absolute")
    assert "top-0" in badge
    assert "ring-canvas" in badge
    assert has?(html, "#t1 span.font-semibold", "Threads")

    assert has?(
             html,
             "button#t2[type=button][phx-click=more][data-state=rest]:not([aria-current]).text-graphite"
           )

    refute has?(html, "#t2 .bg-ink")

    assert has?(html, "a#r1[aria-current=page][data-state=current] span.bg-ink .hero-swatch")
    assert has?(html, "a#r2[data-method=delete]:not([aria-current]) span.text-icon")
    refute has?(html, "#r2 .bg-ink")
  end

  @tag spec: "ontic.web.shell.req.lamps"
  test "a lamp draws each kind as a pill or as colored text, and quiet never draws a box" do
    assigns = %{}

    html =
      doc(~H"""
      <ShellComponents.lamp :for={kind <- ~w(turn live stuck done quiet)} id={"p-" <> kind} kind={kind}>
        {kind}
      </ShellComponents.lamp>
      <ShellComponents.lamp
        :for={kind <- ~w(turn live stuck done quiet)}
        id={"t-" <> kind}
        kind={kind}
        variant={:text}
      >
        {kind}
      </ShellComponents.lamp>
      <ShellComponents.lamp id="t-body" kind="turn" variant={:text} size="body">
        Waiting
      </ShellComponents.lamp>
      """)

    # Pills: the orange call, the washes, the well; quiet keeps no ring,
    # no fill and no padding, so it never reads as an outlined button.
    assert has?(html, "#p-turn[data-lamp=turn][data-variant=pill].bg-turn.text-on-turn")
    assert has?(html, "#p-live.bg-live-wash.text-live-ink")
    assert has?(html, "#p-stuck.bg-stuck-wash.text-stuck-ink")
    assert has?(html, "#p-done.bg-well .hero-check-micro")

    for kind <- ~w(turn live stuck done quiet) do
      refute Enum.any?(classes(html, "#p-#{kind}, #t-#{kind}"), &String.starts_with?(&1, "ring-"))
    end

    refute Enum.any?(classes(html, "#p-quiet"), &(&1 =~ ~r/^(bg-|px-|pl-|pr-|rounded)/))
    assert has?(html, "#p-quiet.text-graphite i.border-current")

    # Text: no pill at all, the glyph and the words in the kind's ink; turn
    # is an outlined turn-ink diamond, never a filled orange.
    for kind <- ~w(turn live stuck done quiet) do
      assert has?(html, "#t-#{kind}[data-lamp=#{kind}][data-variant=text]")
      refute Enum.any?(classes(html, "#t-#{kind}"), &(&1 =~ ~r/^(bg-|h-6|rounded|px-|pl-|pr-)/))
    end

    assert has?(html, "#t-turn.text-turn-ink.text-meta i.rotate-45.border-current")
    refute Enum.any?(classes(html, "#t-turn i"), &(&1 in ~w(bg-turn bg-current)))
    assert has?(html, "#t-live.text-live-ink i.bg-live")
    assert has?(html, "#t-stuck.text-stuck-ink i.bg-stuck")
    assert has?(html, "#t-done.text-live-ink .hero-check-micro")
    assert has?(html, "#t-quiet.text-graphite")
    assert has?(html, "#t-body.text-body-sm", "Waiting")
  end

  @tag spec: ["ontic.web.shell.req.presence_words", "ontic.web.shell.scn.working_says_it_once"]
  test "a working row leaves its word to the heading and puts a worker's ref under its title" do
    row = fn presence ->
      %{
        slug: "bw-7q2",
        label: "Retry the router when Cedar times out",
        ref: "bw-7q2",
        sub: Presence.word(presence),
        path: "/chat/bw-7q2",
        mark: :template,
        presence: presence,
        harness: :claude,
        count: 0
      }
    end

    assigns = %{working: row.(:working), idle: row.(:idle)}

    html =
      doc(~H"""
      <ShellComponents.thread_row id="working" row={@working} link={[navigate: "/chat/bw-7q2"]} />
      <ShellComponents.thread_row id="idle" row={@idle} link={[navigate: "/chat/bw-7q2"]} />
      """)

    text = fn selector -> html |> LazyHTML.query(selector) |> LazyHTML.text() |> String.trim() end

    assert text.("#working [data-name]") == "Retry the router when Cedar times out"
    assert text.("#working") =~ "bw-7q2"
    assert classes(html, "#working [data-word]") == ["sr-only"]
    assert text.("#working [data-word]") == "Working"

    assert text.("#idle [data-name]") =~ ~r/^Retry the router when Cedar times out\s+bw-7q2$/
    # The time says Idle's part, so the word is for screen readers.
    assert "sr-only" in classes(html, "#idle [data-word]")
    assert text.("#idle [data-word]") == "Idle"
  end

  defp live_row(presence, attrs) do
    Map.merge(
      %{
        slug: "weekly",
        label: "Weekly check-in",
        ref: nil,
        sub: Presence.word(presence),
        path: "/chat/weekly",
        mark: :template,
        presence: presence,
        harness: :codex,
        count: 0,
        last_active_at: ~U[2026-12-15 12:00:00Z]
      },
      Map.new(attrs)
    )
  end

  @tag spec: [
         "ontic.web.shell.req.replied_rows",
         "ontic.web.shell.req.harness_column",
         "ontic.web.shell.req.row_meta"
       ]
  test "a quiet row is one line, and a reply they have not read keeps it tall as Replied" do
    ended = ~U[2026-12-15 11:58:00Z]

    assigns = %{
      quiet: live_row(:idle, project: "Garden"),
      replied: live_row(:idle, unread?: true, finished_at: ended, project: "Garden"),
      silent: live_row(:idle, unread?: true, finished_at: ended, no_answer?: true),
      failed: live_row(:idle, unread?: true, finished_at: ended, failed?: true),
      read: live_row(:idle, unread?: false, finished_at: ended, no_answer?: true),
      marked: live_row(:idle, unread?: true, finished_at: nil)
    }

    # Under Needs you, on a phone with a time on 12 hours.
    needs = fn attrs ->
      row = live_row(:idle, [unread?: true, finished_at: ended, needs?: true] ++ attrs)
      assigns = Map.put(assigns, :row, row)
      word = ~H|<ShellComponents.thread_row
  id="needs"
  row={@row}
  link={[navigate: "/chat/g"]}
  size={40}
  instance="buildbox"
/>|
      classes(doc(word), "#needs [data-word]")
    end

    assert "max-desk:sr-only" in needs.([])
    refute "max-desk:sr-only" in needs.(failed?: true)
    refute "max-desk:sr-only" in needs.(no_answer?: true)

    html =
      doc(~H"""
      <ShellComponents.thread_row id="quiet" row={@quiet} link={[navigate: "/chat/a"]} size={32} />
      <ShellComponents.thread_row id="replied" row={@replied} link={[navigate: "/chat/b"]} size={32} />
      <ShellComponents.thread_row id="silent" row={@silent} link={[navigate: "/chat/d"]} size={32} />
      <ShellComponents.thread_row id="failed" row={@failed} link={[navigate: "/chat/f"]} size={32} />
      <ShellComponents.thread_row id="read" row={@read} link={[navigate: "/chat/e"]} size={32} />
      <ShellComponents.thread_row id="marked" row={@marked} link={[navigate: "/chat/c"]} size={32} />
      """)

    text = fn selector -> html |> LazyHTML.query(selector) |> LazyHTML.text() |> String.trim() end

    # One line: the name, then the time at the row's end.
    assert has?(html, "#quiet[data-compact] > [data-meta]")
    assert "sr-only" in classes(html, "#quiet [data-word]")

    refute has?(html, "#replied[data-compact]")
    assert text.("#replied [data-word]") == "Replied"
    refute "sr-only" in classes(html, "#replied [data-word]")
    assert text.("#replied [data-stamp]") == Ontic.Stamp.stamp(ended)
    assert has?(html, "#replied > [data-mark-slot] [data-mark] + #replied-unread[data-unread]")

    # Its last turn gave no answer.
    assert text.("#silent [data-word]") == "No answer"
    assert text.("#silent [data-stamp]") == Ontic.Stamp.stamp(ended)
    assert text.("#failed [data-word]") == "Failed"
    assert text.("#failed [data-stamp]") == Ontic.Stamp.stamp(ended)
    assert text.("#read [data-word]") == "Idle"

    # Marked unread with no turn ended: tall, and it keeps its own word.
    refute has?(html, "#marked[data-compact]")
    assert text.("#marked [data-word]") == "Idle"
  end

  @tag spec: ["ontic.web.shell.req.live_fields", "ontic.web.shell.req.rail"]
  test "a live row says why it is stuck, what it asks and its PR" do
    assigns = %{
      stuck: live_row(:stuck, why: "quota ran out"),
      waiting:
        live_row(:waiting,
          count: 1,
          project: "Cedar",
          ask: %{kind: "Tool hold", text: "git push origin main"}
        ),
      worker: live_row(:working, ref: "app-o92", pr: 361, say_working?: true),
      held: live_row(:waiting, count: 1, pr: 358, ask: %{kind: "Asks", text: "to use Edit"})
    }

    html =
      doc(~H"""
      <ShellComponents.thread_row id="stuck" row={@stuck} link={[navigate: "/chat/b"]} size={32} />
      <ShellComponents.thread_row id="waiting" row={@waiting} link={[navigate: "/chat/c"]} size={32} />
      <ShellComponents.thread_row id="worker" row={@worker} link={[navigate: "/chat/d"]} size={32} />
      <ShellComponents.thread_row id="held" row={@held} link={[navigate: "/chat/e"]} size={32} />
      """)

    part = fn id, data ->
      html
      |> LazyHTML.query("##{id} [data-meta] > span:has([#{data}])")
      |> LazyHTML.attribute("class")
      |> Enum.flat_map(&String.split/1)
    end

    text = fn selector -> html |> LazyHTML.query(selector) |> LazyHTML.text() |> String.trim() end

    assert text.("#stuck [data-word]") == "Stuck"
    assert text.("#stuck [data-why]") == ", quota ran out"

    # The kind of ask takes the word's and the time's place. The rest is for
    # hover and screen readers.
    assert text.("#waiting [data-ask] [aria-hidden]") == "Tool hold"
    assert text.("#waiting [data-ask] .sr-only") == "Tool hold git push origin main"
    assert has?(html, "#waiting [data-ask][title='Tool hold git push origin main']")
    assert text.("#held [data-ask] [aria-hidden]") == "Question"
    assert "sr-only" in classes(html, "#waiting [data-word]")
    refute has?(html, "#waiting [data-stamp]")
    refute has?(html, "#waiting [data-project]")

    assert text.("#worker [data-pr]") == "PR #361"
    refute "@max-sm:hidden" in part.("worker", "data-pr")
    assert text.("#held [data-pr]") == "PR #358"
  end

  @tag spec: ["ontic.web.shell.req.rail_tokens", "ontic.web.shell.req.row_meta"]
  test "a narrow row keeps the same time and token count on hover" do
    shown = ~U[2026-12-14 03:45:00Z]
    finished = ~U[2026-12-15 08:35:00Z]

    for {presence, attrs, time} <- [
          {:idle, [], shown},
          {:working, [say_working?: true], shown},
          {:idle, [unread?: true, finished_at: finished], finished}
        ] do
      row = live_row(presence, [shown_at: shown, tokens: 108_600_000] ++ attrs)

      html =
        render_component(&ShellComponents.thread_row/1,
          row: row,
          link: [navigate: row.path],
          size: 32
        )
        |> LazyHTML.from_fragment()

      [title] = html |> LazyHTML.query("a[data-thread-row]") |> LazyHTML.attribute("title")
      assert title =~ row.label
      assert title =~ "108.6M tokens"
      assert title =~ Ontic.Stamp.stamp(time)
      assert has?(html, "[data-stamp]", Ontic.Stamp.stamp(time))
      assert has?(html, "[data-tokens]", "108.6M")

      refute Enum.any?(
               classes(html, "a[data-thread-row]"),
               &String.starts_with?(&1, ["focus:", "ring-"])
             )
    end
  end

  @tag spec: ["ontic.web.shell.req.harness_column", "ontic.web.shell.req.worker_count"]
  test "a row keeps its model and effort on the harness mark and room for what works below it" do
    assigns = %{
      full:
        live_row(:working,
          harness: :claude,
          runs: "Claude Opus 5.5 · High",
          active: %{threads: 0, workers: 1, helpers: 0}
        ),
      compact: live_row(:idle, harness: :codex, active: %{threads: 1, workers: 2, helpers: 1}),
      plain: live_row(:idle, harness: nil),
      worker:
        live_row(:working,
          ref: "app-8v3-526639e3-19aa-4bcd-8eef-0123456789ab",
          pr: 361,
          checks: :success
        )
    }

    html =
      doc(~H"""
      <ShellComponents.thread_row id="full" row={@full} link={[navigate: "/chat/a"]} size={32} />
      <ShellComponents.thread_row id="compact" row={@compact} link={[navigate: "/chat/b"]} size={32} />
      <ShellComponents.thread_row id="worker" row={@worker} link={[navigate: "/chat/d"]} size={32} />
      <ShellComponents.thread_row id="plain" row={@plain} link={[navigate: "/chat/c"]} size={32} />
      """)

    slot = "[data-harness-slot][role=img]"
    assert has?(html, ~s(#full #{slot}[data-tip="Claude Opus 5.5 · High"]))
    assert has?(html, ~s(#full #{slot}[aria-label="Claude Opus 5.5 · High"]))
    refute html |> LazyHTML.query("#full") |> LazyHTML.text() =~ "Opus"

    # With no model known the mark still names its harness.
    assert has?(html, ~s(#compact #{slot}[data-tip="Codex"]))
    refute has?(html, "#plain [data-tip]")

    # The count itself is a button beside the link, so the link only keeps its room.
    assert has?(html, "#full > [data-delegated][aria-hidden=true] + [data-harness-slot]")
    assert has?(html, "#compact > [data-delegated][aria-hidden=true] + [data-harness-slot]")
    refute has?(html, "#plain [data-delegated], #worker [data-delegated]")

    # A running worker keeps its PR and checks, and still shows no time.
    assert has?(html, "#worker [data-pr]", "PR #361")
    assert has?(html, "#worker [data-checks=success]")
    refute has?(html, "#worker [data-stamp]")

    # A ref drops the UUID it ends in, which the title keeps for hover.
    assert html |> LazyHTML.query("#worker") |> LazyHTML.text() =~ ~r/app-8v3\s/
    assert has?(html, "#worker [data-name] [title^='app-8v3-526639e3']")
  end

  @tag spec: ["ontic.web.shell.req.thread_pins", "ontic.web.shell.req.rail_tokens"]
  test "a pin and a clock stand at the last word of the name, and the size ends the second line" do
    row = live_row(:idle, pinned?: true, guard_count: 2, tokens: 142_000)
    row = %{row | label: "Harbor repair plans"}
    row = Map.put(row, :finished_at, ~U[2026-12-09 09:00:00Z])

    html =
      (&ShellComponents.thread_row/1)
      |> render_component(row: row, id: "row", link: [navigate: "/chat/a"], size: 32)
      |> LazyHTML.from_fragment()

    last = "#row [data-name] .whitespace-nowrap"
    assert html |> LazyHTML.query(last) |> LazyHTML.text() =~ ~r/\Aplans\s*Pinned/
    assert has?(html, last <> " > [data-pinned] + [data-guarded='2']")
    assert has?(html, "#row [data-meta] > [data-tokens]:last-child", "142k")
    # What stands behind a name of three lines says nothing twice.
    assert has?(html, "#row [data-name] .o-name-end[aria-hidden=true]")
    refute has?(html, "#row > [data-tokens], #row > [data-guarded]")
  end

  @tag spec: "ontic.web.shell.req.page_frame"
  test "a page takes one of three widths and owns the padding, the top offset and the head's gap" do
    assigns = %{}

    html =
      doc(~H"""
      <ShellComponents.page id="r">
        <ShellComponents.page_head title="Agents" />
      </ShellComponents.page>
      <ShellComponents.page id="w" width={:work}>Tickets</ShellComponents.page>
      <ShellComponents.page id="d" width={:wide} flush>Look</ShellComponents.page>
      """)

    assert "max-w-(--o-layout-narrow)" in classes(html, "#r[data-page=read]")
    assert "max-w-(--o-layout-page)" in classes(html, "#w[data-page=work]")
    assert "max-w-(--o-layout-wide)" in classes(html, "#d[data-page=wide]")

    for id <- ~w(r w d) do
      assert ~w(mx-auto w-full px-4 pt-5 desk:px-8 desk:pt-8 [&>#page-head]:mb-5) --
               classes(html, "#" <> id) == []
    end

    assert "pb-10" in classes(html, "#r")
    refute "pb-10" in classes(html, "#d")

    # The head keeps no margin of its own, so every page sets the same gap.
    refute Enum.any?(classes(html, "#r > #page-head"), &String.starts_with?(&1, "mb-"))
  end

  @tag spec: "ontic.web.shell.req.phone_rows"
  test "on the phone a page's add action sits in its bar and its buttons stay on the desk" do
    assigns = %{}

    html =
      doc(~H"""
      <div id="with-bar">
        <ShellComponents.page_head title="Tickets">
          <:actions><button id="desk-add">New ticket</button></:actions>
          <:bar><button id="bar-add">New ticket</button></:bar>
        </ShellComponents.page_head>
      </div>
      <div id="no-bar">
        <ShellComponents.page_head title="Ticket" object_title>
          <:actions><button id="only-action">Edit</button></:actions>
        </ShellComponents.page_head>
      </div>
      """)

    assert has?(html, "#with-bar #page-bar #bar-add")
    assert "max-desk:hidden" in classes(html, "#with-bar #page-head > [data-page-actions]")
    # Nothing left for the phone, so the head leaves the flow there.
    assert "max-desk:absolute" in classes(html, "#with-bar #page-head")

    # A page with no bar action keeps its actions on the phone.
    refute "max-desk:hidden" in classes(html, "#no-bar #page-head > [data-page-actions]")
    refute "max-desk:absolute" in classes(html, "#no-bar #page-head")
    # A long title reads in full on the phone too, at title size.
    refute "max-desk:sr-only" in classes(html, "#no-bar #page-head h1")
    assert "max-desk:text-title" in classes(html, "#no-bar #page-head h1")
  end

  @tag spec: ["ontic.web.shell.req.chords_and_shortcuts"]
  test "thread rows carry the jump slot and the shell's keys send the power shortcuts" do
    assigns = %{
      quiet: live_row(:idle, project: "Garden"),
      active: live_row(:working, project: "Garden")
    }

    html =
      doc(~H"""
      <ShellComponents.thread_row id="q" row={@quiet} link={[navigate: "/chat/q"]} size={32} />
      <ShellComponents.thread_row id="a" row={@active} link={[navigate: "/chat/a"]} size={32} />
      """)

    assert has?(html, "a#q[data-thread-row][data-compact] .o-jump-slot[data-harness-slot]")
    assert has?(html, "a#a[data-thread-row] .o-jump-slot[data-harness-slot]")

    keys = OnticWeb.HookSource.read!("lib/ontic_web/components/shell_components.ex", ".Keys")
    assert keys =~ ~s|document.documentElement.dataset.cmdHeld = "true"|
    # Each changeable action has something to do.
    for %{id: id} <- OnticWeb.Shortcuts.actions(),
        not String.starts_with?(id, ["go_", "focus_", "row_", "search"]) do
      assert keys =~ ~s|case "#{id}":|
    end

    assert keys =~ ~s|say("ontic:toggle-diff")|
    assert keys =~ ~s|say("ontic:toggle-sidebar")|
    assert keys =~ ~s|dispatchEvent(new CustomEvent("ontic:toggle-draft"))|
    assert keys =~ ~s|say("ontic:toggle-inspector")|
    assert keys =~ ~s|say("ontic:composer-action"|
    assert keys =~ ~s|new CustomEvent("ontic:open-import-cli", {cancelable: true})|
    # Holding Cmd numbers the rows the digits open, and nothing else counts them.
    assert keys =~ "const rows = this.visibleRailRows().slice(0, 9)"
    assert keys =~ "const row = this.visibleRailRows()[Number(key) - 1]"
    drafts = OnticWeb.HookSource.read!("lib/ontic_web/components/rail.ex", ".Drafts")
    refute drafts =~ "jump"
    assert keys =~ "nextWaiting()"
    assert keys =~ "content?.paletteRows?.()"
  end
end
