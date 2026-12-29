defmodule OnticWeb.RailGroupsTest do
  # How a thread group folds its workers (ontic.web.shell.req.thread_groups)
  # and where a helper's and a project thread's row put the harness.
  use ExUnit.Case, async: true

  @moduletag :web_pages

  alias OnticWeb.RailRows

  @tag spec: "ontic.web.shell.req.live_rail"
  test "a second entry with the same key is left out, and the log names the key once" do
    import ExUnit.CaptureLog
    import Phoenix.LiveViewTest, only: [render_component: 2]

    slug = "twice-#{System.unique_integer([:positive])}"

    row = %{
      slug: slug,
      key: "chat:" <> slug,
      label: "Quarry PM",
      ref: nil,
      path: "/chat/" <> slug,
      mark: :template,
      presence: :idle,
      sub: "Idle",
      count: 0,
      harness: :claude,
      last_active_at: ~U[2026-12-19 12:00:00Z]
    }

    draw = fn ->
      render_component(&RailRows.entries/1,
        id: "rail-recent",
        entries: [{:row, row}, {:row, %{row | label: "The other"}}],
        link: fn path -> [navigate: path] end
      )
    end

    log =
      capture_log(fn ->
        for _ <- 1..2 do
          html = draw.()
          assert html =~ "Quarry PM"
          refute html =~ "The other"
        end
      end)

    assert log |> String.split("chat:" <> slug) |> length() == 2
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
      render_component(&RailRows.group_tree/1,
        group: %{id: "g1", name: "quarry PM", collapsed: false, members: members},
        link: fn path -> [navigate: path] end,
        open: open
      )
      |> LazyHTML.from_fragment()
    end

    ids = fn doc, selector -> doc |> LazyHTML.query(selector) |> LazyHTML.attribute("id") end
    text = fn doc, selector -> doc |> LazyHTML.query(selector) |> LazyHTML.text() end
    kept = "#thread-group-g1-rows > .o-group-member > .o-triage-row > [data-thread-row]"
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

  @tag spec: "ontic.web.shell.req.harness_column"
  test "a helper's row and a row under another end in the harness slot, after the count" do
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
      (render_component(&RailRows.helper_row/1,
         row: Map.merge(helper, %{presence: :working, harness: :codex}),
         link: [navigate: "/chat/h-1"]
       ) <>
         render_component(&RailRows.helper_row/1,
           row: Map.merge(helper, %{slug: "h-2", presence: :working, harness: nil}),
           link: [navigate: "/chat/h-2"]
         ) <>
         render_component(&RailRows.branch/1,
           row: %{
             key: "pm",
             slug: "pm",
             branch: %{
               shown: [thread.("t-1", []), thread.("t-2", harness: nil, count: 0)],
               more: [],
               finished: []
             }
           },
           dom: "thread-row-pm",
           unfolded: MapSet.new(["pm"]),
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
