defmodule OnticWeb.UpdateButtonTest do
  # The one Update button on every page (ontic.web.shell.req.update_button), over states of
  # `Ontic.Updates.Everywhere`. Where it stands is test/browser/phone/wave21_update_button.js.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages
  @moduletag spec: "ontic.web.shell.req.update_button"

  import Ontic.RuntimeCase, only: [eventually: 1]
  import Phoenix.LiveViewTest

  alias Ontic.UpdaterStub
  alias Ontic.Updates.{Everywhere, Machine}
  alias OnticWeb.UpdateButton

  setup :register_and_log_in_owner

  defp machine(name, stage, why \\ nil) do
    runs = if stage == :done, do: "0.2.517", else: "0.2.498"
    %{name: name, peer: name, runs: runs, stage: stage, asked?: false, quiet?: false, why: why}
  end

  defp state(show, machines, changes \\ %{}) do
    Map.merge(
      %{
        show: show,
        version: "0.2.517",
        done: Enum.count(machines, &(&1.stage == :done)),
        total: length(machines),
        machines: machines,
        changes: [],
        news: []
      },
      changes
    )
  end

  defp page(conn, state, path \\ "/projects") do
    {:ok, view, _html} = live(conn, path)
    say(view, state)
    view
  end

  defp say(view, state) do
    send(view.pid, {:update_everywhere, state})
    render(view)
  end

  test "nothing shows while no machine can take a build", %{conn: conn} do
    refute has_element?(page(conn, Everywhere.state()), "#update-button")
  end

  test "it offers the build, says how far it is, and leaves", %{conn: conn} do
    view = page(conn, state(:offer, [machine("homebox", :behind), machine("annex", :behind)]))
    assert has_element?(view, "#update-all", "Update to 0.2.517")

    say(view, state(:going, [machine("homebox", :next), machine("annex", :updating)]))
    refute has_element?(view, "#update-all")
    assert has_element?(view, "#update-says", "Updating 1 of 2")

    say(view, state(:going, [machine("homebox", :updating), machine("annex", :done)]))
    assert has_element?(view, "#update-says", "Updating 2 of 2")

    say(view, state(:done, [machine("homebox", :done), machine("annex", :done)]))
    assert has_element?(view, "#update-says", "All on 0.2.517")

    say(view, state(nil, []))
    refute has_element?(view, "#update-button")
  end

  test "a machine that waits for quiet is named, with one Now", %{conn: conn} do
    waits = %{machine("homebox", :updating, "Waits for 2 agents to pause.") | quiet?: true}
    view = page(conn, state(:going, [waits, machine("annex", :done)]))
    assert has_element?(view, "#update-says", "homebox waits for quiet")
    assert has_element?(view, "#update-sheet", "Waits for 2 agents to pause.")
    assert has_element?(view, "#update-now", "Now")
    # The tap goes to the real server, which has no update under way here.
    view |> element("#update-now") |> render_click()

    say(view, state(:going, [%{waits | quiet?: false, why: nil}]))
    refute has_element?(view, "#update-now")
  end

  test "it stands at the foot of the page, never in the sidebar, and on the phone's tab bar", %{
    conn: conn
  } do
    view = page(conn, state(:offer, [machine("homebox", :behind)]))
    desk = "##{UpdateButton.id(:desk)}"
    assert has_element?(view, "#page-column > #main + #{desk}:last-child #update-button")
    assert has_element?(view, "#update-all[data-early-tap]", "Update to 0.2.517")
    refute has_element?(view, "#rail [id$=update-button]")
    refute has_element?(view, "#bench-update-button")
    assert has_element?(view, "##{UpdateButton.id(:phone)} + #tabbar")
    assert has_element?(view, "#phone-update-button", "Update to 0.2.517")

    # The page ends above it, from the moment it shows until it is gone.
    assert has_element?(view, "#update-row[data-shown] + #page-column #main")
    say(view, state(nil, []))
    assert has_element?(view, "#update-row:not([data-shown]) + #page-column")
  end

  # app.css moves the desk's one under what stands at the right (wave21_update_button.js).
  test "a thread says from the first paint that a panel stands there, and its sheet has one on the phone",
       %{conn: conn} do
    Ontic.ToolsHelpers.seed!()
    view = page(conn, state(:offer, [machine("homebox", :behind)]), "/chat/triage-pm")
    render_hook(view, "workbench_room", %{"room" => "one"})
    assert has_element?(view, "#shell[data-bench] #main + #shell-update #update-all")
    bench = "##{UpdateButton.id(:bench)}"
    assert has_element?(view, "#thread-workbench > #workbench-body + #{bench}:last-child")
    assert has_element?(view, "#{bench} #bench-update-all[data-early-tap]", "Update to 0.2.517")

    css = File.read!("assets/css/app.css")

    assert css =~
             ~r/@media \(width < 47\.5625rem\) \{\s*:root:not\(\[data-keyboard-open\]\) \.o-workbench\[data-state="open"\]:not\(\[data-under\]\) > #bench-shell-update:has\(> #bench-update-button\) \{\s*display: block;/

    failed = state(:stopped, [machine("homebox", :done), machine("annex", :failed)])
    say(view, failed)
    assert has_element?(view, "#bench-update-says", "annex failed")
    assert has_element?(view, "#update-says [title='annex failed']")
    view |> element("#bench-update-dismiss") |> render_click()
    refute has_element?(view, "#bench-update-button")
  end

  test "All on <version> goes by itself, and a failed machine stays until Dismiss", %{conn: conn} do
    Ontic.TestEnv.put(:update_said_ms, 20)
    view = page(conn, state(:done, [machine("homebox", :done)]))
    assert eventually(fn -> not has_element?(view, "#update-button") end)
    assert eventually(fn -> not has_element?(view, "#phone-update-button") end)

    failed = state(:stopped, [machine("homebox", :done), machine("annex", :failed)])
    say(view, failed)
    refute has_element?(view, "#update-all")
    assert has_element?(view, "#update-row[data-shown]")
    view |> element("#update-dismiss") |> render_click()
    refute has_element?(view, "#update-button")
    refute has_element?(view, "#update-row[data-shown]")

    say(view, state(:offer, [machine("homebox", :behind)]))
    refute has_element?(view, "#update-dismiss")
  end

  test "a tap without a connection counts for the version and the machines it was drawn for", %{
    conn: conn
  } do
    drawn = fn view, id ->
      [drawn] =
        view
        |> element(id)
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.attribute("data-drawn")

      drawn
    end

    behind = [machine("homebox", :behind), machine("annex", :behind)]
    view = page(conn, state(:offer, behind))
    offer = drawn.(view, "#update-all")
    assert has_element?(view, "#update-all", "Connecting")
    assert has_element?(view, "#update-all", "Not connected. Tap again.")

    say(view, state(:offer, behind, %{news: ["Times read in AM and PM"]}))
    assert drawn.(view, "#update-all") == offer

    say(view, state(:offer, [machine("homebox", :behind), machine("annex", :current)]))
    refute drawn.(view, "#update-all") == offer

    say(view, state(:offer, behind, %{version: "0.2.518"}))
    refute drawn.(view, "#update-all") == offer

    say(view, state(:stopped, [machine("homebox", :done), machine("annex", :failed)]))
    refute drawn.(view, "#update-retry") == offer
  end

  test "a machine that failed is named with one Retry, one out of reach with none", %{conn: conn} do
    away = machine("shed", :offline, "It takes the build when it is back.")
    view = page(conn, state(:stopped, [machine("homebox", :done), away]))
    assert has_element?(view, "#update-says", "1 of 2 on 0.2.517")
    assert has_element?(view, "#update-says", "shed offline")
    refute has_element?(view, "#update-retry")

    failed = machine("annex", :failed, "It could not fetch the build.")
    say(view, state(:stopped, [machine("homebox", :done), failed, away]))
    assert has_element?(view, "#update-says", "annex failed, shed offline")
    assert has_element?(view, "#update-retry", "Retry")
    assert has_element?(view, "#update-sheet", "It could not fetch the build.")
  end

  test "the arrow holds what is new, each machine and the files the tap approves", %{conn: conn} do
    compare = "https://github.com/iautom8things/ontic/compare/b...a"
    change = %{commit: "a", files: ["bin/ontic"], compare: compare}
    machines = [machine("homebox", :behind)]

    view =
      page(conn, state(:offer, machines, %{changes: [change], news: ["Times read in AM and PM"]}))

    assert has_element?(view, "#update-sheet", "Times read in AM and PM")
    assert has_element?(view, "#update-sheet li", "homebox")
    assert has_element?(view, "#update-sheet", "bin/ontic")
    assert has_element?(view, "#update-approves", "Updating also approves these files.")
    assert has_element?(view, "#update-restarts", "at most 30 minutes")
    assert has_element?(view, "#update-sheet a[href='#{compare}']")

    say(view, state(:offer, machines))
    refute has_element?(view, "#update-approves")
  end

  test "right under its version stands what a build brings, and what is the same each time stands last",
       %{conn: conn} do
    offer = fn version, news ->
      state(:offer, [machine("homebox", :behind)], %{version: version, news: news})
    end

    # What the sheet of `place` says, in the order one reads it.
    reads = fn view, place ->
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("##{place}-sheet :is(h2, h3, p, li)")
      |> Enum.map(&(&1 |> LazyHTML.text() |> String.split() |> Enum.join(" ")))
    end

    view = page(conn, offer.("0.2.517", ["Times read in AM and PM", "Drafts keep their text"]))

    for place <- ["update", "phone-update"] do
      assert [
               "New in 0.2.517",
               "Times read in AM and PM",
               "Drafts keep their text",
               "Machines" | rest
             ] =
               reads.(view, place)

      assert List.last(rest) == "Each machine waits for its agents, at most 30 minutes."
    end

    say(view, offer.("0.2.518", ["The search finds old threads"]))

    for place <- ["update", "phone-update"] do
      assert ["New in 0.2.518", "The search finds old threads", "Machines" | _] =
               reads.(view, place)
    end
  end

  test "each machine that needs the owner says why, and only a tap that can help is offered", %{
    conn: conn
  } do
    by_hand = machine("shed", :by_hand, "Approve updates on shed.")
    view = page(conn, state(:stopped, [machine("homebox", :done), by_hand]))
    assert has_element?(view, "#update-says", "shed by hand")
    assert has_element?(view, "#update-sheet", "Approve updates on shed.")
    refute has_element?(view, "#update-retry")

    asks = machine("annex", :asks, "Its release files changed since you tapped.")
    say(view, state(:stopped, [machine("homebox", :done), asks]))
    assert has_element?(view, "#update-says", "annex needs you")
    assert has_element?(view, "#update-retry", "Update")
  end

  describe "with the server" do
    setup do
      dir = UpdaterStub.install!(UpdaterStub.approval())
      assert eventually(fn -> Machine.status() != nil end)
      server = UpdaterStub.everywhere!()
      assert eventually(fn -> Everywhere.state().show == :offer end)
      {:ok, dir: dir, server: server}
    end

    test "one tap approves the files on the page and starts, on every page that is open", %{
      conn: conn,
      dir: dir,
      server: server
    } do
      UpdaterStub.says!(dir, "approve", %{work: "installing"})
      {:ok, view, _html} = live(conn, "/projects")
      {:ok, other, _html} = live(conn, "/workers")
      assert has_element?(other, "#update-all", "Update to 0.2.51")
      view |> element("#update-all") |> render_click()
      assert has_element?(view, "#update-says", "Updating 1 of 1")
      assert eventually(fn -> has_element?(other, "#update-says", "Updating 1 of 1") end)
      assert eventually(fn -> UpdaterStub.asked(dir) == ["approve " <> UpdaterStub.commit()] end)
      # Its answer must not come after this test, when it would reach the machine of the others.
      assert eventually(fn -> :sys.get_state(server).tasks == %{} end)
    end

    test "a tap on what is no longer on the page updates nothing", %{conn: conn, dir: dir} do
      {:ok, view, _html} = live(conn, "/projects")
      render_click(element(view, "#update-all"), %{"seen" => "older"})
      assert has_element?(view, "#update-refused", "This changed just now. Tap again.")
      assert has_element?(view, "#update-all")
      assert UpdaterStub.asked(dir) == []
    end
  end
end
