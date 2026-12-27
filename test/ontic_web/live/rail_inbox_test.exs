defmodule OnticWeb.RailInboxTest do
  # The rail as an inbox (ontic.web.shell.req.inbox): what leaves it after two
  # days and where that waits, the machine strip and its filter, and the
  # one-click actions on a row.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias Ontic.{Agents, FleetStub, Repo, Sessions, Threads, ToolsHelpers}
  alias Ontic.Agents.Presence
  alias Ontic.Ops.HostLoad
  alias OnticWeb.{MachineStrip, Rail, RailTriage}

  setup :register_and_log_in_owner

  defp row(slug, presence, attrs \\ []) do
    now = DateTime.utc_now()

    Map.merge(
      %{
        slug: slug,
        label: slug,
        ref: nil,
        sub: Presence.word(presence),
        path: "/chat/" <> slug,
        mark: :template,
        presence: presence,
        harness: :claude,
        count: 0,
        helpers: [],
        last_active_at: now,
        created_at: now
      },
      Map.new(attrs)
    )
  end

  defp ago(hours), do: DateTime.add(DateTime.utc_now(), -hours, :hour)

  defp peer(name, status, load \\ nil),
    do: %{name: name, enabled: true, status: status, host_load: load}

  defp peer_agent(instance, slug, presence, attrs) do
    Map.merge(
      %{
        key: instance <> "--" <> slug,
        instance: instance,
        slug: slug,
        name: slug,
        label: slug,
        ref: nil,
        presence: presence,
        waiting: 0,
        open: true,
        harness: :claude,
        mark: nil,
        domain: nil,
        last_active_at: DateTime.utc_now()
      },
      Map.new(attrs)
    )
  end

  defp peer_rows(agents, open \\ nil), do: Rail.peer_rows(agents, [], :all, open)

  defp list(sections, opts \\ []) do
    sections = for {key, _} <- OnticWeb.Live.Shell.groups(), do: {key, sections[key] || []}
    Rail.list(sections, Keyword.put_new(opts, :index, Ontic.ThreadGroups.empty()))
  end

  defp slugs(nil), do: []
  defp slugs(%{entries: entries}), do: slugs(entries)

  defp slugs(entries) do
    Enum.map(entries, fn
      {:row, row} -> row.slug
      {:group, group} -> {group.id, Enum.map(group.members, & &1.slug)}
    end)
  end

  defp grouped(groups) do
    %{
      groups: for({id, _} <- groups, do: %{id: id, name: id, collapsed: false}),
      by_slug: for({id, slugs} <- groups, slug <- slugs, into: %{}, do: {slug, id}),
      remote: []
    }
  end

  describe "what the inbox keeps" do
    @tag spec: ["ontic.web.shell.req.inbox", "ontic.web.shell.req.put_away"]
    test "unread replies join Needs you, and old threads, idle workers and stale stuck ones wait aside" do
      sections = %{
        "needs-you" => [
          row("asks", :waiting, count: 1),
          row("crashed", :stuck, ref: "crashed", ended_at: ago(2)),
          row("stale", :stuck, ref: "stale", ended_at: ago(72))
        ],
        "quiet" => [
          row("unread", :off, unread?: true),
          row("fresh", :off),
          row("old", :off, last_active_at: ago(24 * 14)),
          row("pinned", :off, pinned?: true, last_active_at: ago(24 * 14)),
          row("open", :off, last_active_at: ago(24 * 14)),
          row("rests", :idle, ref: "rests")
        ],
        "working" => [row("runs", :working), row("builds", :working, ref: "builds")]
      }

      list = list(sections, open: "open")

      assert slugs(list.needs) == ~w(asks crashed unread)
      assert slugs(list.working) == ~w(runs builds)
      assert [%{key: "recent", label: "Recent"} = recent] = list.days
      assert Enum.sort(slugs(recent)) == ~w(fresh open pinned)
      assert ["stale" | rest] = slugs(list.aside)
      assert Enum.sort(rest) == ~w(old rests)

      # All puts every row back in the list, by day.
      all = list(sections, open: "open", view: :all)
      assert all.aside == []
      assert "stale" in slugs(all.needs)
      assert Enum.map(all.days, & &1.key) == ~w(pinned today earlier)
    end

    @tag spec: ["ontic.web.shell.req.inbox", "ontic.web.shell.req.thread_groups"]
    test "a group with one row in the list draws as that row, in the row's own section" do
      sections = %{
        "quiet" => [row("a", :off), row("b", :off)],
        "working" => [row("c", :working), row("d", :working)]
      }

      list = list(sections, index: grouped(pair: ["a", "d"], lone: ["c"]))
      assert slugs(list.working) == ~w(c)
      assert [recent] = list.days
      assert Enum.sort(slugs(recent)) == Enum.sort(["b", {:pair, ["d", "a"]}])
    end

    @tag spec: ["ontic.web.shell.req.helper_rows", "ontic.web.shell.req.worker_count"]
    test "helpers count on their thread's row, and draw under Running, under All or when open" do
      helpers = [%{slug: "h1"}, %{slug: "h2"}]
      nested = row("t", :working, helpers: helpers)
      pm = row("pm", :working, helpers: helpers, threads: [nested])

      drawn = fn view, open ->
        pm = Rail.roll_up(pm, view, open)
        for r <- [pm | pm.threads], do: {Enum.map(r.helpers, & &1.slug), r[:helper_count]}
      end

      assert drawn.(:inbox, nil) == [{[], 2}, {[], 2}]
      assert drawn.(:inbox, "h2") == [{["h2"], 1}, {["h2"], 1}]
      assert drawn.(:all, nil) == [{["h1", "h2"], nil}, {["h1", "h2"], nil}]

      # Running starts folded, so its rows count and wait there.
      %{working: %{entries: [{:row, row}]}} = list(%{"working" => [pm]})
      assert {length(row.helpers), row.helper_count} == {2, 2}
    end

    @tag spec: "ontic.web.shell.req.machine_strip"
    test "a picked machine keeps its own rows, and the open thread of another one stands apart" do
      nested = row("open", :working)

      sections = %{
        "quiet" => [row("here", :off)],
        "working" => [row("pm", :working, threads: [nested, row("other", :working)])]
      }

      peers =
        peer_rows([
          peer_agent("annex", "ev-1", :working, ref: "ev-1"),
          peer_agent("depot", "ev-2", :working, ref: "ev-2")
        ])

      there = list(sections, peers: peers, machine: "annex", open: "open")
      assert %{count: 1} = there.working
      assert slugs(there.working) == ~w(peer:annex--ev-1)
      assert there.days == []
      assert slugs(there.elsewhere) == ["open"]

      # Nothing runs on the picked machine, so Running is gone.
      none = list(sections, machine: "annex", open: "pm")
      assert none.working == nil
      assert Rail.list_empty?(none)
      assert [{:row, %{slug: "pm"} = pm}] = none.elsewhere
      refute pm[:threads]

      own = Ontic.Instances.name()
      here = list(sections, peers: peers, machine: own, open: "peer:depot--ev-2")
      assert slugs(here.working) == ~w(pm)
      assert Enum.flat_map(here.days, &slugs/1) == ~w(here)
      assert slugs(here.elsewhere) == ~w(peer:depot--ev-2)

      # A thread of the picked machine keeps its place, and so does every one with no filter.
      assert list(sections, peers: peers, machine: own, open: "open").elsewhere == []
      assert list(sections, peers: peers, open: "peer:depot--ev-2").elsewhere == []
    end

    @tag spec: "ontic.web.shell.req.federated_views"
    test "another machine's idle threads stand among this machine's by the same rules" do
      quiet = [
        row("new", :idle, last_active_at: ago(1)),
        row("pm", :idle, last_active_at: ago(3), project_slug: "harbor", domain: nil),
        row("old", :idle, last_active_at: ago(5))
      ]

      peers =
        peer_rows([
          peer_agent("annex", "idle", :idle, last_active_at: ago(2)),
          peer_agent("annex", "off", :off, last_active_at: ago(4)),
          peer_agent("annex", "aged", :idle, last_active_at: ago(72)),
          peer_agent("annex", "away", :idle, open: false),
          peer_agent("annex", "far", :waiting, down: true, waiting: 1, last_active_at: ago(7)),
          peer_agent("annex", "ours", :off, project_slug: "harbor"),
          peer_agent("annex", "busy", :working, project_slug: "harbor"),
          peer_agent("annex", "theirs", :idle, project_slug: "quay", last_active_at: ago(6))
        ])

      list = list(%{"quiet" => quiet}, peers: peers)

      assert [%{key: "recent", entries: recent}] = list.days

      assert slugs(recent) ==
               ~w(new peer:annex--idle pm peer:annex--off old peer:annex--theirs peer:annex--far)

      # A thread of a project that exists here goes under its lead's row, and
      # one that runs stands in Running, as this machine's do.
      {:row, pm} = Enum.at(recent, 2)
      assert Enum.map(pm.threads, & &1.slug) == ~w(peer:annex--ours)
      assert slugs(list.working) == ~w(peer:annex--busy)
      assert slugs(list.aside) == ~w(peer:annex--aged)
    end

    @tag spec: "ontic.web.shell.req.project_thread_rows"
    test "All draws a project's ended threads and folds what is over five, the inbox leaves them out" do
      threads = for n <- 1..7, do: row("t#{n}", :off)
      sections = %{"quiet" => [row("pm", :off, threads: threads)]}

      links = fn view ->
        [%{entries: [{:row, pm}]}] = list(sections, view: view).days

        html =
          render_component(&Rail.project_thread_rows/1,
            threads: pm.threads,
            link: &[navigate: &1]
          )
          |> LazyHTML.from_fragment()

        count = &(html |> LazyHTML.query(&1) |> Enum.count())
        {count.("a[data-thread-row]"), count.("details a[data-thread-row]")}
      end

      assert links.(:all) == {7, 2}
      assert links.(:inbox) == {0, 0}
    end

    @tag spec: "ontic.web.shell.req.federated_views"
    test "a hundred linked threads under one project draw five and fold the rest" do
      agents =
        for n <- 1..100,
            do:
              peer_agent("annex", "t#{n}", :idle,
                project_slug: "harbor",
                last_active_at: ago((n / 60) |> ceil())
              )

      pm = row("pm", :idle, project_slug: "harbor", domain: nil)
      list = list(%{"quiet" => [pm]}, peers: peer_rows(agents))
      assert [%{entries: [{:row, %{threads: threads}}]}] = list.days

      html =
        render_component(&Rail.project_thread_rows/1, threads: threads, link: &[navigate: &1])
        |> LazyHTML.from_fragment()

      assert html |> LazyHTML.query("a[data-thread-row]") |> Enum.count() == 100
      assert html |> LazyHTML.query("details a[data-thread-row]") |> Enum.count() == 95

      assert html |> LazyHTML.query("details summary") |> LazyHTML.text() =~
               "95 more on annex"
    end
  end

  @tag spec: ["ontic.web.shell.req.federated_views", "ontic.web.shell.req.row_triage"]
  test "a machine out of reach keeps its rows with when it was last heard, no longer live and with no button",
       %{
         conn: conn
       } do
    ToolsHelpers.seed!()
    FleetStub.use_stub!()
    FleetStub.online!("annex", FleetStub.snapshot())
    row = "#peer-thread-annex--bw-ev4"

    for {path, prefix} <- [{"/projects", "rail"}, {"/threads", "threads"}] do
      view = page(conn, path)
      assert has_element?(view, "##{prefix}-working #{row}")
      assert has_element?(view, row <> "-stop")

      heard = ~U[2026-11-02 20:55:00Z]
      Ontic.Fleet.Store.update("annex", &%{&1 | status: :offline, last_seen_at: heard})
      fleet_read(view)
      said = Ontic.Stamp.stamp(heard)
      assert has_element?(view, "##{prefix}-machines-offline", "annex last heard #{said}")
      assert has_element?(view, "##{prefix}-quiet #{row} [data-offline]", "Last heard #{said}")
      refute has_element?(view, "##{prefix}-working #{row}")
      refute has_element?(view, "[id^='peer-thread-annex--'][id$='-count']")
      refute has_element?(view, row <> "-stop")

      Ontic.Fleet.Store.update("annex", &%{&1 | status: :online})
      fleet_read(view)
      assert has_element?(view, "##{prefix}-working #{row}")
    end
  end

  @tag spec: "ontic.web.shell.req.put_away"
  test "an inbox with nothing left still counts and opens what was put away", %{conn: conn} do
    ToolsHelpers.seed!()

    [first | rest] =
      for %{kind: :chat} = a <- Agents.list(), {:ok, a} <- [Agents.settle(a)], do: a

    {:ok, _} = Agents.snooze(first, DateTime.add(DateTime.utc_now(), 3600))
    rows = OnticWeb.Live.Shell.threads()
    assert Enum.all?(OnticWeb.Live.Shell.groups(), fn {key, _} -> rows[key] in [nil, []] end)

    for {path, prefix} <- [{"/projects", "rail"}, {"/", "rail"}, {"/threads", "threads"}] do
      view = page(conn, path)
      assert has_element?(view, "##{prefix}-snoozed-count", "1")
      assert has_element?(view, "##{prefix}-older-count", "#{length(rest)}")

      tick(view)
      view |> element("##{prefix}-snoozed-toggle") |> render_click()
      assert has_element?(view, "##{prefix}-snoozed-rows #thread-row-#{first.slug}-wake")
    end
  end

  describe "the machine strip" do
    @tag spec: "ontic.web.shell.req.machine_strip"
    test "counts what each online machine runs, hides zeros and folds the ones out of reach" do
      load = HostLoad.snapshot({9.0, 1.0, 1.0}, 10)

      rows = [
        row("pm", :idle, threads: [row("t", :working)]),
        row("w", :working, ref: "w"),
        row("stale", :stuck, ref: "stale", ended_at: ago(72))
      ]

      machines =
        MachineStrip.machines(
          rows,
          [peer_agent("annex", "x", :waiting, waiting: 1)],
          [
            peer("annex", :online),
            peer("depot", :offline),
            %{peer("off", :offline) | enabled: false}
          ],
          load
        )

      assert %{online: [here, annex], offline: [{"depot", nil}]} = machines
      assert %{local?: true, running: 2, blocked: 0, stuck: 0} = here
      assert %{name: "annex", running: 0, blocked: 1, load: nil} = annex
      assert MachineStrip.picked("annex", machines) == "annex"
      assert MachineStrip.picked("depot", machines) == nil

      doc =
        (&MachineStrip.strip/1)
        |> render_component(id: "m", machines: machines, picked: "annex")
        |> LazyHTML.from_fragment()

      text = fn selector -> doc |> LazyHTML.query(selector) |> LazyHTML.text() end
      found? = fn selector -> doc |> LazyHTML.query(selector) |> Enum.any?() end

      assert text.("##{MachineStrip.dom_id("m", :pick, here.name)} [data-running]") =~ "2 working"

      assert text.("##{MachineStrip.dom_id("m", :pick, here.name)} [data-running] .sr-only") ==
               " working"

      assert found?.("##{MachineStrip.dom_id("m", :pick, here.name)} [title='2 working']")
      refute found?.("##{MachineStrip.dom_id("m", :pick, here.name)} [data-blocked]")
      assert text.("#m-pick-annex [data-blocked]") =~ "1 waiting"
      assert found?.("#m-pick-annex[aria-pressed=true]")
      assert text.("##{MachineStrip.dom_id("m", :load, here.name)} [data-load=warm]") =~ "0.90×"
      assert text.("#m-load-annex [data-load=unknown]") =~ "–"
      assert found?.("#m-offline[href='/instances']")
      assert text.("#m-offline") =~ "depot is offline"
    end

    @tag spec: "ontic.web.shell.req.machine_strip"
    test "the gauge runs from 0 to 2 times the cores, and its figure keeps going past that" do
      for {load1, band, figure, width, spoken} <- [
            {4.2, "calm", "0.42×", "21.0%", "0.42 times core count"},
            {9.96, "warm", "0.99×", "49.8%", "0.99 times core count"},
            {10.0, "hot", "1.00×", "50.0%", "1 times core count"},
            {18.0, "hot", "1.80×", "90.0%", "1.8 times core count"},
            {24.6, "hot", "2.46×", "100.0%", "2.46 times core count"}
          ] do
        doc = strip([], HostLoad.snapshot({load1, 1.0, 1.0}, 10))
        gauge = LazyHTML.query(doc, "##{MachineStrip.dom_id("m", :load, Ontic.Instances.name())}")

        assert gauge |> LazyHTML.query("[data-load=#{band}]") |> LazyHTML.text() =~ figure

        assert LazyHTML.attribute(LazyHTML.query(gauge, "[data-fill]"), "style") == [
                 "width: #{width}"
               ]

        assert Enum.count(LazyHTML.query(gauge, "[data-one]")) == 1

        assert LazyHTML.attribute(gauge, "aria-label") ==
                 ["Show #{Ontic.Instances.name()} load, #{spoken}"]
      end

      doc = strip([], HostLoad.snapshot(nil, 10))
      assert Enum.empty?(LazyHTML.query(doc, "[data-gauge]"))

      assert doc |> LazyHTML.query("[id^='m-load-']") |> LazyHTML.attribute("aria-label") ==
               ["Show #{Ontic.Instances.name()} load, no reading"]
    end

    @tag spec: "ontic.web.shell.req.machine_strip"
    test "a lone machine is no filter, and two out of reach fold into their count" do
      name = Ontic.Instances.name()
      doc = strip([peer("annex", :offline), peer("depot", :offline)], nil)
      assert Enum.empty?(LazyHTML.query(doc, "button##{MachineStrip.dom_id("m", :pick, name)}"))
      assert Enum.any?(LazyHTML.query(doc, "div##{MachineStrip.dom_id("m", :pick, name)}"))
      assert Enum.any?(LazyHTML.query(doc, "button##{MachineStrip.dom_id("m", :load, name)}"))

      away = LazyHTML.query(doc, "#m-offline")
      assert LazyHTML.text(away) =~ "2 offline"
      assert LazyHTML.attribute(away, "title") == ["annex is offline, depot is offline"]

      # A pick goes when its machine does, and when nothing is left to filter.
      assert MachineStrip.keep("annex", [peer("annex", :online)]) == "annex"
      assert MachineStrip.keep(name, [peer("annex", :online)]) == name
      assert MachineStrip.keep("annex", [peer("annex", :offline), peer("depot", :online)]) == nil
      assert MachineStrip.keep(name, [peer("annex", :offline)]) == nil
    end

    @tag spec: "ontic.web.shell.req.machine_strip"
    test "/threads folds the machines into one line that says what needs a look" do
      folded = fn rows, peers ->
        (&MachineStrip.folded/1)
        |> render_component(id: "m", machines: MachineStrip.machines(rows, [], peers, nil))
        |> LazyHTML.from_fragment()
      end

      rows = [row("w", :working, ref: "w"), row("b", :waiting, ref: "b")]
      doc = folded.(rows, [peer("annex", :online), peer("depot", :offline)])
      fold = LazyHTML.query(doc, "details#m-fold:not([open])[data-starts=folded]")
      line = fold |> LazyHTML.query("summary") |> LazyHTML.text() |> String.replace(~r/\s+/, " ")

      assert line =~ "3 machines"
      assert line =~ "1 waiting"
      assert line =~ "1 offline"
      refute line =~ "working"
      refute line =~ "stuck"
      assert Enum.any?(LazyHTML.query(fold, "#m #m-pick-annex"))

      calm = folded.([], [peer("annex", :online)])
      refute calm |> LazyHTML.query("summary") |> LazyHTML.text() =~ ~r/waiting|offline/

      # One machine is one line already.
      lone = folded.(rows, [])
      assert Enum.empty?(LazyHTML.query(lone, "details"))
      assert Enum.any?(LazyHTML.query(lone, "#m"))
    end

    @tag spec: "ontic.web.shell.req.machine_strip"
    test "the sheet reads the averages it was sent and what the agents do" do
      name = Ontic.Instances.name()
      load = HostLoad.snapshot({18.0, 12.5, nil}, 10)

      machines =
        MachineStrip.machines([row("w", :working, ref: "w")], [], [peer("annex", :online)], load)

      doc =
        (&MachineStrip.sheets/1)
        |> render_component(id: "m", machines: machines)
        |> LazyHTML.from_fragment()

      sheet =
        LazyHTML.query(
          doc,
          "##{MachineStrip.dom_id("m", :sheet, name)}[data-state=closed][role=dialog]"
        )

      text = sheet |> LazyHTML.text() |> String.replace(~r/\s+/, " ")

      for words <- [
            "1.80×",
            "Load average",
            "10 logical cores",
            "1 minute 18.00",
            "5 minutes 12.50"
          ],
          do: assert(text =~ words)

      refute text =~ "15 minutes"
      refute text =~ "CPU"
      assert text =~ "1 working · 0 waiting · 0 stuck"

      annex = doc |> LazyHTML.query("#m-sheet-annex") |> LazyHTML.text()
      assert annex =~ "No load reading"
      refute annex =~ "Load average"
    end

    @tag spec: "ontic.web.shell.req.machine_strip"
    test "any machine name gives ids that are unique and safe in a selector" do
      names = [
        "desk.local",
        "desk:main",
        "my desk",
        "my_desk",
        "büro",
        "box",
        "box-load",
        "offline"
      ]

      machines = MachineStrip.machines([], [], Enum.map(names, &peer(&1, :online)), nil)

      [strip, sheets] =
        for part <- [&MachineStrip.strip/1, &MachineStrip.sheets/1],
            do: part |> render_component(id: "m", machines: machines) |> LazyHTML.from_fragment()

      ids = Enum.flat_map([strip, sheets], &LazyHTML.attribute(LazyHTML.query(&1, "[id]"), "id"))
      assert ids == Enum.uniq(ids)
      assert Enum.all?(ids, &(&1 =~ ~r/\A[A-Za-z][A-Za-z0-9_-]*\z/))

      for name <- names do
        gauge = "#" <> MachineStrip.dom_id("m", :load, name)
        sheet = "#" <> MachineStrip.dom_id("m", :sheet, name)
        [click] = strip |> LazyHTML.query(gauge) |> LazyHTML.attribute("phx-click")
        assert [["toggle_attr", %{"to" => ^sheet}]] = Jason.decode!(click)

        panel = LazyHTML.query(sheets, sheet)
        assert LazyHTML.attribute(panel, "data-trigger") == [gauge]
        assert LazyHTML.attribute(panel, "data-anchor") == [gauge]
        assert LazyHTML.text(panel) =~ name
      end
    end

    defp strip(peers, load) do
      (&MachineStrip.strip/1)
      |> render_component(id: "m", machines: MachineStrip.machines([], [], peers, load))
      |> LazyHTML.from_fragment()
    end

    @tag spec: ["ontic.web.shell.req.machine_strip", "ontic.web.shell.req.empty_states"]
    test "a picked machine with no row says so, and Show all machines clears the filter", %{
      conn: conn
    } do
      ToolsHelpers.seed!()
      FleetStub.use_stub!()

      FleetStub.online!(
        "annex",
        Map.merge(FleetStub.snapshot(), %{"agents" => [], "workers" => []})
      )

      for {path, prefix} <- [{"/projects", "rail"}, {"/threads", "threads"}] do
        view = page(conn, path)
        view |> element("##{prefix}-machines-pick-annex") |> render_click()
        assert has_element?(view, "##{prefix}-machine-empty-text", "Nothing recent on annex.")
        refute has_element?(view, "#thread-row-triage-pm")

        view
        |> element("##{prefix}-machine-empty button", "Show all machines")
        |> render_click()

        refute has_element?(view, "##{prefix}-machine-empty")
        refute has_element?(view, "##{prefix}-machines [aria-pressed=true]")
        assert has_element?(view, "#thread-row-triage-pm")
      end
    end

    @tag spec: "ontic.web.shell.req.machine_strip"
    test "a new load reaches the rail and /threads with no read of the rows", %{conn: conn} do
      ToolsHelpers.seed!()
      FleetStub.use_stub!()
      FleetStub.online!("annex", FleetStub.snapshot())
      name = Ontic.Instances.name()

      for {path, prefix} <- [{"/workers", "rail"}, {"/threads", "threads"}] do
        {:ok, view, _html} = live(conn, path)
        render_async(view)
        send(view.pid, {:host_load_changed, HostLoad.snapshot({12.5, 1.0, 1.0}, 10)})
        _ = render(view)

        assert has_element?(
                 view,
                 "##{MachineStrip.dom_id(prefix <> "-machines", :load, name)} [data-load=hot]",
                 "1.25×"
               )

        assert has_element?(
                 view,
                 "##{MachineStrip.dom_id(prefix <> "-machines", :sheet, name)}",
                 "12.50"
               )

        # The gauge is a control of its own, which opens its sheet in the browser.
        refute has_element?(
                 view,
                 "##{MachineStrip.dom_id(prefix <> "-machines", :pick, name)} [data-load]"
               )

        assert has_element?(
                 view,
                 "##{MachineStrip.dom_id(prefix <> "-machines", :load, name)}[phx-click*='toggle_attr'][aria-controls='#{MachineStrip.dom_id(prefix <> "-machines", :sheet, name)}']"
               )

        view
        |> element("##{MachineStrip.dom_id(prefix <> "-machines", :pick, name)}")
        |> render_click()

        assert has_element?(
                 view,
                 "##{MachineStrip.dom_id(prefix <> "-machines", :pick, name)}[aria-pressed=true]"
               )

        view |> element("##{prefix}-machines-pick-annex") |> render_click()
        assert has_element?(view, "##{prefix}-machines-pick-annex[aria-pressed=true]")

        # The filter goes with its machine and stays gone when it is back.
        Ontic.Fleet.Store.update("annex", &%{&1 | status: :offline})
        fleet_read(view)
        refute has_element?(view, "##{prefix}-machines [aria-pressed=true]")
        Ontic.Fleet.Store.update("annex", &%{&1 | status: :online})
        fleet_read(view)
        refute has_element?(view, "##{prefix}-machines [aria-pressed=true]")
      end
    end
  end

  describe "one-click actions" do
    @tag spec: "ontic.web.shell.req.row_triage"
    test "each row offers what it can do" do
      assert RailTriage.for_row(row("a", :idle)) == [:settle, :snooze]
      assert RailTriage.for_row(row("a", :stuck)) == [:dismiss, :retry]
      assert RailTriage.for_row(row("a", :waiting)) == []
      assert RailTriage.for_row(row("a", :working)) == []
      assert RailTriage.for_row(row("w", :working, ref: "w")) == [:stop]
      assert RailTriage.for_row(row("w", :stuck, ref: "w")) == [:dismiss, :retry]
      assert RailTriage.for_row(row("a", :off, tuck: :settled)) == [:unsettle]
      assert RailTriage.for_row(row("a", :off, tuck: :snoozed)) == [:wake]
      assert RailTriage.for_row(row("a", :idle, instance: "annex")) == []

      assert RailTriage.for_row(row("w", :stuck, ref: "w", instance: "annex")) == [
               :dismiss,
               :retry
             ]

      assert RailTriage.for_row(row("w", :off, ref: "w", instance: "annex", offline: true)) == []

      assert RailTriage.parse(%{"do" => "archive", "slug" => "a"}) == nil
    end

    @tag spec: ["ontic.web.shell.req.row_triage", "ontic.web.shell.req.put_away"]
    test "Settle on an agent's chat puts it away with Undo, and Snooze opens the times alone", %{
      conn: conn
    } do
      ToolsHelpers.seed!()
      pm = Agents.get("triage-pm")
      view = page(conn, "/projects")

      view |> element("#thread-row-triage-pm-settle") |> render_click()
      assert Repo.reload!(pm).settled_at
      assert has_element?(view, "#toast-info", "Settled “#{pm.name}”.")
      tick(view)
      refute has_element?(view, "#thread-row-triage-pm")
      assert has_element?(view, "#rail-older-count", "1")

      view |> element("#toast-info-undo[phx-value-agent='#{pm.id}']") |> render_click()
      refute Repo.reload!(pm).settled_at
      tick(view)
      assert has_element?(view, "#rail-quiet #thread-row-triage-pm")
      refute has_element?(view, "#rail-older")

      assert has_element?(
               view,
               "#thread-row-triage-pm-snooze[data-row-menu='thread-row-triage-pm'][data-menu-page=snooze]"
             )

      view
      |> with_target("#rail")
      |> render_hook("ctx_open", %{
        "row" => "thread-row-triage-pm",
        "opener" => "thread-row-triage-pm-snooze",
        "page" => "snooze",
        "x" => 200,
        "y" => 300,
        "up" => 270
      })

      assert has_element?(view, "#rail-ctx-menu[data-opener='thread-row-triage-pm-snooze']")
      refute has_element?(view, "#rail-ctx-settle")
      view |> element("#rail-ctx-tomorrow") |> render_click()
      assert Repo.reload!(pm).snoozed_until
      tick(view)
      assert has_element?(view, "#rail-snoozed-count", "1")
      view |> element("#rail-snoozed-toggle") |> render_click()
      assert has_element?(view, "#rail-snoozed-rows #thread-row-triage-pm", "Snoozed until")
      view |> element("#thread-row-triage-pm-wake") |> render_click()
      refute Repo.reload!(pm).snoozed_until
    end

    @tag spec: "ontic.web.shell.req.row_triage"
    test "Settle on the open agent's chat lands on Home, and Undo goes back", %{conn: conn} do
      ToolsHelpers.seed!()
      view = page(conn, "/chat/triage-pm")
      view |> element("#thread-row-triage-pm-settle") |> render_click()
      assert_patch(view, "/")
      view |> element("#toast-info-undo[phx-value-to='/chat/triage-pm']") |> render_click()
      assert_redirect(view, "/chat/triage-pm")
      refute Agents.get("triage-pm").settled_at
    end

    @tag spec: ["ontic.web.shell.req.row_triage", "ontic.web.threads.req.settle_snooze"]
    test "Dismiss clears a stuck thread until it gets stuck again", %{conn: conn} do
      s = ToolsHelpers.seed!()
      {:ok, thread} = Threads.create(s.triage, %{title: "Fix login"}, by: :owner)

      session =
        ToolsHelpers.session!(s.pm, %{
          thread_id: thread.id,
          status: :ended,
          end_reason: :crashed,
          ended_at: ago(1)
        })

      view = page(conn, "/projects")
      assert has_element?(view, "#rail-needs-you #thread-row-#{thread.id}")
      assert has_element?(view, "#thread-row-#{thread.id}-retry[phx-click*='#{session.id}']")
      view |> element("#thread-row-#{thread.id}-dismiss") |> render_click()
      assert has_element?(view, "#toast-info", "Dismissed “Fix login”.")
      tick(view)
      refute has_element?(view, "#thread-row-#{thread.id}")
      assert Presence.tucked_counts().settled_count == 1

      Repo.update_all(from(x in Sessions.Session, where: x.id == ^session.id),
        set: [ended_at: DateTime.add(DateTime.utc_now(), 60)]
      )

      assert Enum.any?(Presence.threads(Agents.list()), &(&1.slug == thread.id))
    end

    @tag spec: "ontic.web.shell.req.row_triage"
    test "a running worker offers Stop, and a peer out of reach says so in words", %{conn: conn} do
      s = ToolsHelpers.seed!()
      ToolsHelpers.session!(s.worker, %{kind: :worker, ticket_ref: "bw-run"})
      view = page(conn, "/projects")
      assert has_element?(view, "#rail-working #thread-row-bw-run-stop[phx-click*=triage]")
      refute has_element?(view, "#thread-row-bw-run-dismiss")

      assert {:error, text} = RailTriage.run(:stop, "bw-far", "nowhere")
      assert text =~ "nowhere"
    end

    @tag spec: ["ontic.web.shell.req.row_triage", "ontic.workers.remote_operator"]
    test "Dismiss on another machine never asks it to stop, even when its release has no dismiss" do
      test = self()
      FleetStub.use_stub!()

      FleetStub.online!("annex", FleetStub.snapshot(), fn conn ->
        send(test, {:posted, conn.request_path})

        case conn.request_path do
          "/peer/v1/operator/workers/dismiss" -> Req.Test.json(conn, %{"status" => "dismissed"})
          _other -> Plug.Conn.send_resp(conn, 404, "")
        end
      end)

      assert {:info, "Dismissed bw-e1 on annex." <> _} =
               RailTriage.run(:dismiss, "bw-e1", "annex")

      assert_received {:posted, "/peer/v1/operator/workers/dismiss"}

      FleetStub.serve(&FleetStub.snapshot_json(&1, FleetStub.snapshot()), fn conn ->
        send(test, {:posted, conn.request_path})
        Plug.Conn.send_resp(conn, 404, "")
      end)

      assert {:error, "annex is updating" <> _} = RailTriage.run(:dismiss, "bw-e1", "annex")
      assert_received {:posted, "/peer/v1/operator/workers/dismiss"}
      refute_received {:posted, "/peer/v1/operator/workers/stop"}
    end

    @tag spec: "ontic.web.shell.req.row_triage"
    test "a second click on a row does nothing while its first is in flight", %{conn: conn} do
      test = self()
      ToolsHelpers.seed!()
      FleetStub.use_stub!()

      FleetStub.online!("annex", FleetStub.snapshot(), fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test, {:posted, Jason.decode!(body)["ticket_ref"], self()})

        receive do
          :answer -> Req.Test.json(conn, %{"status" => "starting"})
        end
      end)

      for {path, target} <- [{"/projects", "#rail"}, {"/threads", nil}] do
        view = page(conn, path)
        on = if target, do: with_target(view, target), else: view

        click = fn slug, verb ->
          render_hook(on, "triage", %{"do" => verb, "slug" => slug, "instance" => "annex"})
        end

        click.("bw-1", "retry")
        assert_receive {:posted, "bw-1", first}, 2_000
        click.("bw-1", "retry")
        click.("bw-1", "dismiss")
        # Another row is free to act.
        click.("bw-2", "retry")
        assert_receive {:posted, "bw-2", second}, 2_000
        refute_received {:posted, "bw-1", _again}

        Enum.each([first, second], &send(&1, :answer))
        render_async(view, 2_000)
        click.("bw-1", "retry")
        assert_receive {:posted, "bw-1", third}, 2_000
        send(third, :answer)
        render_async(view, 2_000)
        refute_received {:posted, _slug, _pid}
      end
    end
  end

  # Plays the armed 200 ms read of the fleet.
  defp fleet_read(view) do
    send(view.pid, {:fleet_changed, "annex", :status})
    {token, _timer} = :sys.get_state(view.pid).socket.private[:ontic_fleet]
    send(view.pid, {:shell_fleet, token})
    _ = :sys.get_state(view.pid)
    render(view)
  end

  defp page(conn, path) do
    {:ok, view, _html} = live(conn, path)

    assert Ontic.RuntimeCase.eventually(
             fn -> :sys.get_state(view.pid).socket.assigns[:loading_history] == nil end,
             2_000
           )

    view
  end

  # Plays the armed 200 ms read of the rows.
  defp tick(view) do
    _ = render(view)

    with {token, _timer} <- :sys.get_state(view.pid).socket.private[:ontic_threads],
         do: send(view.pid, {:shell_threads, token})

    _ = :sys.get_state(view.pid)
    render(view)
  end
end
