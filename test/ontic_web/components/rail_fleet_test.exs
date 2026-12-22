defmodule OnticWeb.RailFleetTest do
  # The Worker fleet the rail splits from Chats
  # (ontic.web.shell.req.fleet_split): which rows leave the chat sections,
  # the order and the groups they take, and what the handle counts.
  use ExUnit.Case, async: true

  @moduletag :web_pages

  alias OnticWeb.Rail

  defp row(slug, presence, attrs),
    do: Map.merge(%{slug: slug, ref: nil, presence: presence, count: 0}, Map.new(attrs))

  defp worker(ref, presence, attrs),
    do: row(ref, presence, Map.put(Map.new(attrs), :ref, ref))

  @tag spec: "ontic.web.shell.req.fleet_split"
  test "the fleet sorts by who needs them, gathers by project and sums what waits and what is stuck" do
    assert %{count: 0, active: 0, waiting: 0, stuck: 0, working: 0, groups: []} =
             Rail.fleet([], [])

    rows = [
      worker("ont-1", :working, project: "Ontic"),
      worker("atl-1", :working, project: "Cedar"),
      worker("ont-2", :waiting, project: "Ontic", count: 2),
      worker("atl-2", :stuck, project: "Cedar"),
      worker("ont-0", :idle, project: "Ontic")
    ]

    peer = %{
      key: "sparebox--ont-9",
      ref: "ont-9",
      presence: :waiting,
      waiting: 0,
      project: "Ontic"
    }

    fleet = Rail.fleet(rows, [peer])

    # Active means working or waiting: the stuck and idle workers are in the
    # fleet but not active.
    assert %{count: 6, active: 4, waiting: 3, stuck: 1, working: 2} = fleet

    assert [
             %{project: "Cedar", entries: [{:row, %{slug: "atl-2"}}, {:row, %{slug: "atl-1"}}]},
             %{
               project: "Ontic",
               entries: [
                 {:row, %{slug: "ont-2"}},
                 {:peer, ^peer},
                 {:row, %{slug: "ont-1"}},
                 {:row, %{slug: "ont-0"}}
               ]
             }
           ] = fleet.groups
  end

  @tag spec: "ontic.web.shell.req.thread_groups"
  test "a group folds its working and idle workers into one line, and waiting, stuck and open ones keep their rows" do
    import Phoenix.LiveViewTest, only: [render_component: 2]

    member = fn slug, presence, attrs ->
      Map.merge(
        %{
          slug: slug,
          label: slug,
          ref: nil,
          path: "/chat/" <> slug,
          mark: :template,
          presence: presence,
          sub: Ontic.Agents.Presence.word(presence),
          count: 0,
          harness: :claude,
          last_active_at: ~U[2026-12-19 12:00:00Z]
        },
        Map.new(attrs)
      )
    end

    pm = member.("quarry-pm", :idle, [])
    working = member.("cl-1", :working, ref: "cl-1")
    waiting = member.("cl-2", :waiting, ref: "cl-2", count: 2)
    idle = member.("cl-3", :idle, ref: "cl-3")
    stuck = member.("cl-4", :stuck, ref: "cl-4")
    busy = member.("cl-5", :working, ref: "cl-5")

    draw = fn members, open ->
      render_component(&Rail.group_tree/1,
        group: %{id: "g1", name: "quarry PM", collapsed: false, members: members},
        link: fn path -> [navigate: path] end,
        open: open
      )
      |> LazyHTML.from_fragment()
    end

    ids = fn doc, selector -> doc |> LazyHTML.query(selector) |> LazyHTML.attribute("id") end
    text = fn doc, selector -> doc |> LazyHTML.query(selector) |> LazyHTML.text() end
    kept = "#thread-group-g1-rows > div > [data-thread-row]"
    folded = "#thread-group-g1-workers [data-thread-row]"

    doc = draw.([pm, working, waiting, idle, stuck, busy], nil)

    # A waiting or stuck worker never hides behind the fold.
    assert ids.(doc, kept) == ~w(thread-row-quarry-pm thread-row-cl-2 thread-row-cl-4)
    assert ids.(doc, folded) == ~w(thread-row-cl-1 thread-row-cl-3 thread-row-cl-5)
    assert ids.(doc, "details#thread-group-g1-workers:not([open])") == ["thread-group-g1-workers"]
    assert text.(doc, "#thread-group-g1-workers [data-fold-label]") =~ "3 workers"
    assert text.(doc, "#thread-group-g1-workers-working") =~ "2 working"
    assert ids.(doc, "#thread-group-g1-workers-waiting, #thread-group-g1-workers-stuck") == []

    # The open worker keeps its row, so the rail still lights it.
    doc = draw.([pm, working, waiting, idle, busy], "cl-1")
    assert ids.(doc, kept) == ~w(thread-row-quarry-pm thread-row-cl-1 thread-row-cl-2)
    assert ids.(doc, folded) == ~w(thread-row-cl-3 thread-row-cl-5)
    assert text.(doc, "#thread-group-g1-workers [data-fold-label]") =~ "2 workers"

    # One foldable worker keeps its row: a fold would save nothing.
    doc = draw.([pm, working, waiting], nil)
    assert ids.(doc, "#thread-group-g1-workers") == []
    assert ids.(doc, kept) == ~w(thread-row-quarry-pm thread-row-cl-1 thread-row-cl-2)
  end

  @tag spec: "ontic.web.shell.req.fleet_split"
  test "each project counts its working and waiting rows, folds its idle ones and keeps the open one out" do
    peer = %{key: "sparebox--ont-9", ref: "ont-9", presence: :idle, waiting: 0, project: "Ontic"}

    rows = [
      worker("ont-1", :working, project: "Ontic"),
      worker("ont-2", :stuck, project: "Ontic"),
      worker("ont-3", :idle, project: "Ontic")
    ]

    fold = fn open ->
      rows |> Rail.fleet([peer]) |> Map.fetch!(:groups) |> Rail.fold_fleet(open)
    end

    refs = fn entries -> Enum.map(entries, fn {_kind, row} -> row.ref end) end

    # The stuck row shows but is not active; the idle ones fold.
    assert [%{active: 1} = group] = fold.(nil)
    assert refs.(group.shown) == ~w(ont-2 ont-1)
    assert refs.(group.rest) == ~w(ont-3 ont-9)

    # An open peer row opens as "peer:" <> its key and stays out of the fold.
    assert [group] = fold.("peer:sparebox--ont-9")
    assert refs.(group.shown) == ~w(ont-2 ont-1 ont-9)
    assert refs.(group.rest) == ~w(ont-3)

    assert [group] = fold.("ont-3")
    assert refs.(group.shown) == ~w(ont-2 ont-1 ont-3)
  end

  @tag spec: "ontic.web.shell.req.harness_column"
  test "a helper's row and a project thread's row end in the harness slot, after the count" do
    import Phoenix.LiveViewTest, only: [render_component: 2]

    helper = %{slug: "h-1", label: "Astra high", title: "Review the split", mark: :template}
    link = fn path -> [navigate: path] end

    thread = fn slug, attrs ->
      Map.merge(
        %{
          slug: slug,
          label: "Billing",
          path: "/chat/" <> slug,
          mark: :template,
          presence: :waiting,
          sub: "Waiting on you",
          count: 2,
          harness: :claude
        },
        Map.new(attrs)
      )
    end

    html =
      (render_component(&Rail.helper_row/1,
         row: Map.merge(helper, %{presence: :working, harness: :codex}),
         link: [navigate: "/chat/h-1"]
       ) <>
         render_component(&Rail.helper_row/1,
           row: Map.merge(helper, %{slug: "h-2", presence: :working, harness: nil}),
           link: [navigate: "/chat/h-2"]
         ) <>
         render_component(&Rail.project_thread_rows/1,
           threads: [thread.("t-1", []), thread.("t-2", harness: nil, count: 0)],
           link: link
         ))
      |> LazyHTML.from_fragment()

    found? = fn selector -> html |> LazyHTML.query(selector) |> Enum.any?() end

    assert found?.("#thread-row-h-1 > [data-harness-slot]:last-child > svg[data-harness=codex]")
    assert found?.("#thread-row-h-2 > [data-harness-slot]:last-child")
    refute found?.("#thread-row-h-2 [data-harness-slot] svg")

    # The count comes before the slot, so the column stays the row's last.
    assert found?.(
             "#thread-row-t-1 > #thread-row-t-1-count + [data-harness-slot]:last-child > svg[data-harness=claude]"
           )

    assert found?.("#thread-row-t-2 > [data-harness-slot]:last-child")
    refute found?.("#thread-row-t-2 [data-harness-slot] svg")
  end
end
