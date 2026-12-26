defmodule OnticWeb.MachineUpdatesTest do
  # The updates of this machine on /instances, in Settings and on Home, with a
  # stand-in for its updater.
  use OnticWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Ontic.RuntimeCase, only: [eventually: 1]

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
    press(view, "pause")
    assert has_element?(view, "#machine-update-automatic", "Paused until")
    refute has_element?(view, "#machine-update-now")

    UpdaterStub.says!(dir, "resume", %{})
    press(view, "resume")

    # Go back asks once more, since Ontic restarts.
    press(view, "back")
    assert has_element?(view, "#machine-update-confirm", "0.2.49")
    press(view, "back-no")
    refute has_element?(view, "#machine-update-confirm")
    press(view, "back")
    press(view, "back-yes")

    UpdaterStub.says!(dir, "now", %{
      waiting: %{why: "building", text: "GitHub is still building aaaaaaa."}
    })

    press(view, "now")
    assert has_element?(view, "#machine-update-waiting", "GitHub is still building aaaaaaa.")
    assert UpdaterStub.asked(dir) == ["pause 24", "resume", "back", "now"]

    UpdaterStub.refuses!(dir, "Unit ontic-update.service was already loaded")
    press(view, "now")
    assert render(view) =~ "An update is already under way."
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
    press(view, "approve")
    assert render(view) =~ "Another build waits now."
    assert UpdaterStub.asked(dir) == []
  end

  test "Settings shows the same row in place of the git checkout's", %{conn: conn} do
    dir = UpdaterStub.install!()
    assert eventually(fn -> Machine.status() != nil end)
    {:ok, view, _html} = live(conn, ~p"/updates")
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

    approval = "update-" <> UpdaterStub.commit()
    open(view, approval)
    assert has_element?(view, "#object-#{approval}-files", "bin/ontic-fetch")
    UpdaterStub.says!(dir, "approve", UpdaterStub.failure())
    view |> element("#object-#{approval}-approve") |> render_click()
    refute has_element?(view, "#waiting-row-" <> approval)
    assert UpdaterStub.asked(dir) == ["approve " <> UpdaterStub.commit()]

    at = DateTime.to_unix(~U[2026-12-20 09:14:00Z])
    failed = "update-failed-#{at}"
    open(view, failed)
    assert has_element?(view, "#object-#{failed}-failure", "0.2.50 runs again")
    assert has_element?(view, "#object-#{failed}-runs", "Ontic 0.2.50 runs now.")
    view |> element("#object-#{failed}-dismiss") |> render_click()
    refute has_element?(view, "#waiting-row-" <> failed)
  end
end
