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
  alias OnticWeb.{MachineStrip, RailList, RailPeers, RailRows, RailTriage}
  alias OnticWeb.ThreadLive.Act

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

  defp peer_rows(agents, open \\ nil), do: RailPeers.peer_rows(agents, [], :all, open)

  defp list(sections, opts \\ []) do
    sections = for {key, _} <- OnticWeb.Live.Shell.groups(), do: {key, sections[key] || []}
    RailList.list(sections, Keyword.put_new(opts, :index, Ontic.ThreadGroups.empty()))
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
    test "Needs you holds questions, then what is stuck, then replies, and old threads wait aside" do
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

      # What is stuck never ages out.
      assert ["asks" | rest] = slugs(list.needs)
      assert Enum.sort(Enum.take(rest, 2)) == ~w(crashed stale)
      assert Enum.drop(rest, 2) == ~w(unread)
      assert [%{key: "recent", label: "Recent"} = recent] = list.days
      assert slugs(list.pins) == ["pinned"]
      assert Enum.sort(slugs(recent)) == ~w(builds fresh open rests runs)
      assert slugs(list.aside) == ~w(old)

      # All puts every row back in the list, by day.
      all = list(sections, open: "open", view: :all)
      assert all.aside == []
      assert "stale" in slugs(all.needs)
      assert slugs(all.pins) == ["pinned"]
      assert Enum.map(all.days, & &1.key) == ["today"]
    end

    @tag spec: ["ontic.web.shell.req.inbox", "ontic.web.shell.req.thread_groups"]
    test "a group with one row in the list draws as that row, in the row's own section" do
      sections = %{
        "quiet" => [row("a", :off), row("b", :off)],
        "working" => [row("c", :working), row("d", :working)]
      }

      list = list(sections, index: grouped(pair: ["a", "d"], lone: ["c"]))
      assert [recent] = list.days
      assert Enum.sort(slugs(recent)) == Enum.sort(["b", "c", {:pair, ["d", "a"]}])
    end

    # What `Shell.threads/0` says of where a row stands.
    defp child(slug, up, attrs \\ []) do
      attrs = Map.new(attrs)

      place =
        Map.merge(%{key: "thread:" <> slug, up: [up], by_agent?: true}, attrs[:place] || %{})

      slug
      |> row(attrs[:presence] || :working, attrs)
      |> Map.merge(%{place: place, theirs?: false})
    end

    defp lead(slug, attrs \\ []) do
      place = %{key: "thread:" <> slug, up: [], lead?: true}
      slug |> row(:idle, attrs) |> Map.merge(%{place: place, project_slug: "harbor"})
    end

    defp block(row, opts \\ []) do
      (&RailRows.thread_block/1)
      |> render_component([row: row, link: &[navigate: &1]] ++ opts)
      |> LazyHTML.from_fragment()
    end

    defp ids(doc, selector), do: doc |> LazyHTML.query(selector) |> LazyHTML.attribute("id")

    @tag spec: ["ontic.web.shell.req.rail_tree", "ontic.web.shell.req.worker_count"]
    test "a lead counts what works below it, and only unfolding draws it" do
      helpers = [
        %{slug: "h1", presence: :working, label: "Helper", mark: :template, path: "/chat/h1"}
      ]

      rows = [
        lead("lead", done: %{day: 6, parts: [0, 0, 1, 0, 0, 0, 4, 1]}),
        child("a", "thread:lead", helpers: helpers),
        child("b", "thread:a"),
        child("c", "thread:b"),
        child("asks", "thread:lead", presence: :waiting, count: 1)
      ]

      sections = Enum.group_by(rows, &if(&1.slug == "asks", do: "needs-you", else: "quiet"))
      list = list(sections)

      # The question stands in Needs you and says whose it is, so it does not count below.
      assert [{:row, %{slug: "asks", from: "lead"}}] = list.needs.entries
      assert [%{entries: [{:row, lead}]}] = list.days
      assert lead.active == %{threads: 3, workers: 0, helpers: 1}

      folded = block(lead)
      assert ids(folded, "a[data-thread-row]") == ["thread-row-lead"]

      assert [button] =
               LazyHTML.query(folded, "#tree-count-thread-row-lead")
               |> LazyHTML.attribute("aria-label")

      assert button == "Show 4 running under lead: 3 threads, 1 helper"

      [classes] =
        folded |> LazyHTML.query("#tree-count-thread-row-lead") |> LazyHTML.attribute("class")

      assert "max-desk:min-h-(--o-hit)" in String.split(classes)
      assert "max-desk:min-w-(--o-hit)" in String.split(classes)
      refute "min-h-0!" in String.split(classes)

      assert ["6 finished in the last 24 hours. Steady."] =
               folded |> LazyHTML.query("[data-skyline]") |> LazyHTML.attribute("aria-label")

      # Its own ring says what it does itself, which is nothing.
      assert ids(folded, "#thread-row-lead[data-presence=idle]") != []

      open = block(lead, unfolded: MapSet.new(["thread:lead", "thread:a", "thread:b"]))

      assert ids(open, "a[data-thread-row]") ==
               ~w(thread-row-lead thread-row-a thread-row-h1 thread-row-b thread-row-c)

      # The indent stops at the second step.
      level = &(open |> LazyHTML.query("#thread-row-#{&1}") |> LazyHTML.attribute("data-level"))
      assert {level.("a"), level.("b"), level.("c")} == {["1"], ["2"], ["3"]}

      assert Enum.count(LazyHTML.query(open, "#thread-row-b.pl-14\\!, #thread-row-c.pl-14\\!")) ==
               2
    end

    @tag spec: "ontic.web.shell.req.rail_trees"
    test "a folded tree still draws the open thread, at any depth, and nothing else" do
      rows = [
        lead("lead"),
        child("a", "thread:lead"),
        child("b", "thread:a"),
        child("c", "thread:a")
      ]

      %{days: [%{entries: [{:row, lead}]}]} = list(%{"quiet" => rows}, open: "b")

      below = fn doc, slug ->
        doc
        |> LazyHTML.query("#thread-row-#{slug} + .o-row-fold")
        |> LazyHTML.attribute("data-below")
        |> Enum.flat_map(&Jason.decode!/1)
        |> Enum.sort()
      end

      # A folded row speaks for the drafts of all that is out of sight below it, an unfolded
      # one for none that shows.
      assert below.(block(lead), "lead") == ~w(a b c)
      half = block(lead, unfolded: MapSet.new(["thread:lead"]))
      assert {below.(half, "lead"), below.(half, "a")} == {[], ~w(b c)}

      doc = block(lead, open: "b")
      assert ids(doc, "a[data-thread-row]") == ~w(thread-row-lead thread-row-b)
      assert ids(doc, "[aria-current=page]") == ["thread-row-b"]
    end

    @tag spec: "ontic.web.shell.req.rail_tree"
    test "a pinned lead stands on top once, with its tree, however long it is idle" do
      old = ago(400)
      place = %{key: "chat:1", lead?: true}

      attrs = [last_active_at: old, created_at: old, place: place, repo_project?: true]
      pm = row("pm", :off, [pinned?: true] ++ attrs)
      mine = for n <- 1..30, do: row("mine#{n}", :idle, place: %{key: "thread:mine#{n}"})
      rows = %{"quiet" => mine ++ [child("opened", "chat:1"), pm]}

      for opts <- [[], [view: :all], [mode: "fixed"]] do
        list = list(rows, opts)
        rest = Enum.flat_map(list.days, & &1.entries)
        assert [{:row, %{slug: "pm"} = first}] = list.pins.entries
        assert Enum.map(first.branch.shown, & &1.slug) == ["opened"]
        refute Enum.any?(rest, &(elem(&1, 1).slug in ["pm", "opened"]))
        assert list.aside == []
      end
    end

    @tag spec: "ontic.web.shell.req.thread_pins"
    test "pins stand in the order they were made, five and then the rest behind one line" do
      pin = fn slug, hours, presence, attrs ->
        row(slug, presence, [pinned?: true, pinned_at: ago(hours)] ++ attrs)
      end

      pins =
        for {slug, hours} <- [{"d", 4}, {"a", 7}, {"c", 5}, {"b", 6}, {"e", 3}],
            do: pin.(slug, hours, :working, [])

      more = [
        pin.("f", 2, :off, []),
        pin.("open", 2, :off, []),
        pin.("g", 1, :off, [])
      ]

      asks = pin.("asks", 0, :waiting, count: 1)
      sections = %{"needs-you" => [asks], "quiet" => pins ++ more ++ [row("mine", :idle)]}

      for opts <- [[], [view: :all], [mode: "fixed"]] do
        list = list(sections, [open: "open"] ++ opts)
        assert slugs(list.pins) == ~w(a b c d e open asks)
        assert list.pins.more == 2
        assert Enum.flat_map(list.days, &slugs/1) == ["mine"]
        # What asks for them counts on top, and stands nowhere twice.
        assert list.needs == nil
      end

      all = list(sections, open: "open", pins?: true)
      assert Enum.sort(slugs(all.pins)) == ~w(a asks b c d e f g open)
      assert all.pins.more == 0
      # One more takes no line of its own.
      assert %{more: 0, entries: six} = list(%{"quiet" => pins ++ [hd(more)]}).pins
      assert length(six) == 6
    end

    @tag spec: ["ontic.web.shell.req.thread_pins", "ontic.web.shell.req.rail_tree"]
    test "a pinned row leaves a thin line where it stood and says who started it" do
      juniper = row("juniper", :idle, label: "Juniper", place: %{key: "thread:juniper"})

      checks =
        "checks"
        |> child("thread:juniper", presence: :working, pinned?: true, pinned_at: ago(1))
        |> Map.merge(%{starter_name: "Juniper", handle: "dex"})

      checks = Map.update!(checks, :place, &Map.put(&1, :opened_by, "thread:juniper"))
      list = list(%{"quiet" => [juniper, checks]})

      assert [{:row, %{slug: "checks", by: by}}] = list.pins.entries
      assert by.name == "Juniper"
      assert by.path == "/chat/juniper"

      assert [{:row, juniper}] = Enum.flat_map(list.days, & &1.entries)
      # It is seen among the pins, so the parent does not count it, and keeps its fold.
      assert juniper.active.threads == 0
      doc = block(juniper, unfolded: MapSet.new(["thread:juniper"]))
      assert ids(doc, "[data-pin-of='thread-row-checks']") == ["pin-of-thread-row-checks"]
      assert doc |> LazyHTML.query("[data-pin-of]") |> LazyHTML.text() =~ "@dex "
      assert ids(doc, "a[data-thread-row]") == ["thread-row-juniper"]

      # Its starter is gone: the last name as text. Under a lead by default: no name.
      gone = put_in(checks, [:place, :opened_by], nil)

      assert [{:row, %{by: %{name: "Juniper", path: nil}}}] =
               list(%{"quiet" => [gone]}).pins.entries

      plain = Map.delete(gone, :starter_name)
      assert [{:row, %{by: nil}}] = list(%{"quiet" => [juniper, plain]}).pins.entries
    end

    @tag spec: "ontic.web.shell.req.rail_tree"
    test "a thread opened from a project manager's own chat stands under that chat" do
      pm = "pm" |> row(:idle) |> Map.put(:place, %{key: "chat:1", lead?: true})
      mine = for n <- 1..18, do: row("mine#{n}", :off, place: %{key: "thread:mine#{n}"})
      list = list(%{"quiet" => [pm, child("opened", "chat:1") | mine]}, view: :all, all?: true)
      tops = Enum.flat_map(list.days, &slugs/1)
      assert Enum.sort(tops) == Enum.sort(["pm" | Enum.map(mine, & &1.slug)])

      {:row, pm} =
        list.days |> Enum.flat_map(& &1.entries) |> Enum.find(&(elem(&1, 1).slug == "pm"))

      assert Enum.map(pm.branch.shown, & &1.slug) == ["opened"]
    end

    @tag spec: "ontic.web.shell.req.rail_tree"
    test "without a lead's row a project holds what agents started, and only that" do
      home = %{
        key: "project:docs",
        slug: "project:docs",
        label: "Docs",
        path: "/projects/docs",
        project_row?: true,
        presence: :off,
        ref: nil,
        helpers: []
      }

      place = &%{key: "thread:" <> &1, up: [], by_agent?: true, leads: ["chat:pm"], home: home}
      orphan = Map.put(child("orphan", "x"), :place, place.("orphan"))
      asks = Map.merge(child("asks", "x", presence: :waiting, count: 1), %{place: place.("asks")})
      # The owner's own, one from an older Ontic, and one whose opener has a row.
      mine = row("mine", :idle, place: %{place.("mine") | by_agent?: false}, theirs?: true)
      unknown = row("unknown", :idle)
      opened = Map.put(child("opened", "x"), :place, %{place.("opened") | up: ["thread:mine"]})
      quiet = [orphan, mine, unknown, opened]
      # Its row stands last whenever an agent starts something there.
      late = Map.put(orphan, :created_at, DateTime.add(DateTime.utc_now(), 60))
      assert [%{entries: entries}] = list(%{"quiet" => [late, mine, unknown]}).days
      assert {:row, %{slug: "project:docs"}} = List.last(entries)

      list = list(%{"needs-you" => [asks], "quiet" => quiet})
      assert [{:row, %{slug: "asks", from: "Docs"}}] = list.needs.entries
      rows = for {:row, row} <- hd(list.days).entries, into: %{}, do: {row.slug, row}
      assert rows |> Map.keys() |> Enum.sort() == ~w(mine project:docs unknown)
      assert Enum.map(rows["project:docs"].branch.shown, & &1.slug) == ["orphan"]
      assert Enum.map(rows["mine"].branch.shown, & &1.slug) == ["opened"]

      doc = block(rows["project:docs"])
      assert ids(doc, "a[href='/projects/docs']") == ["tree-project-docs"]

      assert ids(doc, "#tree-fold-tree-project-docs, #tree-count-tree-project-docs") |> length() ==
               2

      # Last in the list, it never waits behind Show more while something works below it.
      for presence <- [:idle, :working] do
        many = for n <- 1..40, do: row("q#{n}", presence)
        long = list(%{"quiet" => [orphan | many]})
        assert long.more > 0
        assert List.last(slugs(hd(long.days))) == "project:docs"
      end

      # The lead has a row again: the thread goes under it, and the project's row is gone.
      pm = "pm" |> row(:idle) |> Map.put(:place, %{key: "chat:pm", lead?: true})
      list = list(%{"quiet" => [pm | quiet]})
      assert list.days |> hd() |> slugs() |> Enum.sort() == ~w(mine pm unknown)
    end

    @tag spec: "ontic.web.shell.req.rail_trees"
    test "a project's row grows old with its threads and keeps them in reach" do
      home = %{key: "project:docs", slug: "project:docs", label: "Docs", path: "/projects/docs"}
      home = Map.merge(home, %{project_row?: true, presence: :off, ref: nil, helpers: []})
      place = %{key: "thread:x", up: [], home: home}
      old = child("x", "gone", presence: :off, last_active_at: ago(24 * 30), place: place)

      list = list(%{"quiet" => [Map.put(old, :place, Map.put(old.place, :up, []))]})
      assert list.days == []
      assert [{:row, %{slug: "project:docs"} = docs}] = list.aside
      assert Enum.map(docs.branch.finished, & &1.slug) == ["x"]
    end

    @tag spec: "ontic.web.shell.req.federated_views"
    test "another machine's thread goes to the project's lead, not to every chat of the project" do
      lead = lead("lead")
      pm = row("pm", :idle, project_slug: "harbor", place: %{key: "chat:pm"})

      peers =
        peer_rows([
          peer_agent("annex", "far", :working,
            peer_key: "thread:far",
            project_slug: "harbor",
            started_by: :agent,
            completed_24h: 3
          )
        ])

      list = list(%{"quiet" => [lead, pm]}, peers: peers)
      rows = for {:row, row} <- hd(list.days).entries, into: %{}, do: {row.slug, row}
      assert [%{slug: "peer:annex--far"} = far] = rows["lead"].under
      assert rows["pm"].under == []

      # That machine counts every domain, so a focus shows no number of its own.
      assert far.done == %{day: 3, parts: nil}
      assert [%{entries: [{:row, row}]}] = list(%{}, peers: peers, focus: :work).days
      assert row[:done] == nil
    end

    @tag spec: "ontic.web.shell.req.attention_flow"
    test "a thread that works never needs them, and its reply does once the turn ends" do
      reply = [unread?: true, theirs?: true]

      rows = [
        row("works", :working, reply),
        row("done", :idle, reply),
        row("agents", :idle, unread?: true, theirs?: false)
      ]

      asks = [row("asks", :waiting, [count: 1] ++ reply), row("broke", :stuck, reply)]

      peers =
        peer_rows([
          peer_agent("annex", "far-works", :working, unread_reply?: true),
          peer_agent("annex", "far-done", :idle, unread_reply?: true),
          # An agent started it and the owner never wrote there, or its Ontic is older.
          peer_agent("annex", "far-agents", :idle, started_by: :agent, unread_reply?: false),
          peer_agent("annex", "far-older", :idle, unread_reply?: nil)
        ])

      for opts <- [[], [view: :all], [mode: "fixed"]] do
        list = list(%{"quiet" => rows, "needs-you" => asks}, [peers: peers] ++ opts)

        assert Enum.sort(slugs(list.needs)) ==
                 ~w(asks broke done peer:annex--far-done)
      end

      shown = %{"quiet" => rows} |> list() |> Map.fetch!(:days) |> hd()
      assert Enum.sort(slugs(shown)) == ~w(agents works)
      assert Enum.any?(shown.entries, &match?({:row, %{slug: "works", unread?: true}}, &1))
    end

    @tag spec: "ontic.web.shell.req.attention_flow"
    test "a worker's reply under a parent stays there while it works" do
      child =
        &(child("child", "thread:lead", presence: &1, unread?: true) |> Map.put(:theirs?, true))

      assert list(%{"quiet" => [lead("lead"), child.(:working)]}).needs == nil
      assert slugs(list(%{"quiet" => [lead("lead"), child.(:idle)]}).needs) == ["child"]
    end

    @tag spec: ["ontic.web.shell.req.attention_flow", "ontic.web.shell.req.inbox_recency"]
    test "a reply in a thread that ended before the window waits in Older, with its dot" do
      old = [unread?: true, theirs?: true, last_active_at: ago(72)]

      rows = [
        row("ended", :off, old),
        row("lives", :idle, old),
        row("pinned", :off, [pinned?: true] ++ old),
        row("open", :off, old),
        row("fresh", :off, unread?: true, theirs?: true)
      ]

      sections = %{"quiet" => rows, "needs-you" => [row("asks", :waiting, [count: 1] ++ old)]}

      list = list(sections, open: "open")
      assert Enum.sort(slugs(list.needs)) == ~w(asks fresh lives)
      assert slugs(list.pins) == ["pinned"]
      assert [{:row, %{slug: "ended", unread?: true}}] = list.aside
      # Opened, it stands in Recent.
      assert Enum.flat_map(list.days, &slugs/1) == ["open"]

      # All keeps it among the quiet ones too.
      refute "ended" in slugs(list(sections, view: :all).needs)
    end

    @tag spec: ["ontic.web.shell.req.attention_flow", "ontic.web.shell.req.inbox_recency"]
    test "an agent's own chat ages like a thread, here and on a linked machine, open or not" do
      old = ago(24 * 11)

      for kind <- ~w(chat thread) do
        here = &row("here", &1, unread?: true, theirs?: true, last_active_at: old)

        there = fn presence, attrs ->
          agent = [peer_key: kind <> ":there", unread_reply?: true, last_active_at: old] ++ attrs
          peer_rows([peer_agent("annex", "there", presence, agent)])
        end

        # Opening it draws it as the rail does then: no dot, and what it was before.
        opened = &Map.merge(&1, %{unread?: false, was_unread?: true})

        list = list(%{"quiet" => [here.(:off)]}, peers: there.(:off, []))
        assert list.needs == nil
        assert Enum.sort(slugs(list.aside)) == ~w(here peer:annex--there)

        for {rows, peers, open} <- [
              {[opened.(here.(:off))], [], "here"},
              {[], Enum.map(there.(:off, []), opened), "peer:annex--there"}
            ] do
          list = list(%{"quiet" => rows}, peers: peers, open: open)
          assert list.needs == nil
          assert Enum.flat_map(list.days, &slugs/1) == [open]
        end

        # One that rests with its reply unread keeps its place while it is open.
        idle = Enum.map(there.(:idle, []), opened)
        assert slugs(list(%{}, peers: idle, open: "peer:annex--there").needs) == [hd(idle).slug]

        # What waits on them or is stuck stays, however old.
        for presence <- [:waiting, :stuck] do
          list = list(%{"needs-you" => [here.(presence)]}, peers: there.(presence, []))
          assert Enum.sort(slugs(list.needs)) == ~w(here peer:annex--there)
        end
      end
    end

    @tag spec: "ontic.web.shell.req.mark_replies"
    test "the button names what stands in Needs you only for a reply" do
      at = ago(1)
      reply = [unread?: true, theirs?: true, finished_at: at]

      sections = %{
        "needs-you" => [row("asks", :waiting, [count: 1] ++ reply), row("stuck", :stuck, reply)],
        "quiet" => [row("read", :off), row("one", :off, reply), row("works", :working, reply)]
      }

      peers =
        peer_rows([
          peer_agent("annex", "far", :idle, unread_reply?: true, last_active_at: at),
          peer_agent("annex", "far-asks", :waiting, waiting: 1, unread_reply?: true)
        ])

      list = list(sections, peers: peers)

      assert Enum.sort_by(list.needs.replies, & &1.slug) == [
               %{slug: "far", instance: "annex", at: at},
               %{slug: "one", instance: nil, at: at}
             ]

      # Nothing is read on a machine whose rows the filter hides.
      assert [%{slug: "far"}] = list(sections, peers: peers, machine: "annex").needs.replies
    end

    @tag spec: "ontic.web.shell.req.rail_trees"
    test "a child whose session ended stays two days after they wrote, then waits behind a count" do
      off = &child(&1, "thread:lead", [presence: :off] ++ &2)

      rows = [
        lead("lead"),
        off.("wrote", owner_last_wrote_at: ago(5)),
        off.("long", owner_last_wrote_at: ago(60)),
        off.("agents", last_active_at: ago(1))
      ]

      assert [%{entries: [{:row, lead}]}] = list(%{"quiet" => rows}).days
      assert Enum.map(lead.branch.shown, & &1.slug) == ["wrote"]
      assert Enum.sort(Enum.map(lead.branch.finished, & &1.slug)) == ~w(agents long)
    end

    @tag spec: ["ontic.web.shell.req.worker_count", "ontic.web.shell.req.federated_views"]
    test "another machine's helpers stand under their thread, and the count is of those rows" do
      agent = &peer_agent("annex", &1, &2, [peer_key: "thread:" <> &1] ++ &3)

      helper = fn id, presence ->
        %{
          key: "annex--" <> id,
          id: id,
          title: "Reads " <> id,
          label: "Helper",
          harness: :codex,
          runs: nil,
          presence: presence,
          council: nil
        }
      end

      agents = [
        agent.("top", :idle, helpers: [helper.("h1", :working)]),
        agent.("child", :working, helpers: [helper.("h2", :waiting)], parent_slug: "top")
      ]

      for focus <- [:all, :work] do
        assert [%{entries: [{:row, top}]}] =
                 list(%{}, peers: peer_rows(agents), focus: focus).days

        assert top.active == %{threads: 1, workers: 0, helpers: 2}
        assert [%{active: %{helpers: 1}} = child] = top.under

        folded = block(top, unfolded: MapSet.new())

        assert folded
               |> LazyHTML.query("button#tree-count-peer-thread-annex--top")
               |> Enum.count() == 1

        assert folded |> LazyHTML.query("[data-helper-row]") |> Enum.count() == 0

        # Unfolded, there are as many rows as it counts, and a helper's opens its thread there.
        unfolded = block(top, unfolded: MapSet.new([top.key, child.key]))

        assert unfolded
               |> LazyHTML.query("#tree-rows-peer-thread-annex--top [data-thread-row]")
               |> Enum.count() == 3

        assert unfolded |> LazyHTML.query("[data-helper-row]") |> LazyHTML.attribute("href") ==
                 ["/instances/annex/chat/h1", "/instances/annex/chat/h2"]
      end

      # A machine out of reach runs nothing it can say.
      down = for agent <- agents, do: Map.put(agent, :down, true)
      assert [%{entries: [{:row, top}]}] = list(%{}, peers: peer_rows(down)).days
      assert OnticWeb.RailTree.active_count(top) == 0
    end

    @tag spec: ["ontic.web.shell.req.rail_tree", "ontic.web.shell.req.worker_count"]
    test "a worker started on another machine stands under its starter here" do
      keys = ~w(annex:worker:ev-1 annex:worker:ev-2)
      lead = Map.put(lead("lead"), :away_workers, keys)
      worker = peer_agent("annex", "ev-1", :working, ref: "ev-1", peer_key: "worker:ev-1")

      assert [%{entries: [{:row, lead}]}] =
               list(%{"quiet" => [lead]}, peers: peer_rows([worker])).days

      # The second has no row yet, so it does not count yet.
      assert Enum.map(lead.under, & &1.slug) == ["peer:annex--ev-1"]
      assert lead.active == %{threads: 0, workers: 1, helpers: 0}
    end

    @tag spec: ["ontic.web.shell.req.linked_starters", "ontic.web.shell.req.rail_tree"]
    test "a worker here stands under the conversation on another machine that started it" do
      key = "thread:" <> Ecto.UUID.generate()

      lead = peer_agent("annex", "lead", :idle, peer_key: key)

      worker = fn presence ->
        by = %{machine: "annex", conversation: key, session: nil}
        place = %{key: "worker:ev-1", up: [], started_there: by}
        "ev-1" |> row(presence, ref: "ev-1") |> Map.put(:place, place)
      end

      assert [%{entries: [{:row, top}]}] =
               list(%{"working" => [worker.(:working)]}, peers: peer_rows([lead])).days

      assert {top.slug, Enum.map(top.under, & &1.slug)} == {"peer:annex--lead", ["ev-1"]}
      assert top.active == %{threads: 0, workers: 1, helpers: 0}

      # Under a row of another machine it names its own.
      drawn = block(top, unfolded: MapSet.new([top.key]))

      assert drawn |> LazyHTML.query("#thread-row-ev-1") |> LazyHTML.text() =~
               OnticWeb.ShellComponents.instance_name()

      # One that waits or is stuck stays in sight, on top.
      for presence <- [:waiting, :stuck] do
        list = list(%{"needs-you" => [worker.(presence)]}, peers: peer_rows([lead]))
        assert slugs(list.needs) == ["ev-1"]
      end

      # Without a row of that conversation here it stands alone.
      other = %{lead | peer_key: "thread:" <> Ecto.UUID.generate()}
      sections = %{"working" => [worker.(:working)]}
      assert [recent] = list(sections, peers: peer_rows([other])).days
      assert Enum.sort(slugs(recent)) == ["ev-1", "peer:annex--lead"]
      assert [%{entries: [{:row, %{slug: "ev-1"}}]}] = list(sections).days
    end

    @tag spec: "ontic.web.project.req.threads"
    test "a project's page counts what works below a thread and lists that one first" do
      busy = row("busy", :idle, last_active_at: ago(30), place: %{key: "thread:busy"})
      quiet = row("rests", :idle, place: %{key: "thread:rests"})
      groups = %{"quiet" => [quiet, busy], "working" => [child("below", "thread:busy")]}
      open = [%{id: "rests"}, %{id: "busy"}]
      rows = OnticWeb.ProjectComponents.thread_rows(open, groups, [], nil)
      assert Enum.map(rows, &{&1.slug, &1.active.threads}) == [{"busy", 1}, {"rests", 0}]
    end

    @tag spec: "ontic.web.shell.req.rail_days"
    test "no agent's turn moves a row: the owner's last word orders it and gives its day" do
      quiet = [
        row("a", :working, owner_last_wrote_at: ago(72), last_active_at: ago(0)),
        row("b", :off, owner_last_wrote_at: ago(26), last_active_at: ago(20)),
        row("c", :off, owner_last_wrote_at: ago(30), last_active_at: ago(1))
      ]

      assert [%{key: "recent"} = recent] = list(%{"quiet" => quiet}).days
      assert slugs(recent) == ~w(b c a)
      # Each says the time it is sorted by, not when an agent last did something.
      assert Enum.map(recent.entries, fn {:row, row} -> row.shown_at end) ==
               Enum.map(["b", "c", "a"], fn slug ->
                 Enum.find(quiet, &(&1.slug == slug)).owner_last_wrote_at
               end)

      all = list(%{"quiet" => quiet}, view: :all)
      assert List.last(all.days).key == "earlier"
      assert "a" in slugs(List.last(all.days))
    end

    @tag spec: "ontic.web.shell.req.rail_tree"
    test "three stuck for one reason stand as one line that dismisses them all" do
      stuck = fn slug, why -> row(slug, :stuck, why: why, ref: slug) end
      rows = [stuck.("a", "crashed") | for(n <- 1..3, do: stuck.("q#{n}", "quota ran out"))]
      assert entries = list(%{"needs-you" => rows}).needs.entries

      assert [{:failures, %{why: "quota ran out", rows: same}}] =
               Enum.filter(entries, &(elem(&1, 0) == :failures))

      assert length(same) == 3

      # Folded, the line still draws the open thread and the row it stands under.
      under = child("under", "thread:q1", presence: :idle)
      rows = for row <- rows, do: Map.put(row, :place, %{key: "thread:" <> row.slug})

      for {open, drawn} <- [
            {"under", ~w(thread-row-q1 thread-row-under)},
            {"q2", ~w(thread-row-q2)},
            {"a", []}
          ] do
        needs = list(%{"needs-you" => rows, "quiet" => [under]}, open: open).needs
        assert {:failures, line} = Enum.find(needs.entries, &(elem(&1, 0) == :failures))
        assert length(line.rows) == 3

        doc =
          (&RailRows.entry/1)
          |> render_component(entry: {:failures, line}, open: open, link: &[navigate: &1])
          |> LazyHTML.from_fragment()

        assert ids(doc, "a[data-thread-row]") == drawn
      end

      doc =
        (&RailRows.entry/1)
        |> render_component(
          entry: {:failures, %{why: "quota ran out", rows: same}},
          link: &[navigate: &1]
        )
        |> LazyHTML.from_fragment()

      assert LazyHTML.text(doc) =~ "3 stuck, quota ran out"
      assert ids(doc, "[phx-click*=dismiss_all]") == ["failures-quota-ran-out-dismiss"]
    end

    @tag spec: "ontic.web.shell.req.machine_strip"
    test "a picked machine keeps its own rows, and the open thread of another one stands apart" do
      sections = %{
        "quiet" => [row("here", :off)],
        "working" => [row("pm", :working), row("open", :working)]
      }

      peers =
        peer_rows([
          peer_agent("annex", "ev-1", :working, ref: "ev-1"),
          peer_agent("depot", "ev-2", :working, ref: "ev-2"),
          peer_agent("depot", "ev-3", :waiting, waiting: 1),
          peer_agent("depot", "ev-4", :stuck, []),
          # A reply waits for nobody, so it does not count.
          peer_agent("depot", "ev-5", :idle, unread_reply?: true)
        ])

      there = list(sections, peers: peers, machine: "annex", open: "open")
      assert Enum.map(there.days, &slugs/1) == [~w(peer:annex--ev-1)]
      assert slugs(there.elsewhere) == ["open"]
      # A question on a machine the filter hides is never lost.
      assert %{entries: [], elsewhere: [{"depot", 2}]} = there.needs

      none = list(sections, machine: "annex", open: "pm")
      assert RailList.list_empty?(none)
      assert [{:row, %{slug: "pm"}}] = none.elsewhere

      own = Ontic.Instances.name()
      here = list(sections, peers: peers, machine: own, open: "peer:depot--ev-2")
      assert here.days |> Enum.flat_map(&slugs/1) |> Enum.sort() == ~w(here open pm)
      assert slugs(here.elsewhere) == ~w(peer:depot--ev-2)

      # A thread of the picked machine keeps its place, and so does every one with no filter.
      assert list(sections, peers: peers, machine: own, open: "open").elsewhere == []
      assert list(sections, peers: peers, open: "peer:depot--ev-2").elsewhere == []
    end

    @tag spec: "ontic.web.shell.req.federated_views"
    test "another machine's idle threads stand among this machine's by the same rules" do
      quiet = [
        row("new", :idle, created_at: ago(1)),
        row("pm", :idle,
          created_at: ago(3),
          project_slug: "harbor",
          place: %{key: "chat:pm", lead?: true}
        ),
        row("old", :idle, created_at: ago(5))
      ]

      by_agent = &(&1 ++ [project_slug: "harbor", started_by: :agent])

      peers =
        peer_rows([
          peer_agent("annex", "idle", :idle, created_at: ago(2)),
          peer_agent("annex", "off", :off, created_at: ago(4)),
          peer_agent("annex", "aged", :idle, last_active_at: ago(72)),
          peer_agent("annex", "away", :idle, open: false),
          peer_agent("annex", "far", :waiting, down: true, waiting: 1, created_at: ago(7)),
          # Started by an agent there, where the project has no lead with a row.
          peer_agent("annex", "ours", :off, by_agent.([])),
          peer_agent("annex", "busy", :working, by_agent.(parent_slug: "idle")),
          peer_agent(
            "annex",
            "opened",
            :working,
            by_agent.(opener: Ontic.Instances.name() <> ":thread:old")
          ),
          peer_agent("annex", "theirs", :idle, project_slug: "harbor", created_at: ago(6))
        ])

      old = &Map.put(&1, :place, %{key: "thread:old"})
      list = list(%{"quiet" => List.update_at(quiet, 2, old)}, peers: peers)

      # A question there still waits while the machine is out of reach.
      assert slugs(list.needs) == ~w(peer:annex--far)
      assert [%{key: "recent", entries: recent}] = list.days
      assert slugs(recent) == ~w(new peer:annex--idle pm peer:annex--off old peer:annex--theirs)

      under =
        for {:row, row} <- recent,
            row.branch.shown != [],
            do: {row.slug, Enum.map(row.branch.shown, & &1.slug)}

      assert under == [
               {"peer:annex--idle", ~w(peer:annex--busy)},
               {"pm", ~w(peer:annex--ours)},
               {"old", ~w(peer:annex--opened)}
             ]

      assert slugs(list.aside) == ~w(peer:annex--aged)
    end

    @tag spec: "ontic.web.shell.req.project_thread_rows"
    test "a tree folds the ended threads and what is over five, each behind its count" do
      ended = for n <- 1..7, do: child("off#{n}", "thread:lead", presence: :off)
      idle = for n <- 1..7, do: child("idle#{n}", "thread:lead", presence: :idle)
      sections = %{"quiet" => [lead("lead") | ended ++ idle]}

      parts = fn view ->
        [%{entries: [{:row, lead}]}] = list(sections, view: view).days
        {lead, Map.new(lead.branch, fn {part, rows} -> {part, length(rows)} end)}
      end

      {lead, counts} = parts.(:all)
      assert counts == %{shown: 5, more: 2, finished: 7}
      doc = block(lead, unfolded: MapSet.new(["thread:lead"]))
      assert length(ids(doc, "a[data-thread-row]")) == 6

      assert doc |> LazyHTML.query("#tree-finished-thread-row-lead") |> LazyHTML.text() =~
               "7 finished"

      doc = block(lead, unfolded: MapSet.new(["thread:lead", "finished:thread:lead"]))
      assert length(ids(doc, "a[data-thread-row]")) == 13

      assert {_lead, %{shown: 5, more: 2, finished: 7}} = parts.(:inbox)
    end
  end

  @tag spec: ["ontic.web.shell.req.federated_views", "ontic.web.shell.req.row_triage"]
  test "a machine out of reach keeps its rows with when it was last heard, no longer live",
       %{
         conn: conn
       } do
    ToolsHelpers.seed!()
    FleetStub.use_stub!()
    FleetStub.online!("annex", FleetStub.snapshot())
    row = "#peer-thread-annex--bw-ev4"

    for {path, prefix} <- [{"/projects", "rail"}, {"/threads", "threads"}] do
      view = page(conn, path)
      assert has_element?(view, "##{prefix}-quiet #{row}")

      heard = ~U[2026-11-02 20:55:00Z]
      Ontic.Fleet.Store.update("annex", &%{&1 | status: :offline, last_seen_at: heard})
      fleet_read(view)
      said = Ontic.Stamp.stamp(heard)
      assert has_element?(view, "##{prefix}-machines-offline", "annex last heard #{said}")
      # The strip says it, so a row that asks nothing stays quiet.
      assert has_element?(view, "##{prefix}-quiet #{row} [data-instance=annex]")
      refute has_element?(view, "#{row} [data-offline]")
      refute has_element?(view, "[id^='peer-thread-annex--'][id$='-count']")

      Ontic.Fleet.Store.update("annex", &%{&1 | status: :online})
      fleet_read(view)
      assert has_element?(view, "##{prefix}-quiet #{row}")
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
      load = HostLoad.snapshot({21.0, 1.0, 1.0}, 10)

      rows = [
        row("pm", :idle),
        row("t", :working),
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
      assert %{local?: true, running: 2, blocked: 0, stuck: 1} = here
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
      assert text.("##{MachineStrip.dom_id("m", :load, here.name)} [data-load=warm]") =~ "2.10×"
      assert text.("#m-load-annex [data-load=unknown]") =~ "–"
      assert found?.("#m-offline[href='/instances']")
      assert text.("#m-offline") =~ "depot is offline"
    end

    @tag spec: "ontic.web.shell.req.machine_strip"
    test "the gauge runs from 0 to 3 times the cores, and its figure keeps going past that" do
      for {load1, band, figure, width, spoken} <- [
            {4.2, "calm", "0.42×", "14.0%", "0.42 times core count"},
            {15.0, "calm", "1.50×", "50.0%", "1.5 times core count"},
            {19.96, "calm", "1.99×", "66.5%", "1.99 times core count"},
            {20.0, "warm", "2.00×", "66.7%", "2 times core count"},
            {30.0, "hot", "3.00×", "100.0%", "3 times core count"},
            {34.6, "hot", "3.46×", "100.0%", "3.46 times core count"}
          ] do
        doc = strip([], HostLoad.snapshot({load1, 1.0, 1.0}, 10))
        gauge = LazyHTML.query(doc, "##{MachineStrip.dom_id("m", :load, Ontic.Instances.name())}")

        assert gauge |> LazyHTML.query("[data-load=#{band}]") |> LazyHTML.text() =~ figure

        assert LazyHTML.attribute(LazyHTML.query(gauge, "[data-fill]"), "style") == [
                 "width: #{width}"
               ]

        assert LazyHTML.attribute(LazyHTML.query(gauge, "[data-tick]"), "style") == [
                 "left: 66.7%"
               ]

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

      # One that runs without its database says so, and is not counted offline.
      gone = :degraded |> then(&peer("depot", &1)) |> Map.put(:database_gone, DateTime.utc_now())
      doc = strip([peer("annex", :offline), gone], nil)
      assert doc |> LazyHTML.query("#m-offline") |> LazyHTML.text() =~ "annex is offline"

      assert doc |> LazyHTML.query("#m-database-depot") |> LazyHTML.text() =~
               "depot's database is down"

      # A pick goes when its machine does, and when nothing is left to filter.
      picked = &MachineStrip.picked(&1, MachineStrip.machines([], [], &2, nil))
      assert picked.("annex", [peer("annex", :online)]) == "annex"
      assert picked.(name, [peer("annex", :online)]) == name
      assert picked.("annex", [peer("annex", :offline), peer("depot", :online)]) == nil
      assert picked.(name, [peer("annex", :offline)]) == nil
    end

    @tag spec: "ontic.web.shell.req.machine_strip"
    test "the rail's caret folds the strip, and leaves with its last line", %{conn: conn} do
      view = page(conn, "/projects")
      caret = "#rail-head #rail-machines-toggle"

      assert has_element?(
               view,
               caret <>
                 "[aria-expanded=true][aria-controls=rail-machines][aria-label='Hide machines']"
             )

      assert has_element?(view, "#rail-head #rail-machines")

      caret? = fn machines ->
        (&MachineStrip.fold_button/1)
        |> render_component(strip: "m", machines: machines)
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("button#m-toggle")
        |> Enum.any?()
      end

      none = %{online: [], offline: [], database: []}
      assert caret?.(%{none | offline: [{"annex", nil}]})
      assert caret?.(%{none | database: ["cellar"]})
      refute caret?.(none)
    end

    @tag spec: "ontic.web.shell.req.machine_strip"
    test "helpers count beside the row they hang under, and a question of one counts once" do
      helpers =
        &Enum.map(&1, fn presence -> %{slug: "h", label: "Helper", presence: presence} end)

      counts = fn rows, agents ->
        machines = MachineStrip.machines(rows, agents, [peer("annex", :online)], nil)
        for m <- machines.online, do: {m.running, m.blocked, m.stuck}
      end

      # An agent of another machine reads as at work while its helpers owe an answer.
      idle = [helpers: helpers.([:working, :working]), own_presence: :idle]
      older = peer_agent("annex", "older", :working, [])
      agents = [peer_agent("annex", "x", :working, idle), older]

      assert counts.([row("t", :idle, helpers: helpers.([:working, :idle]))], agents) ==
               [{1, 0, 0}, {3, 0, 0}]

      # Its thread waits for the same question, unless it has one of its own.
      asks = helpers.([:waiting, :working])
      one = row("t", :waiting, count: 1, helpers: asks)
      two = row("t", :waiting, count: 2, helpers: asks)
      there = peer_agent("annex", "x", :waiting, waiting: 1, helpers: asks)
      assert counts.([one], [there]) == [{1, 1, 0}, {1, 1, 0}]
      assert [{1, 2, 0}, _annex] = counts.([two], [])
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
      # The load is no share of the CPU, which has a meter of its own.
      refute text =~ "%"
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
    test "a linked machine's new load moves its gauge alone and stays", %{conn: conn} do
      ToolsHelpers.seed!()
      FleetStub.use_stub!()
      FleetStub.online!("annex", FleetStub.snapshot())
      load = %{"load1" => 32.5, "load5" => 1.0, "load15" => 1.0, "cores" => 10}

      for {path, prefix} <- [{"/workers", "rail"}, {"/threads", "threads"}] do
        Ontic.Fleet.Store.update(
          "annex",
          &put_in(&1.snapshot["host_load"], %{load | "load1" => 1.0})
        )

        view = page(conn, path)
        gauge = "##{prefix}-machines-load-annex [data-load=hot]"
        refute has_element?(view, gauge)

        Ontic.Fleet.Store.update("annex", &put_in(&1.snapshot["host_load"], load))
        send(view.pid, {:fleet_changed, "annex", :load})
        _ = render(view)
        assert has_element?(view, gauge, "3.25×")
        refute :sys.get_state(view.pid).socket.private[:ontic_fleet]

        # The strip is drawn again from what the page read before.
        view |> element("##{prefix}-machines-pick-annex") |> render_click()
        assert has_element?(view, gauge, "3.25×")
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
        send(view.pid, {:host_load_changed, HostLoad.snapshot({32.5, 1.0, 1.0}, 10)})
        _ = render(view)

        assert has_element?(
                 view,
                 "##{MachineStrip.dom_id(prefix <> "-machines", :load, name)} [data-load=hot]",
                 "3.25×"
               )

        assert has_element?(
                 view,
                 "##{MachineStrip.dom_id(prefix <> "-machines", :sheet, name)}",
                 "32.50"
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
      assert RailTriage.for_row(row("a", :idle)) == []
      assert RailTriage.for_row(row("a", :stuck)) == [:dismiss, :retry]
      assert RailTriage.for_row(row("a", :waiting)) == []
      assert RailTriage.for_row(row("a", :working)) == []
      assert RailTriage.for_row(row("w", :working, ref: "w")) == []
      assert RailTriage.for_row(row("w", :idle, ref: "w")) == []
      assert RailTriage.for_row(row("w", :stuck, ref: "w")) == [:dismiss, :retry]
      assert RailTriage.for_row(row("a", :off, tuck: :settled)) == [:unsettle]
      assert RailTriage.for_row(row("a", :off, tuck: :snoozed)) == [:wake]
      assert RailTriage.for_row(row("a", :stuck, instance: "annex", dismiss?: false)) == []

      assert RailTriage.for_row(row("a", :stuck, instance: "annex", dismiss?: true)) == [
               :dismiss,
               :retry
             ]

      assert RailTriage.for_row(row("w", :stuck, ref: "w", instance: "annex")) == [
               :dismiss,
               :retry
             ]

      assert RailTriage.for_row(row("w", :off, ref: "w", instance: "annex", offline: true)) == []

      for verb <- ~w(archive stop),
          do: assert(RailTriage.parse(%{"do" => verb, "slug" => "a"}) == nil)
    end

    @tag spec: ["ontic.web.shell.req.row_triage", "ontic.web.shell.req.put_away"]
    test "a row's menu settles an agent's chat with Undo and snoozes it, and the row has neither",
         %{
           conn: conn
         } do
      ToolsHelpers.seed!()
      pm = Agents.get("triage-pm")
      view = page(conn, "/projects")

      for act <- ~w(settle snooze),
          do: refute(has_element?(view, "#thread-row-triage-pm-" <> act))

      view |> row_menu("thread-row-triage-pm") |> element("#rail-ctx-settle") |> render_click()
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

      view |> row_menu("thread-row-triage-pm") |> element("#rail-ctx-tomorrow") |> render_click()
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
      view |> row_menu("thread-row-triage-pm") |> element("#rail-ctx-settle") |> render_click()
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
      # The room in the link that the buttons beside it stand on.
      assert has_element?(view, "#thread-row-#{thread.id} [data-name] + .o-row-room")
      assert has_element?(view, "#thread-row-#{thread.id} ~ .o-row-actions[data-stuck]")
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

    @tag spec: ["ontic.web.shell.req.row_triage", "ontic.web.shell.req.attention_flow"]
    test "Dismiss all clears every thread one failure stopped", %{conn: conn} do
      s = ToolsHelpers.seed!()

      ids =
        for n <- 1..3 do
          {:ok, thread} = Threads.create(s.triage, %{title: "Job #{n}"}, by: :owner)

          ToolsHelpers.session!(s.pm, %{
            thread_id: thread.id,
            status: :ended,
            end_reason: :crashed,
            ended_at: ago(100)
          })

          thread.id
        end

      view = page(conn, "/projects")
      assert has_element?(view, "#rail-needs-you [data-failures='3']")
      view |> element("#rail-needs-you [id^=failures-][id$=-dismiss]") |> render_click()
      assert has_element?(view, "#toast-info", "Dismissed 3.")
      tick(view)
      refute has_element?(view, "#rail-needs-you")
      assert Enum.all?(ids, &Threads.get(&1).settled_at)
    end

    @tag spec: "ontic.web.shell.req.mark_replies"
    test "Mark replies read reads every reply, leaves the rest, and one Undo brings them back", %{
      conn: conn
    } do
      s = ToolsHelpers.seed!()

      thread = fn title, attrs ->
        {:ok, thread} = Threads.create(s.triage, %{title: title}, by: :owner)
        ended = %{thread_id: thread.id, status: :ended, end_reason: :idle, ended_at: ago(1)}
        session = ToolsHelpers.session!(s.pm, Map.merge(ended, attrs))

        Repo.update_all(from(t in Sessions.Turn, where: t.session_id == ^session.id),
          set: [started_at: ago(2), ended_at: ago(1)]
        )

        {thread.id, session.id}
      end

      replies = for n <- 1..3, do: thread.("Reply #{n}", %{})
      {stuck, _session} = thread.("Stuck one", %{end_reason: :crashed})
      waiting = OnticWeb.Live.Shell.threads()["needs-you"] |> length()

      for {path, list} <- [{"/projects", "rail"}, {"/threads", "threads"}] do
        view = page(conn, path)
        needs = "##{list}-needs-you"
        row = &"#{needs} #thread-row-#{&1}"
        for {id, _session} <- replies, do: assert(has_element?(view, row.(id)))

        view |> element("##{list}-mark-replies", "Mark replies read") |> render_click()
        assert has_element?(view, "#toast-info", "Marked 3 replies read.")
        tick(view)
        for {id, _session} <- replies, do: refute(has_element?(view, row.(id)))
        assert has_element?(view, row.(stuck))
        refute has_element?(view, "##{list}-mark-replies")
        # What waits is counted as before: a reply was never in the number.
        assert length(OnticWeb.Live.Shell.threads()["needs-you"]) == waiting

        # The turn is stamped and not the tap, so what happened since stays in the list.
        for {_id, session} <- replies do
          seen = Repo.get!(Sessions.Session, session).last_visit_at
          assert DateTime.diff(DateTime.utc_now(), seen, :minute) >= 59
        end

        # They look at one before Undo, so that one stays read.
        {looked, _session} = hd(replies)
        Sessions.visit(s.pm, DateTime.utc_now(), looked)
        view |> element("#toast-info button", "Undo") |> render_click()

        assert Ontic.RuntimeCase.eventually(
                 fn ->
                   tick(view)
                   Enum.all?(tl(replies), &has_element?(view, row.(elem(&1, 0))))
                 end,
                 2_000
               )

        refute has_element?(view, row.(looked))

        # As before for the next page.
        Repo.update_all(from(x in Sessions.Session, where: x.agent_id == ^s.pm.id),
          set: [last_visit_at: nil, unread_mark_at: nil]
        )
      end
    end

    @tag spec: ["ontic.web.shell.req.hold_still", "ontic.web.shell.req.mark_replies"]
    test "in a list they use, a button for many rows moves those at once and no other", %{
      conn: conn
    } do
      s = ToolsHelpers.seed!()

      [old, one, two, late] =
        for {title, hours} <- [{"Old", 4}, {"One", 3}, {"Two", 2}, {"Late", 1}] do
          {:ok, thread} = Threads.create(s.triage, %{title: title}, by: :owner)

          Repo.update_all(from(t in Threads.Thread, where: t.id == ^thread.id),
            set: [owner_last_wrote_at: ago(hours)]
          )

          attrs = %{thread_id: thread.id, status: :ended, end_reason: :idle, ended_at: ago(hours)}
          session = ToolsHelpers.session!(s.pm, attrs)

          Repo.update_all(from(t in Sessions.Turn, where: t.session_id == ^session.id),
            set: [started_at: ago(hours), ended_at: ago(hours)]
          )

          thread.id
        end

      Sessions.visit(s.pm, DateTime.utc_now(), old)

      for {path, list} <- [{"/projects", "rail"}, {"/threads", "threads"}] do
        Sessions.visit(s.pm, DateTime.utc_now(), late)
        view = page(conn, path)
        needs = fn -> slugs(view, "##{list}-needs-you", [old, one, two, late]) end
        recent = fn -> slugs(view, "##{list}-quiet", [old, one, two, late]) end
        assert {needs.(), recent.()} == {[two, one], [late, old]}
        render_hook(element(view, "##{list}-hold"), "hold_still", %{"on" => true})

        # One that got a reply since keeps its place, and the replies take theirs.
        view |> element("##{list}-mark-replies") |> render_click()

        Repo.update_all(from(x in Sessions.Session, where: x.thread_id == ^late),
          set: [last_visit_at: nil]
        )

        tick(view)
        assert {needs.(), recent.()} == {[], [late, two, one, old]}
        refute has_element?(view, "##{list}-new")

        view |> element("#toast-info button", "Undo") |> render_click()

        assert Ontic.RuntimeCase.eventually(
                 fn ->
                   tick(view)
                   {needs.(), recent.()} == {[two, one], [late, old]}
                 end,
                 2_000
               )
      end

      # What Settle puts away leaves, and its Undo brings it back to its place.
      view = page(conn, "/projects")
      before = slugs(view, "#rail-scroll", [old, one, two, late])
      render_hook(element(view, "#rail-hold"), "hold_still", %{"on" => true})
      view |> with_target("#rail") |> render_click("select_mode", %{})
      rows = for slug <- [one, old], do: %{slug: slug, name: slug}
      view |> with_target("#rail") |> render_click("select_tuck", %{do: "settle", rows: rows})
      tick(view)
      assert slugs(view, "#rail-scroll", [old, one, two, late]) == before -- [one, old]
      view |> element("#toast-info button", "Undo") |> render_click()

      assert Ontic.RuntimeCase.eventually(
               fn ->
                 tick(view)
                 slugs(view, "#rail-scroll", [old, one, two, late]) == before
               end,
               2_000
             )
    end

    @tag spec: "ontic.web.shell.req.mark_replies"
    test "a reply that came after the page was drawn stays unread, and the page sends one time" do
      [first, newest, later] = [ago(3), ago(2), ago(1)]
      drawn = for {slug, at} <- [{"a", first}, {"b", newest}], do: reply(slug, at)
      html = render_component(&OnticWeb.Rail.mark_replies/1, prefix: "rail", replies: drawn)
      assert html =~ DateTime.to_iso8601(newest)
      refute html =~ DateTime.to_iso8601(first)

      # "a" got another reply before the tap arrived, and "c" its first.
      now = [reply("a", later), reply("b", newest), reply("c", later)]
      until = DateTime.to_iso8601(newest)

      assert RailTriage.drawn_replies(%{needs: %{replies: now}}, until) ==
               %{"rows" => [%{"slug" => "b", "instance" => nil, "at" => until}]}

      for {needs, until} <- [{nil, until}, {%{replies: now}, nil}, {%{replies: now}, "soon"}],
          do: assert(RailTriage.drawn_replies(%{needs: needs}, until) == %{"rows" => []})
    end

    @tag spec: "ontic.web.shell.req.mark_replies"
    test "the act read stops at the time it is given, and unread takes back only that" do
      s = ToolsHelpers.seed!()
      {:ok, thread} = Threads.create(s.triage, %{title: "Fix login"}, by: :owner)
      ToolsHelpers.session!(s.pm, %{thread_id: thread.id, status: :ended, end_reason: :idle})
      act = &Act.run(OnticWeb.ThreadLive.Thread.load(thread.id), &1, &2, [:work])
      visit = fn -> Ontic.Context.Since.last_visit(s.pm, thread.id) end
      [early, late] = [ago(3), ago(1)]

      assert {:ok, %{"seen" => ^early}} = act.("read", %{"at" => DateTime.to_iso8601(early)})
      Sessions.visit(s.pm, late, thread.id)

      # They looked later: nothing left to read, and Undo leaves it.
      assert {:ok, %{"seen" => nil}} = act.("read", %{"at" => DateTime.to_iso8601(early)})
      assert visit.() == late
      act.("unread", %{"seen" => DateTime.to_iso8601(early)})
      refute Enum.find(Presence.threads(Agents.list()), &(&1.slug == thread.id)).unread?

      act.("unread", %{"seen" => DateTime.to_iso8601(late)})
      assert Enum.find(Presence.threads(Agents.list()), &(&1.slug == thread.id)).unread?
      assert {:error, _words} = act.("read", %{"at" => "soon"})
    end

    @tag spec: "ontic.web.shell.req.mark_replies"
    test "replies on other machines are read there, and an older release says so once" do
      test = self()
      FleetStub.use_stub!()
      at = DateTime.to_iso8601(ago(1))

      FleetStub.online!("annex", FleetStub.snapshot(), fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test, {:posted, conn.request_path, Jason.decode!(body)})
        Req.Test.json(conn, %{"seen" => at})
      end)

      rows = for slug <- ~w(a b), do: %{"slug" => slug, "instance" => "annex", "at" => at}
      assert [{:info, toast}] = replies(rows)
      assert %{text: "Marked 2 replies read.", undo_value: %{rows: rows_json}} = toast
      assert_received {:posted, "/peer/v1/operator/threads/a/act/read", %{"at" => ^at}}
      assert_received {:posted, "/peer/v1/operator/threads/b/act/read", %{"at" => ^at}}

      assert RailTriage.unmark_replies(Jason.decode!(rows_json)) == []
      assert_received {:posted, "/peer/v1/operator/threads/a/act/unread", %{"seen" => ^at}}

      FleetStub.serve(&FleetStub.snapshot_json(&1, FleetStub.snapshot()), fn conn ->
        send(test, {:posted, conn.request_path, nil})
        Plug.Conn.send_resp(conn, 404, "")
      end)

      assert_received {:posted, "/peer/v1/operator/threads/b/act/unread", _body}
      assert [{:error, words}] = replies(rows)
      assert words == "annex runs an older Ontic, which cannot do this. Its replies stay unread."
      assert_received {:posted, _path, nil}
      refute_received {:posted, _path, nil}
    end

    @tag spec: "ontic.web.shell.req.row_triage"
    test "a running worker's row and its menu have no Stop, and a peer out of reach says so in words",
         %{conn: conn} do
      s = ToolsHelpers.seed!()
      ToolsHelpers.session!(s.worker, %{kind: :worker, ticket_ref: "bw-run"})
      view = page(conn, "/projects")
      assert has_element?(view, "#rail-quiet #thread-row-bw-run")
      row_menu(view, "thread-row-bw-run")
      assert has_element?(view, "#rail-ctx-menu")
      refute has_element?(view, "#rail [id*=thread-row-bw-run-]", "Stop")
      refute has_element?(view, "#rail-ctx-menu", "Stop")

      assert {:error, text} = RailTriage.run(:dismiss, "bw-far", "nowhere")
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

  # What Mark replies read says of other machines' `rows`.
  defp row_menu(view, row) do
    view
    |> with_target("#rail")
    |> render_hook("ctx_open", %{"row" => row, "x" => 200, "y" => 300})

    view
  end

  defp reply(slug, at), do: %{slug: slug, instance: nil, at: at}

  defp replies(rows), do: RailTriage.read_replies([], for(row <- rows, do: {row, row["at"]}))

  # Plays the armed 200 ms read of the rows.
  # Which of `threads` stand in `box`, top to bottom.
  defp slugs(view, box, threads) do
    rows =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#{box} [data-thread-row]")
      |> LazyHTML.attribute("id")

    for "thread-row-" <> slug <- rows, slug in threads, do: slug
  end

  defp tick(view) do
    _ = render(view)

    with {token, _timer} <- :sys.get_state(view.pid).socket.private[:ontic_threads],
         do: send(view.pid, {:shell_threads, token})

    _ = :sys.get_state(view.pid)
    render(view)
  end

  @tag spec: "ontic.web.shell.req.icon_meanings"
  test "a row says when its thread wakes", %{conn: conn} do
    {:ok, thread} = Threads.create_standalone(%{title: "Lamp oil"}, by: :owner)
    owner = Agents.get(Threads.plain_slug())
    ToolsHelpers.session!(owner, %{thread_id: thread.id, status: :idle})

    Repo.insert!(%Ontic.PrWatcher.Watch{
      repo_slug: "harbor/quay",
      pr_number: System.unique_integer([:positive]),
      domain: :personal,
      target_kind: :thread,
      target_ref: thread.id,
      status: :active,
      expires_at: DateTime.add(DateTime.utc_now(), 3600)
    })

    {:ok, view, _html} = live(conn, "/projects")
    title = "Wakes when the PR changes · 1 pull request"
    assert has_element?(view, "#rail [data-guarded='1'][title='#{title}']")
  end
end
