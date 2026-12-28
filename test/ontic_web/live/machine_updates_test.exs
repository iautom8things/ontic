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
    assert has_element?(view, "#machine-update-waiting", "GitHub is still building aaaaaaa.")
    assert UpdaterStub.asked(dir) == ["pause 72", "resume", "pause", "back", "now"]

    UpdaterStub.refuses!(dir, "Unit ontic-update.service was already loaded")
    press(view, "now")
    assert render(view) =~ "An update is already under way."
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

  test "while a build goes in, the note names no time" do
    UpdaterStub.install!(%{work: "installing"})
    assert eventually(fn -> Machine.status() != nil end)
    machine = %{name: "homebox", status: Machine.status(), down: false, here?: true}

    steps =
      render_component(&OnticWeb.UpdateComponents.machine_steps/1,
        id: "steps",
        row: "update",
        machines: [machine]
      )

    assert steps =~ "Ontic restarts. A large database takes longer."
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
  test "Home approves the build that waits and shows a failure until it is dismissed", %{
    conn: conn
  } do
    dir = UpdaterStub.install!(Map.merge(UpdaterStub.approval(), UpdaterStub.failure()))
    assert eventually(fn -> Machine.status() != nil end)
    {:ok, view, _html} = live(conn, ~p"/")
    render_async(view)

    approval = Ontic.Attention.Row.dom_id(["update", Ontic.Instances.name()])
    steps = "#object-#{approval}-steps"
    open(view, approval)
    assert has_element?(view, "#object-#{approval}-files", "bin/ontic-fetch")
    refute has_element?(view, steps)

    # A refused tap says why, and the same button works.
    UpdaterStub.refuses!(dir, "That already runs.")
    approve = element(view, "#object-#{approval}-approve")
    render_click(approve)
    render_async(view)
    assert has_element?(view, steps, "An update is already under way.")
    File.rm!(Path.join(dir, "refuses"))

    UpdaterStub.says!(dir, "approve", Map.merge(UpdaterStub.failure(), UpdaterStub.quiet()))
    render_click(approve)
    render_async(view)
    refute has_element?(view, "#object-#{approval}-approve")
    assert has_element?(view, steps, "Waiting for")
    UpdaterStub.says!(dir, "restart", %{work: "installing"})
    view |> element(steps <> " button", "Restart now") |> render_click()
    render_async(view)
    assert has_element?(view, steps, "Installing")
    commit = UpdaterStub.commit()
    assert UpdaterStub.asked(dir) == ["approve " <> commit, "approve " <> commit, "restart"]
    UpdaterStub.says!(dir, "status", UpdaterStub.failure())
    send(Ontic.Env.get(:updates_machine), :ask)

    assert eventually(fn ->
             has_element?(
               view,
               "#waiting-row-update-failed-#{DateTime.to_unix(~U[2026-12-20 09:14:00Z])}"
             )
           end)

    at = DateTime.to_unix(~U[2026-12-20 09:14:00Z])
    failed = "update-failed-#{at}"
    open(view, failed)
    assert has_element?(view, "#object-#{failed}-failure", "0.2.50 runs again")
    assert has_element?(view, "#object-#{failed}-runs", "Ontic 0.2.50 runs now.")
    view |> element("#object-#{failed}-dismiss") |> render_click()
    refute has_element?(view, "#waiting-row-" <> failed)
  end

  @tag spec: ["ontic.attention.machine_updates", "ontic.web.shell.req.linked_updates"]
  test "one tap on Home approves for every machine it can reach, and names the others", %{
    conn: conn
  } do
    Ontic.FleetStub.use_stub!()
    test = self()
    dir = UpdaterStub.install!(UpdaterStub.approval())
    assert eventually(fn -> Machine.status() != nil end)

    there = fn status ->
      Map.merge(%{runs: %{version: "0.2.40", commit: "b"}, automatic: "on"}, status)
    end

    older = put_in(UpdaterStub.approval().waiting.commit, String.duplicate("d", 40))
    older = put_in(older.waiting.version, "0.2.49")
    # An older Ontic there says nothing of the approval.
    answer = there.(UpdaterStub.quiet())

    Ontic.FleetStub.online!("annex", %{"updates" => there.(older)}, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test, {:annex, Jason.decode!(body)})
      Req.Test.json(conn, answer)
    end)

    Ontic.FleetStub.peer!("shed", %{
      snapshot: %{
        "updates" => there.(UpdaterStub.approval()) |> Jason.encode!() |> Jason.decode!()
      }
    })

    {:ok, view, _html} = live(conn, ~p"/")
    render_async(view)
    id = "object-" <> Ontic.Attention.Row.dom_id(["update", Ontic.Instances.name()])
    assert has_element?(view, "##{id}-steps-annex", "Waits for your approval")
    assert has_element?(view, "##{id}-steps-shed", "Offline, not approved")

    refute has_element?(view, "[data-kind=update_approval][id^=object-peer-]")

    UpdaterStub.says!(dir, "approve", UpdaterStub.quiet())
    view |> element("##{id}-approve") |> render_click()
    render_async(view)
    # The newest build they were shown goes to both, and each updater compares its files.
    commit = UpdaterStub.commit()
    assert_receive {:annex, %{"ask" => "approve", "commit" => ^commit}}
    assert UpdaterStub.asked(dir) == ["approve " <> commit]
    assert has_element?(view, "##{id}-steps", "Waiting for")
    # The older Ontic keeps no approval, so this one does.
    assert has_element?(view, "##{id}-steps-annex", "Waiting for its agents to pause")
    assert has_element?(view, "##{id}-steps-shed", "Offline, not approved")
    assert has_element?(view, "##{id}-approve[disabled]")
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

  @tag spec: ["ontic.attention.machine_updates", "ontic.web.shell.req.linked_updates"]
  test "a machine that takes no update from here is left out of the tap", %{conn: conn} do
    Ontic.FleetStub.use_stub!()
    test = self()

    Ontic.FleetStub.online!("annex", waits_there(true), fn conn ->
      send(test, {:asked, conn.request_path})
      Req.Test.json(conn, waits_there(true)["updates"])
    end)

    Ontic.FleetStub.peer!("shed", %{status: :online, snapshot: waits_there(false)})
    {:ok, view, _html} = live(conn, ~p"/")
    render_async(view)
    id = "object-" <> Ontic.Attention.Row.dom_id(["update", "annex"])
    assert has_element?(view, "##{id}-steps-shed", "Approve updates on shed.")
    view |> element("##{id}-approve") |> render_click()
    render_async(view)
    assert_receive {:asked, "/peer/v1/operator/updates"}
    refute_received {:asked, "/peer/v1/operator/updates"}
    refute has_element?(view, "##{id}-steps", "did not answer")
  end

  @tag spec: ["ontic.attention.machine_updates", "ontic.web.shell.req.linked_updates"]
  test "no button approves what only the other machine can", %{conn: conn} do
    Ontic.FleetStub.use_stub!()
    Ontic.FleetStub.peer!("shed", %{status: :online, snapshot: waits_there(false)})
    {:ok, view, _html} = live(conn, ~p"/")
    render_async(view)
    id = "object-" <> Ontic.Attention.Row.dom_id(["update", "shed"])
    assert has_element?(view, "##{id}-steps-shed", "Approve updates on shed.")
    assert has_element?(view, "##{id}-machines")
    refute has_element?(view, "##{id}-approve")

    {:ok, view, _html} = live(conn, ~p"/instances")
    render_async(view)
    assert has_element?(view, "#peer-update-shed-elsewhere", "Approve updates on shed.")
    refute has_element?(view, "#peer-update-shed button")
  end

  @tag spec: ["ontic.attention.machine_updates", "ontic.web.shell.req.linked_updates"]
  test "the refusal of an older Ontic says where to approve", %{conn: conn} do
    Ontic.FleetStub.use_stub!()

    Ontic.FleetStub.online!("annex", Map.delete(waits_there(nil), "capabilities"), fn conn ->
      conn
      |> Plug.Conn.put_status(403)
      |> Req.Test.json(%{error: "Nothing by that name is shared with your machine."})
    end)

    {:ok, view, _html} = live(conn, ~p"/")
    render_async(view)
    id = "object-" <> Ontic.Attention.Row.dom_id(["update", "annex"])
    view |> element("##{id}-approve") |> render_click()
    render_async(view)
    assert has_element?(view, "##{id}-steps-annex", "Approve updates on annex.")
    refute has_element?(view, "##{id}-approve")

    {:ok, view, _html} = live(conn, ~p"/instances")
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

  @tag spec: ["ontic.attention.machine_updates", "ontic.web.shell.req.linked_updates"]
  test "a machine that refused is not asked again with the others", %{conn: conn} do
    Ontic.FleetStub.use_stub!()
    dir = UpdaterStub.install!(UpdaterStub.approval())
    assert eventually(fn -> Machine.status() != nil end)
    UpdaterStub.refuses!(dir, "Not now.")
    test = self()

    Ontic.FleetStub.online!("annex", Map.delete(waits_there(nil), "capabilities"), fn conn ->
      # The page also reads what each build changed from GitHub, through the same stub.
      if conn.request_path == "/peer/v1/operator/updates", do: send(test, :asked)

      conn
      |> Plug.Conn.put_status(403)
      |> Req.Test.json(%{error: "Nothing by that name is shared with your machine."})
    end)

    {:ok, view, _html} = live(conn, ~p"/")
    render_async(view)
    id = "object-" <> Ontic.Attention.Row.dom_id(["update", Ontic.Instances.name()])
    view |> element("##{id}-approve") |> render_click()
    render_async(view)
    assert_receive :asked
    view |> element("##{id}-approve") |> render_click()
    render_async(view)
    refute_received :asked
    assert length(UpdaterStub.asked(dir)) == 2
    assert has_element?(view, "##{id}-steps-annex", "Approve updates on annex.")
  end

  @tag spec: "ontic.web.shell.req.linked_updates"
  test "a linked machine has the same row, and its buttons ask that machine", %{conn: conn} do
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
