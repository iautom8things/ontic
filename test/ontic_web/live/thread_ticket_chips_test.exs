Code.require_file("../../ontic/attention/attention_helper.exs", __DIR__)

defmodule OnticWeb.ThreadTicketChipsTest do
  # async: false -- mutates global Ontic.Bw.Store ETS cache
  use OnticWeb.ConnCase, async: false

  @moduletag :web_threads

  import Phoenix.LiveViewTest
  import Ontic.RuntimeCase, only: [await_event: 2]

  alias Ontic.{FakeHarness, Runtime}
  alias Ontic.Bw.Store
  alias OnticWeb.{DomainFocus, HookSource}

  defmodule BareBw do
    @behaviour Ontic.Bw
    @impl Ontic.Bw
    def run(["-C", _, "export", "--status", "closed"]) do
      {:ok, Jason.encode!(%{"id" => "app-c12", "title" => "Closed work", "status" => "closed"})}
    end

    def run(["-C", _, "export", "--status", _]), do: {:ok, ""}

    def run(["-C", _, "show", "app-c12", "--json"]) do
      send(Ontic.Env.fetch!(Ontic.Bw)[:test_owner], {:reading, self()})

      receive do
        :finish -> {:ok, "{}"}
      end
    end

    def run(_args), do: {:ok, "[]"}
    @impl Ontic.Bw
    def url(_board, _id), do: :bare
  end

  setup :register_and_log_in_owner

  setup do
    seeded = Ontic.ToolsHelpers.seed!()
    fake = FakeHarness.setup()
    Ontic.ToolsHelpers.put_env(Ontic.Bw, impl: BareBw)
    Store.reset!()

    Ontic.Repos.Catalog.put_for_test(%{
      repo_key: "octocat/ontic",
      path: "/bw5/work",
      alternate_paths: ["/bw5/reader", "/bw5/home"]
    })

    on_exit(fn ->
      Ontic.Repos.Catalog.reset!()
      Store.reset!()
      Ontic.DataCase.stop_sessions()
    end)

    %{s: seeded, log: fake.log}
  end

  @issues "https://github.com/octocat/ontic/blob/beadwork/issues"

  @tag spec: "ontic.web.threads.req.ticket_chips"
  test "a missing checkout closes the drawer and cancels its pending read", %{conn: conn, s: s} do
    previous = DomainFocus.get()
    on_exit(fn -> DomainFocus.set(previous) end)
    DomainFocus.set(:work)
    path = Path.join(Ontic.TestTmp.dir!("missing-checkout"), "board")
    ref = Path.join(path, ".git/refs/heads/beadwork")
    File.mkdir_p!(Path.dirname(ref))
    File.write!(ref, String.duplicate("a", 40) <> "\n")

    Ontic.ToolsHelpers.put_env(Ontic.Bw,
      impl: BareBw,
      boards: [{path, :work}],
      test_owner: self()
    )

    Ontic.Repos.Catalog.put_for_test(%{repo_key: "o/r", path: path})
    Phoenix.PubSub.subscribe(Ontic.PubSub, "bw:tickets")
    Store.poll()
    assert_receive {:bw_board_state, ^path, :ready}
    board = Store.board(path)
    key = {"o/r", "app-c12"}

    refute OnticWeb.TicketComponents.known_tickets([key],
             boards: [%{board | state: :missing}],
             focus: :work
           )[key]

    {:ok, id} = Runtime.start_session(s.pm, kind: :chat)
    Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(id))
    await_event(id, {:session_started, _})
    {:ok, view, _} = live(conn, ~p"/chat/triage-pm")
    render_async(view)
    url = "https://github.com/o/r/blob/beadwork/issues/app-c12.json"

    view
    |> element("#composer")
    |> render_hook("send", %{"message_id" => "m-missing", "text" => "!reply [Closed](#{url})"})

    await_event(id, {:turn_done, _})
    chip = "#entries button[data-ticket='app-c12']"
    wait_for(view, chip)
    view |> element(chip) |> render_click()
    assert_receive {:reading, reader}
    monitor = Process.monitor(reader)
    assert has_element?(view, "#ticket-drawer-loading")

    File.rename!(path, path <> "-moved")
    Store.poll()
    assert_receive {:bw_board_state, ^path, :missing}
    assert Store.board(path).state == :missing
    assert_receive {:DOWN, ^monitor, :process, ^reader, {:shutdown, :cancel}}
    wait_for(view, "#entries a[href='#{url}'][target='_blank']")
    refute has_element?(view, chip)
    refute has_element?(view, "#ticket-drawer")
    render_hook(view, "open_ticket", %{"board" => board.slug, "id" => "app-c12"})
    refute has_element?(view, "#ticket-drawer")
  end

  @tag spec: "ontic.web.threads.req.ticket_chips"
  test "a link to a ticket's page is its chip, and one that no visible board holds stays words",
       %{conn: conn, s: s} do
    previous = DomainFocus.get()
    on_exit(fn -> DomainFocus.set(previous) end)
    DomainFocus.set(:work)

    Store.put_for_test(%{path: "/bw5/work", slug: "work", name: "Work", domain: :work}, [
      bw_ticket("app-kbb", %{"title" => "Sidebar count"})
    ])

    Store.put_for_test(%{path: "/bw5/home", slug: "home", name: "Home", domain: :personal}, [
      bw_ticket("app-hid", %{"title" => "Private title"})
    ])

    {:ok, id} = Runtime.start_session(s.pm, kind: :chat)
    Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(id))
    await_event(id, {:session_started, _})
    {:ok, view, _} = live(conn, ~p"/chat/triage-pm")
    render_async(view)

    text =
      "[the count bug](/tickets/work/app-kbb), app-kbb, [a hidden one](/tickets/home/app-hid), " <>
        "[a lost one](/tickets/work/app-zzz) and [elsewhere](/tickets/home/app-kbb), app-hid"

    view
    |> element("#composer")
    |> render_hook("send", %{"message_id" => "m-pages", "text" => "!reply " <> text})

    await_event(id, {:turn_done, _})
    chip = "#entries button[data-ticket='app-kbb'][phx-value-board='work']"
    wait_for(view, chip <> "[aria-label='the count bug, app-kbb']")
    assert has_element?(view, chip <> "[aria-label='Sidebar count, app-kbb']")

    assert has_element?(
             view,
             "#entries .md-prose",
             "a hidden one, a lost one and elsewhere, app-hid"
           )

    refute has_element?(
             view,
             "#entries [data-ticket='app-hid'], #entries [data-ticket='app-zzz']"
           )

    assert view
           |> element("#entries [id$='-text'].md-prose")
           |> render()
           |> String.contains?("/tickets/") == false

    view |> element(chip <> "[aria-label^='the count']") |> render_click()
    render_async(view)
    assert has_element?(view, "#ticket-drawer-title", "Sidebar count")
  end

  @tag spec: "ontic.web.threads.req.ticket_chips"
  test "linked tickets open the drawer and hidden or unknown links keep their destination", %{
    conn: conn,
    s: s
  } do
    previous = DomainFocus.get()
    on_exit(fn -> DomainFocus.set(previous) end)
    DomainFocus.set(:work)

    Ontic.Repos.Catalog.put_for_test(%{repo_key: "other/ontic", path: "/bw5/other"})

    Store.put_for_test(%{path: "/bw5/other", slug: "other", domain: :work}, [
      bw_ticket("app-mbe.5", %{"title" => "Unrelated project"})
    ])

    Store.put_for_test(%{path: "/bw5/work", slug: "work", name: "Work", domain: :work}, [
      bw_ticket("app-mbe.5", %{
        "title" => "Delivery",
        "description" => "[Other](#{@issues}/app-h12.json)"
      })
    ])

    home = %{path: "/bw5/home", slug: "home", name: "Home", domain: :personal}
    home_tickets = [bw_ticket("app-h12", %{"title" => "Private title"})]
    Store.put_for_test(home, home_tickets)

    {:ok, id} = Runtime.start_session(s.pm, kind: :chat)
    Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(id))
    await_event(id, {:session_started, _})
    {:ok, view, _} = live(conn, ~p"/chat/triage-pm")
    render_async(view)
    label = "local MCP mounts and Holds.Delivery"

    unrelated = "https://github.com/octocat/elsewhere/blob/beadwork/issues/app-mbe.5.json"
    second = "https://github.com/other/ontic/blob/beadwork/issues/app-mbe.5.json"

    text =
      "[#{label}](#{@issues}/app-mbe.5.json), [Other](#{@issues}/app-h12.json) and [Next](#{@issues}/app-zz99.json). [External](#{unrelated}) [Other project](#{second}) [&#60;img src=x onerror=alert(1)&#62;](#{@issues}/app-mbe.5.json)"

    view
    |> element("#composer")
    |> render_hook("send", %{"message_id" => "m-links", "text" => "!reply " <> text})

    await_event(id, {:turn_done, _})

    chip =
      "#entries button.o-chip[data-ticket='app-mbe.5'][aria-label='#{label}, app-mbe.5'][phx-value-board='work']"

    wait_for(view, chip)
    assert has_element?(view, chip <> " span", label)
    assert has_element?(view, chip <> " svg[data-kind=ticket]")

    for ref <- ~w(app-h12 app-zz99) do
      assert has_element?(view, "#entries a[href='#{@issues}/#{ref}.json'][target='_blank']")
      refute has_element?(view, "#entries [data-ticket='#{ref}']")
    end

    assert has_element?(view, "#entries a[href='#{unrelated}'][target='_blank']", "External")
    assert has_element?(view, "#entries button[phx-value-board='other']", "Other project")

    assert has_element?(
             view,
             "#entries button[phx-value-board='work']",
             "<img src=x onerror=alert(1)>"
           )

    refute has_element?(view, "#entries .md-prose img, #entries .md-prose [onerror]")
    refute has_element?(view, "#entries [aria-label*='Private title']")
    render_hook(view, "open_ticket", %{"board" => "home", "id" => "app-h12"})
    refute has_element?(view, "#ticket-drawer")
    view |> element(chip) |> render_click()
    render_async(view)
    assert has_element?(view, "#ticket-drawer #ticket-drawer-title", "Delivery")

    # A tap in the window that asks about the ticket leaves the ticket open.
    assert has_element?(view, "#ticket-drawer[data-keep*='#shell-ask-sheet'] #ticket-drawer-ask")

    assert has_element?(
             view,
             "#ticket-drawer-description a[href='#{@issues}/app-h12.json']",
             "Other"
           )

    Store.put_for_test(%{home | domain: :work}, home_tickets)
    wait_for(view, "#ticket-drawer-description button[data-ticket='app-h12']")
    Store.put_for_test(home, home_tickets)
    wait_for(view, "#ticket-drawer-description a[href='#{@issues}/app-h12.json']")
    refute has_element?(view, "#ticket-drawer-description [data-ticket='app-h12']")

    DomainFocus.set(:all)
    wait_for(view, "#ticket-drawer-description button[data-ticket='app-h12']")
    DomainFocus.set(:personal)
    wait_for(view, "#entries button[data-ticket='app-h12']")
    refute has_element?(view, "#ticket-drawer")
    assert has_element?(view, "#entries a[href='#{@issues}/app-mbe.5.json']", label)
  end

  @tag spec: [
         "ontic.web.threads.req.ticket_chips",
         "ontic.web.threads.scenario.ticket_chip_opens_drawer",
         "ontic.web.shell.req.keyboard_actions"
       ]
  test "a ticket id a board holds is a chip that opens the ticket drawer, and one no board holds stays text until a board gains it",
       %{conn: conn, s: s} do
    board = %{path: "/bw5/work", slug: "work", name: "Work board", domain: :work}

    tickets = [
      bw_ticket("app-ab12", %{
        "title" => "Quiet the poller",
        "description" => "Waits on `app-cd34`."
      }),
      bw_ticket("app-cd34", %{"title" => "Measure the poller"})
    ]

    Store.put_for_test(board, tickets)
    {:ok, id} = Runtime.start_session(s.pm, kind: :chat)
    Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(id))
    await_event(id, {:session_started, _})

    {:ok, view, _html} = live(conn, ~p"/chat/triage-pm")
    render_async(view)

    view
    |> element("#composer")
    |> render_hook("send", %{
      "message_id" => "m-ticket",
      "text" => "!reply Fixed in app-ab12, see `app-cd34`, and app-zz99 is next."
    })

    await_event(id, {:turn_done, _})

    chip = "#entries button.o-chip[data-ticket='app-ab12'][aria-controls='ticket-drawer']"
    wait_for(view, chip)
    assert has_element?(view, chip <> " svg[data-kind=ticket]")
    assert has_element?(view, chip <> " > span", "app-ab12")
    assert has_element?(view, "#entries button.o-chip[data-ticket='app-cd34']")
    refute has_element?(view, "#entries [data-ticket='app-zz99']")
    assert has_element?(view, "#entries .md-prose", "app-zz99 is next")

    view |> element(chip) |> render_click()

    assert has_element?(
             view,
             "#ticket-drawer[data-detents='medium large'] > #ticket-drawer-resize"
           )

    assert has_element?(view, "#ticket-drawer #ticket-drawer-title", "Quiet the poller")
    render_async(view)
    assert has_element?(view, "#ticket-drawer #ticket-metadata", "Work board")
    assert has_element?(view, "#ticket-drawer-description button[data-ticket='app-cd34']")
    assert has_element?(view, "#ticket-drawer-open[href='/tickets/work/app-ab12']")
    refute has_element?(view, "#entries #ticket-drawer")

    # A linked ticket opens inside the drawer, and its Back row owns a
    # history entry on the phone, so the back gesture returns to the first
    # ticket (docs/design/STYLE.md, Phone sheets).
    view |> element("#ticket-drawer-description button[data-ticket='app-cd34']") |> render_click()
    render_async(view)

    assert has_element?(
             view,
             "#ticket-drawer[data-back] #ticket-drawer-step[data-sheet-step] #ticket-drawer-back[data-sheet-back]"
           )

    view |> element("#ticket-drawer-back") |> render_click()
    render_async(view)
    refute has_element?(view, "#ticket-drawer-step")
    assert has_element?(view, "#ticket-drawer-open[href='/tickets/work/app-ab12']")

    view |> element("#ticket-drawer-close") |> render_click()
    refute has_element?(view, "#ticket-drawer")

    keys = HookSource.read!("lib/ontic_web/components/shell_components.ex", ".Keys")

    assert keys =~
             ~s(const panel = "#fact-panel, #evidence-drawer, #ticket-panel, #ticket-drawer")

    Store.put_for_test(board, tickets ++ [bw_ticket("app-zz99", %{"title" => "Next"})])
    wait_for(view, "#entries button.o-chip[data-ticket='app-zz99']")
  end

  @tag spec: [
         "ontic.web.threads.req.home_placeholder",
         "ontic.web.threads.req.deep_links",
         "ontic.web.threads.scenario.unknown_item_link"
       ]
  test "/ shows All clear when settled, and an unknown ?item= deep link renders #item-missing calmly",
       %{conn: conn} do
    settle_seeded_steps()
    Ontic.AttentionFakes.fresh_store!()
    Ontic.AttentionFakes.mcpd!(fn -> [] end)
    {:ok, view, _html} = live(conn, ~p"/")
    render_async(view)
    assert has_element?(view, "#home-lamp", "All clear")
    assert has_element?(view, "#home-line", "Nothing waits on you.")
    assert has_element?(view, "#thread-header h1", "Home")
    assert OnticWeb.ThreadLive.all_clear() == %{lamp: "All clear", line: "Nothing waits on you."}

    {:ok, missing, _html} = live(conn, ~p"/?item=h-999")
    assert has_element?(missing, "#item-missing", "No item matches this link.")
    assert has_element?(missing, "#home-lamp", "All clear")
    assert render(missing) =~ "thread-header"
  end

  defp settle_seeded_steps do
    for item <- Ontic.Pending.list_open(DateTime.utc_now()),
        do: {:ok, _} = Ontic.Pending.settle(:owner, item.id)
  end

  defp bw_ticket(id, attrs) do
    Map.merge(
      %{"id" => id, "title" => id, "status" => "open", "updated_at" => "2026-12-08T10:00:00Z"},
      attrs
    )
  end

  defp wait_for(view, selector, left \\ 40) do
    if has_element?(view, selector) do
      :ok
    else
      if left <= 0, do: flunk("never saw #{selector}")

      receive do
      after
        25 -> wait_for(view, selector, left - 1)
      end
    end
  end
end
