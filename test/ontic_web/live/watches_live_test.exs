defmodule OnticWeb.WatchesLiveTest do
  # /watches (ontic.web.shell.req.watches_page): what agents subscribed to in other services,
  # read from a made-up service, with its two tabs, the switch, the drawer and the filters.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages
  @moduletag spec: "ontic.web.shell.req.watches_page"

  import Ecto.Query, only: [from: 2]
  import Ontic.EventsStub, only: [event: 2, install!: 1, offer!: 1]
  import Ontic.RuntimeCase, only: [eventually: 1]
  import Phoenix.LiveViewTest

  alias Ontic.{Events, Repo, ToolsHelpers}
  alias Ontic.Events.{Delivery, Subscription}
  alias OnticWeb.{DomainFocus, SubscribeSheet}

  setup :register_and_log_in_owner

  setup context do
    ToolsHelpers.clean_secrets(%{})
    seeded = ToolsHelpers.seed!()
    if context[:not_connected], do: only_offered(), else: says([])
    seeded
  end

  defp says(events),
    do: install!(fn _wanted, _cursor -> {:ok, %{events: events, cursor: %{}, more?: false}} end)

  # The service is there, and nobody connected it.
  defp only_offered,
    do: offer!(fn _wanted, _cursor -> {:ok, %{events: [], cursor: %{}, more?: false}} end)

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

  test "a watched Sentry project has a row that leads to its project", ctx do
    source =
      Repo.insert!(%Events.Source{
        provider: "harbor",
        workspace: "acme",
        login: "acme",
        domain: :work,
        connected: true
      })

    link =
      Repo.insert!(%Ontic.Sentry.Link{
        project_id: ctx.triage.id,
        source_id: source.id,
        home_machine: Ontic.Instances.name(),
        home_gen: 1,
        tenant: "sentry.example/acme",
        sentry_project_id: "41",
        sentry_project_slug: "checkout-api",
        environment: "production",
        status: :shadow,
        board: "/boards/checkout",
        claims_board: "/boards/claims",
        claims_remote: "github.com/acme/claims",
        claim_ticket_id: "chk-1"
      })

    Repo.insert!(%Subscription{
      source_id: source.id,
      target_type: :sentry_link,
      target_id: link.id,
      wish_id: Ecto.UUID.generate(),
      status: :active,
      filter: %{"kinds" => ["place.state"], "resources" => ["41/production"]}
    })

    html = ctx.conn |> open() |> render()
    assert html =~ "checkout-api"
    assert html =~ "/projects/triage"
  end

  @tag :not_connected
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

    {:ok, view, _html} = live(conn, ~p"/settings/services")
    refute has_element?(view, "a[href='/watches']")
  end

  @tag :not_connected
  test "a service that can be connected brings the name and the tabs, and one button leads to it",
       %{conn: conn} do
    accounts = Ontic.EventsStub.accounts(:work)
    Ontic.TestEnv.put(:events_stub_accounts, %{work: [], personal: []})

    view = schedules(conn)
    assert has_element?(view, "h1", "Watches")
    assert has_element?(view, "a#nav-schedules[href='/watches']")
    assert has_element?(view, "#watches-tab-subscriptions[href='/watches']")
    refute has_element?(view, "#watches-tab-subscriptions", "0")

    view = open(conn)
    assert has_element?(view, "#watches-tab-subscriptions[aria-current=page]")
    refute has_element?(view, "#event-sources, #watches-filters, #subscriptions")

    Ontic.TestEnv.put(:events_stub_accounts, %{
      work: accounts,
      personal: [%{workspace: "home", login: "robin"}]
    })

    {:ok, view, _html} =
      view |> element("#watches-connect") |> render_click() |> follow_redirect(conn)

    render_async(view)
    assert has_element?(view, "#page-head h1", "Services")
    assert has_element?(view, "#service-harbor", "northstar, as robin")
    assert has_element?(view, "#service-harbor", "home, as robin")
    assert has_element?(view, "#settings-watches[href='/watches']", "Open Watches")
  end

  @tag :not_connected
  test "a switch in Settings connects a login, and turned off its subscriptions wait",
       %{conn: conn, pm: pm} do
    watches = open(conn)
    watches |> element("#watches-show-off") |> render_click()
    assert has_element?(watches, "#watches-off", "northstar, as robin")
    {:ok, settings, _html} = live(conn, ~p"/settings/services")
    render_async(settings)
    switch = "#service-switch-harbor-0"
    assert has_element?(settings, switch <> "[aria-checked=false]")

    settings |> element(switch) |> render_click()
    assert has_element?(settings, switch <> "[aria-checked=true]")
    assert [%{workspace: "northstar", domain: :work}] = Events.connected()
    assert eventually(fn -> not has_element?(watches, "#watches-off", "northstar") end)
    assert has_element?(watches, "#watches-off", "home, as robin")

    s = subscribe!(pm, %{})
    settings |> element(switch) |> render_click()
    assert has_element?(settings, switch <> "[aria-checked=false]")
    view = open(conn)
    assert has_element?(view, "#subscription-" <> s.id, "Harbor is not connected")
    assert has_element?(view, "#watches-off", "3 logins are off")
    refute has_element?(view, "#event-sources")
  end

  @tag :not_connected
  test "a login that is off is turned on where they look for it",
       %{conn: conn} do
    view = open(conn)
    view |> element("#watches-show-off") |> render_click()
    assert has_element?(view, "#watches-off li", "northstar, as robin")
    assert Events.connected() == []

    view |> element("#watches-turn-on-0") |> render_click()
    render_async(view)
    assert [%{provider: "harbor", workspace: "northstar", domain: :work}] = Events.connected()
    assert has_element?(view, "#watches-toast", "Harbor, northstar is on.")
    refute has_element?(view, "#watches-off", "northstar")
  end

  @tag :not_connected
  test "with no login both pages say what is missing, and ask again when told to", %{conn: conn} do
    why = "mcpd does not answer on this machine. Check that it runs, then ask again."
    Ontic.TestEnv.put(:events_stub_accounts, %{work: [], personal: []})
    Ontic.TestEnv.put(:events_stub_missing, {:failing, why})

    watches = open(conn)
    assert has_element?(watches, "#watches-unready", "Harbor")
    assert has_element?(watches, "#watches-unready", why)
    refute has_element?(watches, "#watches-empty")
    {:ok, settings, _html} = live(conn, ~p"/settings/services")
    render_async(settings)
    assert has_element?(settings, "#service-harbor .text-stuck-ink", why)

    # What this machine never had is no fault.
    Ontic.TestEnv.put(:events_stub_missing, {:absent, "There is no mount."})
    settings |> element("#services-ask-again") |> render_click()
    render_async(settings)
    assert has_element?(settings, "#service-harbor", "There is no mount.")
    refute has_element?(settings, "#service-harbor .text-stuck-ink")

    sign_in = "Harbor needs a sign-in on this machine."

    Ontic.TestEnv.put(:events_stub_accounts, %{
      work: [%{workspace: nil, login: "harbor", error: sign_in}],
      personal: []
    })

    for {view, id} <- [
          {watches, "#watches-ask-again"},
          {settings, "#services-ask-again"}
        ] do
      view |> element(id) |> render_click()
      render_async(view)
    end

    assert has_element?(watches, "#watches-unready", sign_in)
    assert has_element?(settings, "#service-harbor", sign_in)

    Ontic.TestEnv.put(:events_stub_accounts, %{
      work: [%{workspace: "northstar", login: "robin"}],
      personal: []
    })

    watches |> element("#watches-ask-again") |> render_click()
    render_async(watches)
    refute has_element?(watches, "#watches-unready")
    assert has_element?(watches, "#watches-off", "northstar, as robin")
  end

  @tag :not_connected
  test "a login that the sidebar hides is named, and one tap shows it", %{conn: conn} do
    Ontic.TestEnv.put(:events_stub_accounts, %{
      work: [%{workspace: "northstar", login: "robin"}],
      personal: []
    })

    :ok = DomainFocus.set(:personal)
    view = open(conn)
    refute has_element?(view, "#watches-off")
    assert has_element?(view, "#watches-empty", "The sidebar shows Personal alone")
    view |> element("#watches-all-domains") |> render_click()
    assert eventually(fn -> has_element?(view, "#watches-off", "northstar") end)
  end

  @tag :not_connected
  test "three logins that are off stand in one line that opens", %{conn: conn} do
    view = open(conn)
    assert has_element?(view, "#watches-off", "3 logins are off")
    refute has_element?(view, "#watches-turn-on-0")
    view |> element("#watches-show-off") |> render_click()
    assert has_element?(view, "#watches-off", "northstar, as robin")
    assert has_element?(view, "#watches-turn-on-2")
  end

  @tag :not_connected
  @tag spec: "ontic.web.shell.req.subscribe_sheet"
  test "the drawer offers a login that is off, and subscribing turns it on", %{conn: conn, pm: pm} do
    view = open(conn)
    view |> element("#watches-subscribe") |> render_click()
    [work | _] = Events.off_here(Events.services())
    assert work.domain == :work
    view |> element("#subscribe-form") |> render_change(%{subscribe: %{source_id: work.id}})
    render_async(view)
    assert has_element?(view, "#subscribe-off", "Subscribe turns it on")
    assert Events.connected() == []

    view |> element("#subscribe-agent-" <> pm.slug) |> render_click()

    view
    |> element("#subscribe-form")
    |> render_submit(%{subscribe: %{source_id: work.id, resources: ["release-ops"]}})

    render_async(view)
    assert [%{workspace: "northstar"}] = Events.connected()
    assert [%{target_id: id, status: :starting}] = Events.list()
    assert id == pm.id
    assert has_element?(view, "#watches-toast", "Subscribed")
  end

  @tag spec: "ontic.events.failing_login"
  test "a failing login on Home opens its own service in Settings", %{conn: conn} do
    source = Enum.find(Events.connected(), &(&1.domain == :work))

    row = %Ontic.Attention.Row{
      id: "login-" <> source.id,
      group: :retry,
      kind: :failed_login,
      source: :events,
      title: "Ontic cannot read it",
      who: %{tile: :login},
      data: %{login: source, error: "It needs a sign-in."}
    }

    path = "/settings/services?service=" <> source.provider
    html = render_component(&OnticWeb.ObjectComponents.home_object/1, row: row)
    assert html =~ path

    {:ok, settings, _html} = live(conn, path)
    render_async(settings)
    target = "service-" <> source.provider
    assert has_element?(settings, "##{target} #services-reveal[data-reveal='#{target}']")

    {:ok, settings, _html} = live(conn, ~p"/settings/services")
    render_async(settings)
    assert has_element?(settings, "#" <> target)
    refute has_element?(settings, "#services-reveal")
  end

  @tag spec: "ontic.web.shell.req.services_page"
  test "Include DMs in Settings offers all direct messages in the drawer, and off a watch waits",
       %{conn: conn, pm: pm} do
    work = Enum.find(Events.connected(), &(&1.domain == :work))
    {:ok, settings, _html} = live(conn, ~p"/settings/services")
    render_async(settings)
    switch = "#include-direct-" <> work.id
    assert has_element?(settings, switch <> "[aria-checked=false]")
    settings |> element(switch) |> render_click()
    assert has_element?(settings, switch <> "[aria-checked=true]")

    view = open(conn)
    view |> element("#watches-subscribe") |> render_click()
    render_async(view)
    refute has_element?(view, "#subscribe-direct")
    view |> element("#subscribe-form") |> render_change(%{subscribe: %{source_id: work.id}})
    render_async(view)
    assert has_element?(view, "#subscribe-direct", "All direct messages")

    s = subscribe!(pm, %{"resources" => ["@direct"]})
    view = open(conn)
    assert has_element?(view, "#subscription-" <> s.id, "All direct messages")
    settings |> element(switch) |> render_click()
    view = open(conn)
    assert has_element?(view, "#subscription-" <> s.id, "Include DMs is off")
  end

  test "a switch in Settings lets the text of outside authors through, for one login",
       %{conn: conn, pm: pm} do
    s = subscribe!(pm, %{})
    {:ok, settings, _html} = live(conn, ~p"/settings/services")
    render_async(settings)
    switch = "#outside-text-" <> s.source_id
    assert has_element?(settings, switch <> "[aria-checked=false]")

    settings |> element(switch) |> render_click()
    assert has_element?(settings, switch <> "[aria-checked=true]")
    assert has_element?(settings, "#outside-text [aria-checked=false]")
    assert Events.outside_text?(s.id)

    view = open(conn)
    view |> element("#subscription-open-" <> s.id) |> render_click()
    assert has_element?(view, "#subscription-outside-text", "marked as data")

    settings |> element(switch) |> render_click()
    refute Events.outside_text?(s.id)
  end

  @tag spec: "ontic.web.shell.req.subscribe_sheet"
  test "a field finds a name in a long list and keeps what is picked", %{conn: conn} do
    names = for area <- ~w(billing checkout Search), n <- 1..5, do: "#{area}-#{n}"
    Ontic.TestEnv.put(:events_stub_resources, names)
    work = Enum.find(Events.connected(), &(&1.domain == :work))
    view = open(conn)
    view |> element("#watches-subscribe") |> render_click()
    view |> element("#subscribe-form") |> render_change(%{subscribe: %{source_id: work.id}})
    render_async(view)

    view |> element("#subscribe-form") |> render_change(%{subscribe: %{resources: ["billing-2"]}})
    view |> element("#subscribe-find-form") |> render_change(%{find: "3 SEARCH"})
    assert has_element?(view, "#subscribe-found", "1 name fits.")
    assert has_element?(view, "#subscribe-resources", "Search-3")
    assert has_element?(view, "#subscribe-resources input[value=billing-2][checked]")
    refute has_element?(view, "#subscribe-resources input[value=checkout-3]")

    # Enter in the field subscribes nobody.
    view |> element("#subscribe-find-form") |> render_submit(%{find: "zebra"})
    assert has_element?(view, "#subscribe-found", "No name here fits.")
    assert has_element?(view, "#subscribe-headline", "billing-2")
    assert Events.list() == []

    view |> element("#subscribe-find-form") |> render_change(%{find: ""})
    assert has_element?(view, "#subscribe-resources input[value=checkout-3]")
  end

  test "a short list has no such field", %{conn: conn} do
    work = Enum.find(Events.connected(), &(&1.domain == :work))
    view = open(conn)
    view |> element("#watches-subscribe") |> render_click()
    view |> element("#subscribe-form") |> render_change(%{subscribe: %{source_id: work.id}})
    render_async(view)
    assert has_element?(view, "#subscribe-resources")
    refute has_element?(view, "#subscribe-find")
  end

  @tag spec: "ontic.web.shell.req.subscribe_sheet"
  test "the drawer subscribes an agent with what they picked and typed", %{conn: conn, pm: pm} do
    view = open(conn)
    view |> element("#watches-subscribe") |> render_click()
    render_async(view)
    work = Enum.find(Events.connected(), &(&1.domain == :work))
    view |> element("#subscribe-form") |> render_change(%{subscribe: %{source_id: work.id}})
    render_async(view)

    assert has_element?(view, "#subscribe-kind-message-created", "New message")
    assert has_element?(view, "#subscribe-headline", "Everything")
    assert has_element?(view, "#" <> SubscribeSheet.id(), "With none, every place counts.")
    view |> element("#subscribe-agent-" <> pm.slug) |> render_click()

    wish = %{
      source_id: work.id,
      kinds: ["message.created"],
      resources: ["release-ops"],
      more_resources: "incidents, ",
      text_any: "build red, rollback"
    }

    view |> element("#subscribe-form") |> render_change(%{subscribe: wish})
    assert has_element?(view, "#subscribe-headline", "release-ops, incidents: new message")
    view |> element("#subscribe-form") |> render_submit(%{subscribe: wish})
    render_async(view)

    refute has_element?(view, "#subscribe-sheet")
    assert has_element?(view, "#watches-toast", "Subscribed #{pm.name} to")
    assert [%{target_id: id, filter: filter, created_by_session_id: nil}] = Events.list()
    assert id == pm.id

    assert filter == %{
             "kinds" => ["message.created"],
             "resources" => ["incidents", "release-ops"],
             "text_any" => ["build red", "rollback"]
           }
  end

  @tag spec: "ontic.web.shell.req.subscribe_sheet"
  test "the drawer subscribes an agent of a linked machine, and the strip names who listens there",
       %{conn: conn} do
    Ontic.FleetStub.use_stub!()
    test = self()

    agent = fn slug, domain ->
      %{"slug" => slug, "name" => slug, "key" => "chat:" <> slug, "presence" => "idle"}
      |> Map.merge(%{"harness" => "claude", "domain" => domain, "open" => true})
    end

    snapshot = %{
      "instance" => "annex",
      "waiting" => [],
      "workers" => [],
      "agents" => [agent.("release-pm", "work"), agent.("garden-pm", "personal")]
    }

    Ontic.FleetStub.online!("annex", snapshot, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test, {:sent, conn.request_path, Jason.decode!(body)})
      Req.Test.json(conn, %{"status" => "starting"})
    end)

    work = Enum.find(Events.connected(), &(&1.domain == :work))

    Repo.insert!(%Events.Wish{
      source_id: work.id,
      machine: "annex",
      wish: Ecto.UUID.generate(),
      filter: %{},
      asked_at: DateTime.utc_now()
    })

    view = open(conn)
    # Nobody here listens, and still the page says for whom it reads.
    assert has_element?(view, "#event-source-" <> work.id, "1 private listener on annex")
    view |> element("#watches-subscribe-first") |> render_click()
    view |> element("#subscribe-form") |> render_change(%{subscribe: %{source_id: work.id}})
    render_async(view)
    refute has_element?(view, "#subscribe-agent-annex-garden-pm")
    view |> element("#subscribe-agent-annex-release-pm") |> render_click()

    view
    |> element("#subscribe-form")
    |> render_submit(%{subscribe: %{source_id: work.id, text_any: "rollback"}})

    render_async(view)

    assert_receive {:sent, "/peer/v1/operator/threads/release-pm/events", wish}
    assert %{"provider" => "harbor", "filter" => filter} = wish
    assert filter == %{"text_any" => ["rollback"]}
    assert has_element?(view, "#watches-toast", "Subscribed release-pm, on annex.")
    assert Events.list() == []
  end

  @tag spec: ["ontic.events.echoes", "ontic.events.gap"]
  test "the drawer counts own posts, and the source names the time it may have missed",
       %{conn: conn, pm: pm} do
    s = subscribe!(pm, %{})
    says([event("a", echo?: true)])
    :ok = Events.read(s.source_id)
    now = DateTime.utc_now()

    Repo.update_all(from(x in Events.Source, where: x.id == ^s.source_id),
      set: [gap_since: DateTime.add(now, -3, :hour), gap_until: DateTime.add(now, -1, :hour)]
    )

    view = open(conn)

    assert has_element?(
             view,
             "#event-source-" <> s.source_id,
             "May have missed what happened from"
           )

    view |> element("#subscription-open-" <> s.id) |> render_click()
    assert has_element?(view, "#subscription-echoes", "1 post by this login itself")
    assert has_element?(view, "#subscription-gap", "May have missed")
    assert has_element?(view, "#subscription-matches-empty")
  end

  test "a watch is changed in the drawer: its filter, silence and an end", %{conn: conn, pm: pm} do
    s = subscribe!(pm, %{"resources" => ["release-ops", "elsewhere"], "text_any" => ["slow"]})
    view = open(conn)
    view |> element("#subscription-open-" <> s.id) |> render_click()
    assert has_element?(view, "#subscription-json-" <> s.id <> " pre", ~s("elsewhere"))
    view |> element("#subscription-change") |> render_click()
    render_async(view)
    refute has_element?(view, "#subscription-sheet")
    assert has_element?(view, "#subscribe-title", "Change subscription")
    assert has_element?(view, "#subscribe-form", "Wakes " <> pm.name)
    refute has_element?(view, "#subscribe-agent, #subscribe-source[name]")
    # The place the service names is picked in its list, the other one stands in the field.
    assert has_element?(view, "#subscribe-resources input[value='release-ops'][checked]")
    assert has_element?(view, "#subscribe-more-resources[value='elsewhere']")
    assert has_element?(view, "#subscribe-text-any[value='slow']")

    params = %{resources: ["release-ops"], more_resources: "", text_any: "", actors: "Sam"}
    params = Map.merge(params, %{mute: "8", ends: "24"})
    view |> element("#subscribe-form") |> render_submit(%{subscribe: params})
    render_async(view)
    now = Repo.reload!(s)
    assert now.filter == %{"resources" => ["release-ops"], "actors" => ["Sam"]}
    assert Events.muted?(now)
    assert DateTime.diff(now.expires_at, DateTime.utc_now(), :hour) in 23..24
    assert has_element?(view, "#watches-toast", "Only what happens from now on counts")
    assert eventually(fn -> has_element?(view, "#subscription-" <> s.id, "Muted until") end)

    # Both times go again, and the filter stays as it is.
    view |> element("#subscription-open-" <> s.id) |> render_click()
    assert has_element?(view, "#subscription-ends")
    view |> element("#subscription-change") |> render_click()
    render_async(view)
    params = %{resources: ["release-ops"], actors: "Sam", mute: "0", ends: "0"}
    view |> element("#subscribe-form") |> render_submit(%{subscribe: params})
    render_async(view)
    assert %{muted_until: nil, expires_at: nil, wish_id: wish} = Repo.reload!(s)
    assert wish == now.wish_id
  end

  @tag spec: "ontic.events.crossing"
  test "a work login wakes a personal agent only after the owner confirmed the warning",
       %{conn: conn, chief: chief} do
    assert Events.domain({:agent, chief.id}) == :personal
    work = Enum.find(Events.connected(), &(&1.domain == :work))
    view = open(conn)
    view |> element("#watches-subscribe") |> render_click()
    view |> element("#subscribe-form") |> render_change(%{subscribe: %{source_id: work.id}})
    render_async(view)
    refute has_element?(view, "#subscribe-crossing")
    view |> element("#subscribe-agent-" <> chief.slug) |> render_click()
    assert has_element?(view, "#subscribe-crossing", "Work messages will reach a personal agent.")

    view |> element("#subscribe-form") |> render_submit(%{subscribe: %{source_id: work.id}})
    assert has_element?(view, "#subscribe-refusal", "Confirm that work messages")
    assert Events.list() == []

    params = %{source_id: work.id, crossing: "true"}
    view |> element("#subscribe-form") |> render_submit(%{subscribe: params})
    render_async(view)
    assert [%{crossing: true, source: %{domain: :work}} = s] = Events.list()
    assert eventually(fn -> has_element?(view, "#subscription-" <> s.id, "which is personal") end)

    # A machine for work alone does not even offer them.
    Ontic.TestEnv.put(Ontic.Instances.Config, domains: [:work])
    view = open(conn)
    view |> element("#watches-subscribe") |> render_click()
    view |> element("#subscribe-form") |> render_change(%{subscribe: %{source_id: work.id}})
    refute has_element?(view, "#subscribe-agent-" <> chief.slug)
  end

  test "the drawer of a login says who reads it and why it cannot be read, and moves nothing",
       %{conn: conn, pm: pm} do
    s = subscribe!(pm, %{})
    source = from(x in Events.Source, where: x.id == ^s.source_id)
    Repo.update_all(source, set: [error: "Harbor needs a sign-in on homebox."])

    view = open(conn)
    view |> element("#event-source-open-" <> s.source_id) |> render_click()
    render_async(view)
    assert has_element?(view, "#source-sheet", "#{Ontic.Instances.name()} reads")
    assert has_element?(view, "#source-sheet", "Harbor needs a sign-in on homebox.")
    assert has_element?(view, "#source-sheet #source-read")
    refute has_element?(view, "#source-sheet #source-read", "Not yet")
    refute has_element?(view, "#source-machines")
    view |> element("#source-close") |> render_click()
    refute has_element?(view, "#source-sheet")
  end

  test "a pause can be undone, and Undo never pauses", %{conn: conn, pm: pm} do
    s = subscribe!(pm, %{})
    view = open(conn)
    view |> element("#subscription-switch-" <> s.id) |> render_click()
    assert Repo.reload!(s).status == :paused
    assert has_element?(view, "#watches-toast", "Paused Everything.")

    {:ok, _on} = Events.resume({:agent, pm.id}, s.id)
    view |> element("#watches-toast-undo") |> render_click()
    assert Repo.reload!(s).status == :starting
    refute has_element?(view, "#watches-toast")
  end

  test "both tabs count the subscriptions, and with none the page offers to subscribe one",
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
    assert has_element?(view, "#watches-empty #watches-subscribe-first", "Subscribe an agent")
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
    assert has_element?(view, "#subscription-matches li", "From outside")
    assert has_element?(view, "#subscription-outside-text", "facts and the link alone")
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
