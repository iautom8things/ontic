defmodule OnticWeb.MachineUpdatesTest do
  # The updates of this machine on /instances, in Settings and on Home, with a
  # stand-in for its updater.
  use OnticWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Ontic.RuntimeCase, only: [eventually: 1]

  alias Ontic.Fleet.Remote
  alias Ontic.UpdaterStub
  alias Ontic.Updates.Machine

  @moduletag :web_pages
  @moduletag spec: "ontic.web.shell.req.machine_updates"

  setup :register_and_log_in_owner

  # Home draws the first waiting row open already.
  defp open(view, id) do
    if !has_element?(view, "#object-" <> id),
      do: view |> element("#waiting-row-#{id}-open") |> render_click()
  end

  defp machines(conn, status) do
    dir = UpdaterStub.install!(status)
    assert eventually(fn -> Machine.status() != nil end)
    {:ok, view, _html} = live(conn, ~p"/instances")
    render_async(view)
    {dir, view}
  end

  defp press(view, id), do: view |> element("#machine-update-" <> id) |> render_click()

  test "the row says what runs and what waits, and its buttons ask the updater", %{conn: conn} do
    {dir, view} = machines(conn, %{})
    assert has_element?(view, "#machine-update-runs", "0.2.50")
    assert has_element?(view, "#machine-update-lamp", "Up to date")
    assert has_element?(view, "#machine-update-automatic", "On")
    refute has_element?(view, "#machine-update-approve")
    refute render(view) =~ "port 4858"

    UpdaterStub.says!(dir, "pause", %{automatic: "paused", paused_until: "2026-12-27T14:00:00Z"})
    render_click(view, "machine-update", %{ask: "pause", hours: 72})
    assert has_element?(view, "#machine-update-automatic", "Paused until")
    # A pause stops only what goes in by itself.
    assert has_element?(view, "#machine-update-now")

    UpdaterStub.says!(dir, "resume", %{})
    press(view, "resume")

    assert has_element?(view, "#machine-update-pause-168", "For a week")
    render_click(view, "machine-update", %{ask: "pause", hours: 0})
    press(view, "back")

    UpdaterStub.says!(dir, "now", %{
      waiting: %{why: "building", text: "GitHub is still building aaaaaaa."}
    })

    press(view, "now")

    assert has_element?(
             view,
             "#machine-update-waiting",
             "GitHub is still building aaaaaaa. 0.2.50 is the newest build for this machine so far."
           )

    assert UpdaterStub.asked(dir) == ["pause 72", "resume", "pause", "back", "now"]

    UpdaterStub.refuses!(dir, "Unit ontic-update.service was already loaded")
    press(view, "now")
    assert render(view) =~ "An update is already under way."
  end

  test "GitHub's limit reads as what it is, also while the updater keeps the request", %{
    conn: conn
  } do
    raw = "ontic-fetch: HTTPError: HTTP Error 403: rate limit exceeded"
    {_dir, view} = machines(conn, %{work: "waiting", waiting: %{why: "other", text: raw}})
    assert has_element?(view, "#machine-update-lamp", "Waiting for GitHub")
    assert has_element?(view, "#machine-update-waiting", "It tries again within the hour.")
    refute render(view) =~ "HTTP Error"
    # Nothing waits for quiet, so there is nothing to restart into.
    refute has_element?(view, "#machine-update-restart")
  end

  test "a build that waits for quiet can go in at once", %{conn: conn} do
    waiting = %{why: "quiet", text: "0.2.51 waits until Ontic is quiet: 2 sessions still busy."}
    {dir, view} = machines(conn, %{})
    refute has_element?(view, "#machine-update-restart")

    UpdaterStub.says!(dir, "now", %{work: "waiting", waiting: waiting})
    press(view, "now")
    assert has_element?(view, "#machine-update-waiting", "2 sessions still busy")
    assert has_element?(view, "#machine-update-restart-note")

    UpdaterStub.says!(dir, "restart", %{work: "installing"})
    press(view, "restart")
    refute has_element?(view, "#machine-update-restart")
    assert UpdaterStub.asked(dir) == ["now", "restart"]
  end

  test "an approval names the files and the changes, and goes for that commit", %{conn: conn} do
    {dir, view} = machines(conn, UpdaterStub.approval())
    assert has_element?(view, "#machine-update-lamp[data-lamp=turn]", "Needs your approval")
    assert has_element?(view, "#machine-update-files", "packaging/build.py")

    assert has_element?(
             view,
             "#machine-update-files-compare[href='https://github.com/iautom8things/ontic/compare/b...a']"
           )

    assert has_element?(view, "#rail-settings [data-update-available]")
    refute has_element?(view, "#machine-update-now")

    # Another build took its place after the page drew this one.
    newer = put_in(UpdaterStub.approval().waiting.commit, String.duplicate("d", 40))
    UpdaterStub.says!(dir, "status", newer)
    UpdaterStub.says!(dir, "approve", Map.put(newer, :work, "waiting"))
    press(view, "approve")
    assert has_element?(view, "#machine-update-lamp", "Approved")
    refute has_element?(view, "#machine-update-approve")
    assert UpdaterStub.asked(dir) == ["approve " <> UpdaterStub.commit()]
  end

  test "Settings shows the same row in place of the git checkout's", %{conn: conn} do
    Req.Test.stub(Ontic.Req, &Req.Test.transport_error(&1, :econnrefused))
    dir = UpdaterStub.install!(UpdaterStub.approval())
    assert eventually(fn -> Machine.status() != nil end)
    {:ok, view, _html} = live(conn, ~p"/updates")
    render_async(view)
    assert has_element?(view, "#builds-failure-message", "could not connect to GitHub")

    Ontic.NightliesStub.github!()
    view |> element("#retry-builds") |> render_click()
    render_async(view)
    refute has_element?(view, "#builds-failure")
    assert has_element?(view, "#build-0-2-51 a[href$='/pull/50']", "Open a preview")
    assert has_element?(view, "#build-0-2-51", "Not installed yet")
    refute has_element?(view, "#update-status")
    UpdaterStub.says!(dir, "check", %{work: "checking"})
    press(view, "check")
    assert has_element?(view, "#machine-update-lamp", "Checking")
    assert has_element?(view, "#changelog")
  end

  @tag spec: "ontic.attention.machine_updates"
  test "Home has no card and no count of an update, here or on a linked machine", %{conn: conn} do
    Ontic.FleetStub.use_stub!()
    UpdaterStub.install!(Map.merge(UpdaterStub.approval(), UpdaterStub.failure()))
    assert eventually(fn -> Machine.status() != nil end)
    Ontic.FleetStub.peer!("shed", %{status: :online, snapshot: waits_there(true)})
    kinds = for row <- Ontic.Attention.state().rows, do: row.kind
    refute :update_approval in kinds or :update_failed in kinds
    {:ok, view, _html} = live(conn, ~p"/")
    refute render_async(view) =~ "Update failed"
    refute has_element?(view, "[data-kind=update_approval], [data-kind=update_failed]")
  end

  # A build waits on the linked machine, which lets this one update it or not.
  defp waits_there(may?) do
    runs = %{runs: %{version: "0.2.40", commit: "b"}, automatic: "on"}

    %{
      "updates" =>
        UpdaterStub.approval() |> Map.merge(runs) |> Jason.encode!() |> Jason.decode!(),
      "capabilities" => %{"updates" => may?}
    }
  end

  @tag spec: "ontic.web.shell.req.linked_updates"
  test "no button approves what only the other machine can", %{conn: conn} do
    Ontic.FleetStub.use_stub!()
    Ontic.FleetStub.peer!("shed", %{status: :online, snapshot: waits_there(false)})
    {:ok, view, _html} = live(conn, ~p"/instances")
    render_async(view)
    assert has_element?(view, "#peer-update-shed-elsewhere", "Approve updates on shed.")
    refute has_element?(view, "#peer-update-shed button")
  end

  @tag spec: "ontic.web.shell.req.linked_updates"
  test "the refusal of an older Ontic says where to approve", %{conn: conn} do
    Ontic.FleetStub.use_stub!()

    Ontic.FleetStub.online!("annex", Map.delete(waits_there(nil), "capabilities"), fn conn ->
      conn
      |> Plug.Conn.put_status(403)
      |> Req.Test.json(%{error: "Nothing by that name is shared with your machine."})
    end)

    {:ok, view, _html} = live(conn, ~p"/instances")
    render_async(view)
    view |> element("#peer-update-annex-approve") |> render_click()
    render_async(view)
    assert has_element?(view, "#peer-update-annex-elsewhere", "Approve updates on annex.")
    refute has_element?(view, "#peer-update-annex button")

    # It holds through a new snapshot of that build and a reload of the links.
    peer = Ontic.Fleet.Store.get("annex")
    Ontic.Fleet.Store.replace([Map.delete(peer, :refused_update)])
    peer = Ontic.Fleet.Store.get("annex")
    refute Remote.updates_from_here?(put_in(peer, [:snapshot, "at"], "later"))
    # A new build is asked again, and one that says so is believed.
    assert Remote.updates_from_here?(put_in(peer, [:snapshot, "build"], %{"sha" => "new"}))

    assert Remote.updates_from_here?(
             put_in(peer, [:snapshot, "capabilities"], %{"updates" => true})
           )
  end

  # A linked machine whose build waits for approval. Each request it gets comes to the test.
  defp linked! do
    Ontic.FleetStub.use_stub!()
    test = self()

    updates =
      UpdaterStub.approval()
      |> Map.merge(%{
        runs: %{version: "0.2.50", commit: "b"},
        back: %{version: "0.2.49", commit: "c"}
      })
      |> Map.put(:automatic, "on")

    Ontic.FleetStub.online!("annex", %{"updates" => updates}, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test, {conn.request_path, Jason.decode!(body)})
      Req.Test.json(conn, updates)
    end)
  end

  @tag spec: "ontic.web.shell.req.linked_updates"
  test "Settings has the row of a linked machine too, with what the build there brings", %{
    conn: conn
  } do
    Ontic.NightliesStub.github!()
    {:ok, _builds} = Ontic.Updates.Nightlies.know(["0.2.51"])
    linked!()
    Ontic.FleetStub.peer!("shed", %{status: :online, snapshot: %{}})

    {:ok, page, _html} = live(conn, ~p"/updates")
    assert has_element?(page, "#peer-update-annex-lamp", "Needs your approval")
    assert has_element?(page, "#peer-builds-annex", "Open a preview")
    assert has_element?(page, "#updates-not-listed", "Updates on shed are not listed here.")
    page |> element("#peer-update-annex-approve") |> render_click()
    assert_receive {"/peer/v1/operator/updates", %{"ask" => "approve"}}
  end

  @tag spec: "ontic.web.threads.req.build_links"
  test "a link to one build shows what it changed first, also an old one", %{conn: conn} do
    UpdaterStub.install!(UpdaterStub.approval())
    Ontic.NightliesStub.github!()
    {:ok, _builds} = Ontic.Updates.Nightlies.know(["0.2.51"])
    {:ok, page, _html} = live(conn, ~p"/updates?build=0.2.51")
    assert has_element?(page, "#asked-build h3", "0.2.51")
    assert has_element?(page, "#asked-build", "Open a preview")
    {:ok, page, _html} = live(conn, ~p"/updates?build=0.1.7")
    assert has_element?(page, "#asked-build", "no list of what build 0.1.7 changed")
    {:ok, page, _html} = live(conn, ~p"/updates?build=x")
    refute has_element?(page, "#asked-build")
  end

  @tag spec: "ontic.web.shell.req.linked_updates"
  test "a linked machine has the same row, and its buttons ask that machine", %{conn: conn} do
    linked!()

    {:ok, view, _html} = live(conn, ~p"/instances")
    render_async(view)
    refute has_element?(view, "#machine-update")
    assert has_element?(view, "#peer-update-annex-lamp", "Needs your approval")
    view |> element("#peer-update-annex-approve") |> render_click()
    assert_receive {"/peer/v1/operator/updates", %{"ask" => "approve", "commit" => commit}}
    assert commit == UpdaterStub.commit()
    assert render(view) =~ "Approved."
    view |> element("#peer-update-annex-back") |> render_click()
    assert_receive {"/peer/v1/operator/updates", %{"ask" => "back"}}
    render_click(view, "machine-update", %{ask: "pause", hours: 168, machine: "annex"})
    assert_receive {"/peer/v1/operator/updates", %{"ask" => "pause", "hours" => 168}}

    # Out of reach, it keeps what it said last and takes no tap.
    Ontic.Fleet.Store.update("annex", &Map.put(&1, :status, :offline))
    send(view.pid, {:fleet_changed, "annex", :status})
    assert has_element?(view, "#peer-update-annex-lamp", "Offline")
    assert has_element?(view, "#peer-update-annex-back[disabled]")
    refute has_element?(view, "#peer-update-annex-pause")
  end
end
