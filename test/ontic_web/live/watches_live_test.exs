defmodule OnticWeb.WatchesLiveTest do
  # /watches (ontic.web.shell.req.watches_page): what agents subscribed to in other services,
  # read from a made-up service, with its two tabs, the switch, the drawer and the filters.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages
  @moduletag spec: "ontic.web.shell.req.watches_page"

  import Ecto.Query, only: [from: 2]
  import Ontic.EventsStub, only: [event: 2, install!: 1]
  import Ontic.RuntimeCase, only: [eventually: 1]
  import Phoenix.LiveViewTest

  alias Ontic.{Events, Repo, ToolsHelpers}
  alias Ontic.Events.{Delivery, Subscription}
  alias OnticWeb.DomainFocus

  setup :register_and_log_in_owner

  setup do
    ToolsHelpers.clean_secrets(%{})
    seeded = ToolsHelpers.seed!()
    says([])
    seeded
  end

  defp says(events),
    do: install!(fn _wanted, _cursor -> {:ok, %{events: events, cursor: %{}, more?: false}} end)

  defp subscribe!(agent, filter) do
    {:ok, s} =
      Events.subscribe({:agent, agent.id}, :owner, %{"provider" => "harbor", "filter" => filter})

    :ok = Events.read(s.source_id)
    s
  end

  defp open(conn) do
    {:ok, view, _html} = live(conn, ~p"/watches")
    render_async(view)
    view
  end

  defp schedules(conn) do
    {:ok, view, _html} = live(conn, ~p"/schedules")
    render_async(view)
    view
  end

  test "with no service to connect Schedules is as it was, and nothing leads to Watches",
       %{conn: conn} do
    Ontic.TestEnv.put(Events, [])
    view = schedules(conn)
    assert has_element?(view, "h1", "Schedules")
    assert has_element?(view, "a#nav-schedules[href='/schedules']")
    refute has_element?(view, "#watches-tabs, a[href='/watches']")

    view = open(conn)
    assert has_element?(view, "#watches-empty", "not connected to another service")
    refute has_element?(view, "#watches-tabs, #watches-connect")

    {:ok, view, _html} = live(conn, ~p"/settings")
    refute has_element?(view, "#services-h, a[href='/watches']")
  end

  test "a service that can be connected brings the name and the tabs, and one button leads to it",
       %{conn: conn} do
    view = schedules(conn)
    assert has_element?(view, "h1", "Watches")
    assert has_element?(view, "a#nav-schedules[href='/watches']")
    assert has_element?(view, "#watches-tab-subscriptions[href='/watches']")
    refute has_element?(view, "#watches-tab-subscriptions", "0")

    view = open(conn)
    assert has_element?(view, "#watches-tab-subscriptions[aria-current=page]")
    refute has_element?(view, "#event-sources, #watches-filters, #subscriptions")

    {:ok, view, _html} =
      view |> element("#watches-connect") |> render_click() |> follow_redirect(conn)

    render_async(view)
    assert has_element?(view, "#services-h", "Services")
    assert has_element?(view, "#service-harbor", "northstar, as robin")
    assert has_element?(view, "#service-harbor", "home, as robin")
    assert has_element?(view, "#settings-watches[href='/watches']", "Open Watches")
  end

  test "both tabs count the subscriptions, and with none open the page says to ask an agent",
       %{conn: conn, pm: pm} do
    s = subscribe!(pm, %{})
    view = schedules(conn)
    assert has_element?(view, "h1", "Watches")
    assert has_element?(view, "a#nav-schedules[href='/watches']")
    assert has_element?(view, "#watches-tab-schedules[aria-current=page]", "Schedules")
    assert has_element?(view, "#watches-tab-subscriptions[href='/watches']", "1")
    assert has_element?(open(conn), "#watches-tab-subscriptions[aria-current=page]", "1")

    Repo.delete!(s)
    view = open(conn)
    assert has_element?(view, "#watches-empty", "Ask one to subscribe")
    refute has_element?(view, "#watches-connect")
  end

  test "a row says what it hears, the drawer shows each match, and an open page follows",
       %{conn: conn, pm: pm} do
    s = subscribe!(pm, %{"resources" => ["release-ops"], "text_any" => ["slow"]})
    view = open(conn)
    row = "#subscription-" <> s.id
    assert has_element?(view, row, ~s(release-ops: "slow"))
    assert has_element?(view, row, "Wakes " <> pm.name)
    assert has_element?(view, row, "No matches yet")
    assert has_element?(view, "#event-sources", "Harbor")
    assert has_element?(view, "#watches-ask-phone")

    view |> element("#subscription-open-" <> s.id) |> render_click()
    assert has_element?(view, "#subscription-matches-empty")

    says([
      event("a", url: "https://harbor.test/a"),
      event("b", url: "javascript:alert(1)", actor: "Lee", outside?: false)
    ])

    :ok = Events.read(s.source_id)
    assert eventually(fn -> has_element?(view, row, "2 today") end)
    assert has_element?(view, "#subscription-sheet li", "Says slow")
    assert has_element?(view, "#subscription-matches li", "new message")
    assert has_element?(view, "#subscription-matches li", "From outside, sent without its text")
    assert has_element?(view, "#subscription-matches a[href='https://harbor.test/a']")
    refute render(view) =~ "javascript:alert"

    Repo.update_all(from(d in Delivery, where: d.subscription_id == ^s.id),
      set: [status: :failed, reason: "the thread is archived"]
    )

    Events.changed(s.source_id)

    assert eventually(fn ->
             has_element?(view, row, "The last one did not arrive: the thread is archived")
           end)
  end

  test "the switch pauses and resumes, and one that ended stays with its reason",
       %{conn: conn, pm: pm} do
    s = subscribe!(pm, %{})
    view = open(conn)
    row = "#subscription-" <> s.id
    assert has_element?(view, row, "Everything")

    view |> element("#subscription-switch-" <> s.id) |> render_click()
    render_async(view)
    assert Repo.reload!(s).status == :paused
    assert has_element?(view, row, "Paused")
    refute has_element?(view, "#event-sources")

    view |> element("#subscription-switch-" <> s.id) |> render_click()
    render_async(view)
    assert has_element?(view, row, "Starting")

    render_hook(view, "ctx_open", %{"row" => "subscription-" <> s.id})
    assert has_element?(view, "#watches-ctx-menu", "Unsubscribe")
    render_hook(view, "unsubscribe", %{"id" => s.id})
    render_async(view)
    assert %Subscription{status: :ended} = Repo.reload!(s)
    assert has_element?(view, row, "Unsubscribed")
    refute has_element?(view, "#subscription-switch-" <> s.id)
    assert has_element?(view, "#watches-tab-subscriptions", "0")
  end

  test "filters and the focus narrow the list", %{conn: conn, pm: pm} do
    s = subscribe!(pm, %{})
    view = open(conn)

    view |> element("#watches-filters") |> render_change(%{"state" => "paused"})
    assert has_element?(view, "#watches-none")
    view |> element("#watches-filters-clear") |> render_click()
    assert has_element?(view, "#subscription-" <> s.id)

    :ok = DomainFocus.set(:personal)
    on_exit(fn -> DomainFocus.set(:all) end)
    render_async(view)
    assert eventually(fn -> has_element?(view, "#watches-empty") end)
  end
end
