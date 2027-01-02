defmodule OnticWeb.SetupPageLiveTest do
  # The page around the frame with a setup page of a linked machine.
  use OnticWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias Ontic.Fleet.Store
  alias Ontic.FleetStub

  @moduletag :web_pages
  @moduletag spec: "ontic.web.shell.req.setup_page_frame"

  @page "/instances/annex/setup/settings"

  setup :register_and_log_in_owner

  setup do
    FleetStub.use_stub!()
    :ok
  end

  # Annex, which answers `status` when it is asked for a pass.
  defp annex!(status \\ fn -> 204 end, can \\ %{"setup_pages" => true, "settings" => true}) do
    FleetStub.online!("annex", %{"capabilities" => can}, fn
      %{request_path: "/peer/v1/page/pass"} = conn -> Plug.Conn.send_resp(conn, status.(), "")
      conn -> Plug.Conn.send_resp(conn, 404, "")
    end)
  end

  defp retry(view) do
    view |> element("#setup-page-retry") |> render_click()
    render_async(view)
  end

  defp told(view, what) do
    view |> element("[id^=setup-frame-][phx-hook]") |> render_hook("frame", what)
    render_async(view)
  end

  test "the settings of annex are picked in Settings and stand in a frame", %{conn: conn} do
    annex!()
    {:ok, settings, _html} = live(conn, "/settings")
    settings |> element("#settings-machine button", "annex") |> render_click()
    assert_redirect(settings, @page)

    {:ok, view, _html} = live(conn, @page)
    assert has_element?(view, "iframe[src='/peer-ui/annex/settings']")
    assert has_element?(view, "#settings-machine [aria-checked=true]", "annex")
    view |> element("#settings-machine button[aria-checked=false]") |> render_click()
    assert_redirect(view, "/settings")
  end

  test "while annex is away the frame stays and takes no taps, and goes on by itself", %{
    conn: conn
  } do
    annex!()
    {:ok, view, _html} = live(conn, @page)
    told(view, %{"live" => false})
    assert has_element?(view, "#setup-page-away", "annex does not answer")
    assert has_element?(view, "#setup-frame-0[inert] iframe")

    told(view, %{"live" => true})
    refute has_element?(view, "#setup-page-away")
    assert has_element?(view, "#setup-frame-0:not([inert]) iframe")
  end

  # The frame does not show the links of annex, which name other machines.
  test "from Settings and from the drawer one more tap opens the page here for the rest", %{
    conn: conn
  } do
    annex!()
    {:ok, settings, _html} = live(conn, "/settings")
    settings |> element("#settings-machine button", "annex") |> render_click()
    {picked, _flash} = assert_redirect(settings)

    {:ok, instances, _html} = live(conn, "/instances?item=annex")
    render_async(instances)
    instances |> element("#peer-sheet-settings") |> render_click()
    {from_drawer, _flash} = assert_redirect(instances)

    for way <- [picked, from_drawer] do
      {:ok, view, _html} = live(conn, way)
      view |> element("#setup-page-more", "More settings of annex") |> render_click()
      assert_redirect(view, "/instances/annex/settings")
    end

    {:ok, rest, _html} = live(conn, "/instances/annex/settings")
    assert has_element?(rest, "#settings-machine [aria-checked=true]", "annex")
  end

  test "the page around the frame follows it, and Back leads to the settings there", %{conn: conn} do
    annex!()
    {:ok, view, _html} = live(conn, @page)
    told(view, %{"at" => "/domains"})
    assert_patch(view, "/instances/annex/setup/domains")
    assert page_title(view) =~ "Domains and spaces"
    assert has_element?(view, "#page-bar a[href='#{@page}']", "Settings")

    # A tab is a page of its own, and the address keeps what is open in it.
    told(view, %{"at" => "/instances?tab=mcp&item=jira"})
    assert_patch(view, "/instances/annex/setup/instances?tab=mcp&item=jira")
    assert page_title(view) =~ "Harnesses and MCP"
    told(view, %{"at" => "/instances"})
    assert page_title(view) =~ "annex"
    {:ok, tab, _html} = live(conn, "/instances/annex/setup/instances?tab=mcp")
    assert has_element?(tab, "iframe[src='/peer-ui/annex/instances?tab=mcp']")

    # An older Ontic there has no such page.
    {:ok, view, _html} = live(conn, "/instances/annex/setup/domains")
    assert has_element?(view, "iframe[src='/peer-ui/annex/domains']")
    view |> element("[id^=setup-frame-][phx-hook]") |> render_hook("frame", %{"empty" => true})
    assert_redirect(view, @page)
  end

  @evals "/instances/annex/setup/evals"

  test "Evals of annex are picked in Evals and stand in a frame, with the query of their address",
       %{conn: conn} do
    annex!(fn -> 204 end, %{"setup_pages" => true, "experiments" => true})
    {:ok, here, _html} = live(conn, "/evals")
    here |> element("#studio-machine button", "annex") |> render_click()
    assert_redirect(here, @evals)

    {:ok, view, _html} = live(conn, @evals)
    assert has_element?(view, "iframe[src='/peer-ui/annex/evals']")
    assert has_element?(view, "#settings-machine [aria-checked=true]", "annex")
    assert has_element?(view, "#rail [aria-current=page]", "Evals")

    view
    |> element("[id^=setup-frame-][phx-hook]")
    |> render_hook("frame", %{"at" => "/evals/e-1/build/2?view=judges"})

    assert_patch(view, @evals <> "/e-1/build/2?view=judges")
    assert page_title(view) =~ "Experiment"
    assert has_element?(view, "#page-bar", "Pair 2")
    assert has_element?(view, "#page-bar a[href='#{@evals}/e-1']", "Experiment")
    assert has_element?(view, "#setup-page-where a[href='/instances?item=annex']", "Open annex")
    refute has_element?(view, "#settings-machine")

    # The same after a reload, and from the page of an agent there.
    for {path, back} <- [
          {"/e-1/build/2?view=judges", @evals <> "/e-1"},
          {"/new?agent=shop", "/instances/annex/agents/shop"},
          {"/sweeps/shop", "/instances/annex/agents/shop"}
        ] do
      {:ok, view, _html} = live(conn, @evals <> path)
      assert has_element?(view, "iframe[src='/peer-ui/annex/evals#{path}']")
      assert has_element?(view, "#page-bar a[href='#{back}']")
    end

    {:ok, view, _html} = live(conn, @evals)
    view |> element("#settings-machine button[aria-checked=false]") |> render_click()
    assert_redirect(view, "/evals")
  end

  test "where Evals of annex get no frame, the pages here show them", %{conn: conn} do
    copy = "/instances/annex/evals/e-1?start=1"

    status = start_supervised!({Agent, fn -> 204 end})
    annex!(fn -> Agent.get(status, & &1) end)

    # Its Ontic has no such page yet.
    {:ok, view, _html} = live(conn, @evals <> "/e-1?start=1")
    view |> element("[id^=setup-frame-][phx-hook]") |> render_hook("frame", %{"empty" => true})
    assert_redirect(view, copy)

    # Annex took the frame away while it was open, or before.
    {:ok, view, _html} = live(conn, @evals <> "/e-1?start=1")
    Agent.update(status, fn _ -> 403 end)
    view |> element("[id^=setup-frame-][phx-hook]") |> render_hook("frame", %{"live" => false})
    assert_redirect(view, copy)

    Store.update("annex", &put_in(&1, [:snapshot, "capabilities", "setup_pages"], false))
    assert {:error, {:live_redirect, %{to: ^copy}}} = live(conn, @evals <> "/e-1?start=1")
  end

  @board "/instances/annex/setup/projects/garden/board"

  # Annex with the project Garden, which this machine has too when both know the same repo.
  defp garden!(repo \\ "example.com/me/garden", handover? \\ false) do
    lead = %{"slug" => "garden", "name" => "Garden", "domain" => "work", "repo" => repo}
    can = %{"setup_pages" => true, "settings" => true}
    snapshot = %{"capabilities" => can, "leads" => [lead]}

    FleetStub.online!("annex", snapshot, fn
      %{request_path: "/peer/v1/page/pass"} = conn ->
        Plug.Conn.send_resp(conn, 204, "")

      %{request_path: "/peer/v1/projects/garden"} = conn ->
        Req.Test.json(conn, %{
          "slug" => "garden",
          "name" => "Garden",
          "domain" => "work",
          "handover" => handover?,
          "boards" => [%{"slug" => "garden", "name" => "garden", "domain" => "work"}]
        })

      conn ->
        conn |> Plug.Conn.put_status(404) |> Req.Test.json(%{"error" => "no project orchard"})
    end)
  end

  test "the Board of a project of annex stands in a frame, between its other tabs", %{conn: conn} do
    garden!()

    # The tab, and each old link to it.
    old = "/instances/annex/projects/garden?tab=tickets"
    assert {:error, {:live_redirect, %{to: @board}}} = live(conn, old)

    {:ok, view, _html} = live(conn, @board)
    render_async(view)
    assert has_element?(view, "iframe[src='/peer-ui/annex/projects/garden/board']")
    assert has_element?(view, "#setup-page-head h1", "Garden on annex")
    refute has_element?(view, "#setup-page-own")
    assert has_element?(view, "iframe[title='Board of Garden on annex']")
    assert has_element?(view, "#page-bar", "Board on annex")
    assert has_element?(view, "#tab-tickets[aria-selected=true]", "Board")
    view |> element("#tab-work") |> render_click()
    assert_redirect(view, "/instances/annex/projects/garden?tab=work")

    # A project that annex does not have. Its page says so, and nothing around it says otherwise.
    {:ok, view, _html} = live(conn, "/instances/annex/setup/projects/orchard/board")
    render_async(view)
    assert has_element?(view, "iframe")
    refute has_element?(view, "#setup-page-head")
  end

  test "an annex without the page keeps the Board tab here, and nothing leads back and forth", %{
    conn: conn
  } do
    garden!()
    {:ok, view, _html} = live(conn, @board)
    view |> element("[id^=setup-frame-][phx-hook]") |> render_hook("frame", %{"empty" => true})
    {copy, _flash} = assert_redirect(view)
    {:ok, view, _html} = live(conn, copy)
    render_async(view)
    assert has_element?(view, "#tab-tickets[aria-selected=true]")
    refute has_element?(view, "iframe")
  end

  @backfill "/instances/annex/setup/projects/garden/backfill"

  @tag spec: "ontic.web.project.req.framed_backfill"
  test "the Backfill of a project of annex stands in a frame, and an old link leads there", %{
    conn: conn
  } do
    garden!()
    {:ok, old, _html} = live(conn, "/instances/annex/projects/garden?tab=backfill&step=digest")
    assert {to, _flash} = assert_redirect(old, 5_000)
    assert to == @backfill <> "?step=digest"

    {:ok, view, _html} = live(conn, to)
    render_async(view)
    assert has_element?(view, "iframe[src='/peer-ui/annex/projects/garden/backfill?step=digest']")
    assert has_element?(view, "iframe[title='Backfill of Garden on annex']")
    assert has_element?(view, "#setup-page-project", "This is the backfill on annex")
    assert has_element?(view, "#page-bar", "Backfill on annex")
    assert has_element?(view, "#tab-backfill[aria-selected=true][href='#{@backfill}']")

    # An annex without the page keeps the tab here, at the same step.
    view |> element("[id^=setup-frame-][phx-hook]") |> render_hook("frame", %{"empty" => true})
    {copy, _flash} = assert_redirect(view)
    {:ok, view, _html} = live(conn, copy)
    for _read <- 1..3, do: render_async(view)
    assert has_element?(view, "#tab-backfill[aria-selected=true]")
    refute has_element?(view, "iframe")
  end

  @tag spec: "ontic.web.project.req.framed_backfill"
  test "a link to the Backfill of a project with a handover opens that tab", %{conn: conn} do
    garden!("example.com/me/garden", true)
    {:ok, view, _html} = live(conn, "/instances/annex/projects/garden?tab=backfill")
    for _read <- 1..3, do: render_async(view)
    assert has_element?(view, "#tab-handover[aria-selected=true]")
    refute has_element?(view, "#tab-backfill")
  end

  test "the Board of a project that this machine has too says whose it is", %{conn: conn} do
    root = Ontic.TestTmp.dir!("own-garden")
    {_, 0} = System.cmd("git", ["init", "-q", root])

    {_, 0} =
      System.cmd("git", ~w(-C #{root} remote add origin https://example.com/me/garden.git))

    {:ok, own} =
      Ontic.Projects.create(:owner, %{
        name: "Garden",
        slug: "garden-here",
        domain: :work,
        workdir: root
      })

    {:ok, repo} = Ontic.Projects.Repository.all([own])[own.id]
    garden!(repo)

    {:ok, view, _html} = live(conn, @board)
    render_async(view)
    assert has_element?(view, "#setup-page-head h1", "Garden on annex")
    # Its tabs would open the page here.
    refute has_element?(view, "#project-tabs")
    assert has_element?(view, "#setup-page-own[href='/projects/garden-here?tab=tickets']")

    {:ok, backfill, _html} = live(conn, @backfill)
    render_async(backfill)
    assert has_element?(backfill, "#setup-page-own[href='/projects/garden-here?tab=backfill']")
    refute has_element?(backfill, "#project-tabs")

    {:ok, here, _html} = live(conn, "/projects/garden-here?tab=tickets")
    render_async(here)
    assert has_element?(here, "#boards-there-open-annex[href='#{@board}']")

    view |> element("[id^=setup-frame-][phx-hook]") |> render_hook("frame", %{"empty" => true})
    {copy, flash} = assert_redirect(view)
    assert inspect(flash) =~ "Update annex to open its board here."
    assert {:error, {:live_redirect, %{to: to}}} = live(conn, copy)
    assert to == "/projects/garden-here?tab=tickets"
  end

  test "a refusal gets words in place of the frame, until annex shows it again", %{conn: conn} do
    status = start_supervised!({Agent, fn -> 403 end})
    annex!(fn -> Agent.get(status, & &1) end)
    {:ok, view, _html} = live(conn, @page)

    for what <- [%{"live" => false}, %{"empty" => true}] do
      Agent.update(status, fn _ -> 403 end)
      told(view, what)
      assert has_element?(view, "#setup-page-none", "This machine does not manage all of annex")
      refute has_element?(view, "iframe")

      retry(view)
      refute has_element?(view, "iframe")
      Agent.update(status, fn _ -> 204 end)
      retry(view)
      assert has_element?(view, "iframe")
    end
  end

  test "a machine that does not hand pages over says why", %{conn: conn} do
    annex!(fn -> 403 end, %{"setup_pages" => false})
    {:ok, view, _html} = live(conn, @page)
    assert has_element?(view, "#setup-page-none", "does not manage all of annex")

    Store.update("annex", &Map.merge(&1, %{line: true, enabled: false}))
    {:ok, view, _html} = live(conn, @page)
    assert has_element?(view, "#setup-page-none", "annex only connects to this machine")
  end

  test "turned off in Safety, an open frame goes at once and that machine's own page is offered",
       %{
         conn: conn
       } do
    annex!()
    {:ok, view, _html} = live(conn, @page)
    :ok = Ontic.Safety.Switches.switch(:owner, :setup_pages, false)
    refute has_element?(view, "iframe")
    assert has_element?(view, "#setup-page-none", "You turned that off in Settings, Safety.")
    assert has_element?(view, "#setup-page-none", "Open it on annex.")
    refute has_element?(view, "#setup-page-none :is(button, a)")

    Store.update("annex", &put_in(&1, [:snapshot, "address"], "https://annex.example"))
    {:ok, late, _html} = live(conn, "/instances/annex/setup/instances?tab=mcp")
    there = "#setup-page-there[href='https://annex.example/instances?tab=mcp'][target=_blank]"
    assert has_element?(late, there, "Open in a new tab")
    refute has_element?(late, "#setup-page-none", "Open it on annex.")

    :ok = Ontic.Safety.Switches.switch(:owner, :setup_pages, true)
    render_async(view)
    assert has_element?(view, "iframe[src='/peer-ui/annex/settings']")
  end

  test "a page that could not come is there once annex is back", %{conn: conn} do
    annex!()
    Store.update("annex", &%{&1 | status: :offline})
    {:ok, view, _html} = live(conn, @page)
    send(view.pid, :fleet_refreshed)
    told(view, %{"empty" => true})
    assert has_element?(view, "#setup-page-none", "annex does not answer.")

    Store.update("annex", &%{&1 | status: :online})
    # It asks again by itself, also when it heard of no change.
    send(view.pid, :retry)
    render_async(view)
    assert has_element?(view, "iframe[src='/peer-ui/annex/settings']")

    # What the shell sends its pages 200 ms after a machine changed opens it as well.
    Store.update("annex", &%{&1 | status: :offline})
    send(view.pid, :fleet_refreshed)
    told(view, %{"empty" => true})
    refute has_element?(view, "iframe")
    Store.update("annex", &%{&1 | status: :online})
    send(view.pid, :fleet_refreshed)
    render(view)
    assert has_element?(view, "iframe[src='/peer-ui/annex/settings']")
  end

  test "a link out of the frame opens here, and one with no page here says where it opens", %{
    conn: conn
  } do
    annex!()
    {:ok, view, _html} = live(conn, @page)
    told(view, %{"leave" => "/look"})
    assert has_element?(view, "#toasts", "This opens on annex.")

    view
    |> element("[id^=setup-frame-][phx-hook]")
    |> render_hook("frame", %{"leave" => "/chat/shop"})

    assert_redirect(view, "/instances/annex/chat/shop")
  end
end
