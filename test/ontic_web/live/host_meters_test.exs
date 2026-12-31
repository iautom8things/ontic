defmodule OnticWeb.HostMetersTest do
  # The last 10 minutes in a machine's sheet and on /instances, and the line on it in a thread.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages
  @moduletag spec: "ontic.web.shell.req.machine_section"

  import Phoenix.LiveViewTest

  alias Ontic.{FleetStub, Instances, ToolsHelpers}
  alias Ontic.Ops.HostTelemetry
  alias Ontic.Ops.HostTelemetry.History
  alias OnticWeb.MachineStrip

  @gib 2 ** 30

  setup :register_and_log_in_owner

  setup do
    ToolsHelpers.seed!()
    FleetStub.use_stub!()
    # These tests say themselves what the machine reads.
    Ontic.TestEnv.put(HostTelemetry, name: HostTelemetry)
    :ok
  end

  defp reading(values \\ %{}) do
    Map.merge(
      HostTelemetry.unknown(),
      Map.merge(
        %{
          cpu: 0.54,
          cores: 16,
          memory_total: 32 * @gib,
          memory_free: 10 * @gib,
          swap_total: 4 * @gib,
          swap_used: @gib,
          disk_total: 256_000_000_000,
          disk_free: 108_000_000_000
        },
        values
      )
    )
  end

  defp agent(name, values \\ %{}) do
    Map.merge(
      %{
        session_id: name,
        slug: String.downcase(name),
        name: name,
        harness: :claude,
        model: "claude-opus-5-6",
        doing: "mix test",
        command?: true,
        cpu: 0.42,
        rss: @gib,
        domain: :work
      },
      values
    )
  end

  defp page(conn, path) do
    {:ok, view, _html} = live(conn, path)
    render_async(view)
    view
  end

  defp look(view, id, on \\ true),
    do: view |> element("##{id}-look") |> render_hook("look", %{on: on})

  defp tell(view, machine, reading) do
    send(view.pid, {:host_telemetry_changed, machine, reading})
    render(view)
  end

  test "a sheet in sight follows the machine, and one out of sight stays as it was", %{conn: conn} do
    for {path, strip} <- [{"/workers", "rail-machines"}, {"/threads", "threads-machines"}] do
      view = page(conn, path)
      id = MachineStrip.dom_id(strip, :meters, Instances.name())
      tell(view, :here, reading())
      refute has_element?(view, "##{id}", "54%")

      look(view, id)
      tell(view, :here, reading(%{working: [agent("Planner")]}))
      assert has_element?(view, "##{id} [data-part=cpu] [data-figure]", "54%")
      assert has_element?(view, "##{id}", "22 of 32 GB")
      assert has_element?(view, "##{id} [role=slider][aria-valuetext*='CPU 54%']")
      assert has_element?(view, "##{id}-working a[href='/chat/planner']", "Planner")

      look(view, id, false)
      tell(view, :here, reading(%{cpu: 0.9}))
      refute has_element?(view, "##{id}", "90%")
    end
  end

  test "/instances shows this machine's own, linked or not", %{conn: conn} do
    view = page(conn, "/instances")
    assert has_element?(view, "#instance-telemetry #instance-meters")
    look(view, "instance-meters")
    tell(view, :here, reading(%{working: []}))
    assert has_element?(view, "#instance-meters [data-part=disk]", "148 of 256 GB")
    refute has_element?(view, "#instance-meters-working")
    assert has_element?(view, "#instance-meters", "No agent works here.")
  end

  test "a linked machine shows what its snapshot says, and an older one what it showed before",
       %{conn: conn} do
    snapshot = %{
      "host_load" => %{"load1" => 1.0, "cores" => 8},
      "telemetry" => HostTelemetry.to_json(reading())
    }

    FleetStub.online!("annex", snapshot)
    view = page(conn, "/workers")
    id = MachineStrip.dom_id("rail-machines", :meters, "annex")
    assert has_element?(view, "##{id} [data-part=cpu]", "54%")
    # The sheet says the load above it.
    refute has_element?(view, "##{id}", "× load")

    look(view, id)
    tell(view, "annex", reading(%{working: [agent("Planner")], more: 2}))
    assert has_element?(view, "##{id}-working a[href='/instances/annex/chat/planner']")
    assert has_element?(view, "##{id}", "2 more on annex")

    FleetStub.older!("annex")
    view = page(conn, "/workers")
    assert has_element?(view, "#rail-machines-sheet-annex", "Load average")
    refute has_element?(view, "##{id} [data-meters]")
  end

  test "the section and the sidebar's gauge always say the same of a load", %{conn: conn} do
    snapshot = fn load ->
      %{"host_load" => load, "telemetry" => HostTelemetry.to_json(reading(%{cpu: 0.95}))}
    end

    FleetStub.online!("annex", snapshot.(%{"load1" => 4.0, "cores" => 8}))
    view = page(conn, "/workers")
    id = MachineStrip.dom_id("rail-machines", :meters, "annex")
    gauge = "#" <> MachineStrip.dom_id("rail-machines", :load, "annex")
    look(view, id)

    for {load1, sent, band, figure, tone, says} <- [
          {12.0, %{"state" => "calm"}, "calm", "1.50×", "quiet", "Below 2× nothing waits long."},
          # An older Ontic names another rule's word.
          {12.0, %{"band" => "hot"}, "calm", "1.50×", "quiet", "Below 2× nothing waits long."},
          {20.0, %{"state" => "warm"}, "warm", "2.50×", "ink", "The load is 2.50×."},
          {20.0, %{"band" => "hot"}, "warm", "2.50×", "ink", "The load is 2.50×."},
          {27.2, %{"state" => "hot"}, "hot", "3.40×", "stuck", "Work waits for the CPU"},
          # It holds a state until two readings agree.
          {27.2, %{"state" => "warm"}, "warm", "3.40×", "ink", "The load is 3.40×."}
        ] do
      load = Map.merge(%{"load1" => load1, "cores" => 8}, sent)
      Ontic.Fleet.Store.update("annex", &put_in(&1.snapshot["host_load"], load))
      send(view.pid, {:fleet_changed, "annex", :load})
      _ = render(view)
      assert has_element?(view, "#{gauge} [data-load=#{band}]", figure)
      assert has_element?(view, "##{id} [data-pressure=#{tone}]")
      assert has_element?(view, "##{id}", says)
    end
  end

  test "a linked machine's own history shows all its agents, and stays when it is out of reach",
       %{conn: conn} do
    name = :"meters_#{System.unique_integer([:positive])}"
    Ontic.TestEnv.put(HostTelemetry, name: name)
    slot = History.slot(System.os_time(:second)) - 12
    working = for n <- 1..7, do: agent("Agent#{n}", %{cpu: 0.7 - n / 10})

    history =
      History.new()
      |> History.add(slot, reading(%{cpu: 0.8}), working, 5_000, %{ratio: 0.9, band: :warm})

    answer = {reading(%{working: []}), history}
    options = [name: name, poll: false, read: %{ask: fn "annex", _since -> answer end}]
    start_supervised!({HostTelemetry, options})

    snapshot = %{
      "telemetry" => HostTelemetry.to_json(reading())
    }

    FleetStub.online!("annex", snapshot)

    {:ok, view, _html} = live_isolated(conn, OnticWeb.HostMetersTest.Away)
    look(view, "thread-meters")
    HostTelemetry.tick()

    Ontic.RuntimeCase.eventually(
      fn -> HostTelemetry.linked_history("annex").columns != [] end,
      1_000
    )

    tell(view, "annex", elem(answer, 0))
    assert has_element?(view, "#thread-meters [data-part=cpu] [data-figure]", "80%")
    assert has_element?(view, "#thread-meters-more", "Show 4 more")

    seen = DateTime.add(DateTime.utc_now(), -180)
    Ontic.Fleet.Store.update("annex", &%{&1 | status: :offline, last_seen_at: seen})
    send(view.pid, :away)

    assert has_element?(
             view,
             "#thread-meters-look[data-off] [data-pressure]",
             ~r/Offline\s+for 3 min/
           )

    at = Ontic.Stamp.at(seen)
    assert has_element?(view, "#thread-meters", "Last heard #{at}. The figures are from then.")
    assert has_element?(view, "#thread-meters-working", "Agent1")
    assert_push_event(view, "machine:thread-meters", %{off: true, heard: ^slot})
  end

  test "a machine's sheet counts the agents that it lists", %{conn: conn} do
    snapshot = %{
      "capabilities" => %{"telemetry" => true},
      "telemetry" => HostTelemetry.to_json(reading()),
      "agents" => for(n <- 1..2, do: %{"key" => "a-#{n}", "presence" => "working"})
    }

    FleetStub.online!("annex", snapshot)
    view = page(conn, "/instances?tab=machines&item=annex")
    assert has_element?(view, "#peer-sheet-activity", "2 agents working")

    id = MachineStrip.dom_id("peer-sheet", :meters, "annex")
    look(view, id)
    working = Enum.map(~w(Planner Tester Writer), &agent/1)
    tell(view, "annex", reading(%{working: working}))
    assert has_element?(view, "##{id}-working", "Writer")
    assert has_element?(view, "#peer-sheet-activity", "3 agents working")
    tell(view, "annex", reading(%{working: working, more: 6}))
    assert has_element?(view, "##{id}", "6 more on annex")
    assert has_element?(view, "#peer-sheet-activity", "9 agents working")
  end

  defmodule Away do
    use OnticWeb, :live_view

    def mount(_params, _session, socket), do: {:ok, assign(socket, away?: false)}
    def handle_info(:away, socket), do: {:noreply, assign(socket, away?: true)}

    def handle_info({:host_telemetry_changed, machine, reading}, socket) do
      OnticWeb.HostMeters.reload(self(), machine, reading)
      {:noreply, socket}
    end

    def render(assigns) do
      ~H"""
      <.live_component
        module={OnticWeb.HostMeters}
        id={OnticWeb.HostMeters.id("thread", "annex")}
        dom_id="thread-meters"
        machine="annex"
        away?={@away?}
      />
      """
    end
  end

  test "under a focus on one domain the other one's agents are not named", %{conn: conn} do
    OnticWeb.DomainFocus.set(:work)
    on_exit(fn -> OnticWeb.DomainFocus.set(:all) end)
    view = page(conn, "/instances")
    look(view, "instance-meters")
    working = [agent("Planner"), agent("Gardener", %{domain: :personal})]
    tell(view, :here, reading(%{working: working}))
    assert has_element?(view, "#instance-meters-working", "Planner")
    refute render(view) =~ "Gardener"

    assert_push_event(view, "machine:instance-meters", %{
      whole: false,
      columns: [%{agents: %{}} = column]
    })

    assert Map.keys(column.agents) == ["Planner"]
    assert [_cpu, 1024] = column.hidden
  end

  describe "a thread's line" do
    test "says how its machine is and opens it, and asks for no reading", %{conn: conn} do
      view = line(conn, Instances.name())
      tell(view, :here, reading(%{working: nil}))
      assert has_element?(view, "a#thread-meters-line[href='/instances']", "Memory 69%")
      assert has_element?(view, "#thread-meters [data-pressure=quiet]", "Calm")
      refute has_element?(view, "#thread-meters-line [data-part=disk]")
      refute has_element?(view, "#thread-meters [data-columns], #thread-meters [phx-hook]")

      short = reading(%{memory_free: @gib, memory_stall: 20.0, disk_free: 1_000_000_000})
      view = line(conn, Instances.name())
      tell(view, :here, short)
      assert has_element?(view, "#thread-meters [data-pressure=stuck]", "Waits for memory")
      assert has_element?(view, "#thread-meters-line [data-part=disk]", "100%")
      refute render(view) =~ "bg-turn"
    end

    test "of a linked machine follows the load that one tells", %{conn: conn} do
      told = &HostTelemetry.to_json(reading(&1))
      FleetStub.online!("annex", %{"telemetry" => told.(%{})})
      view = line(conn, "annex")
      path = "/instances?tab=machines&item=annex"
      assert has_element?(view, "a#thread-meters-line[href='#{path}']", "CPU 54%")

      less = told.(%{memory_free: 24 * @gib})
      Ontic.Fleet.Store.update("annex", &put_in(&1.snapshot["telemetry"], less))
      OnticWeb.HostMeters.follow(view.pid, "annex")
      assert has_element?(view, "#thread-meters-line", "Memory 25%")
    end

    defp line(conn, machine) do
      session = %{"machine" => machine, "line" => true}
      {:ok, view, _html} = live_isolated(conn, OnticWeb.HostMetersTest.Page, session: session)
      view
    end
  end

  # A page of its own, since the meters are a live component.
  defmodule Page do
    use OnticWeb, :live_view

    def mount(_params, session, socket) do
      machine = session["machine"] || Ontic.Instances.name()
      {:ok, assign(socket, machine: machine, line: session["line"] == true, class: nil)}
    end

    def handle_info({:class, class}, socket), do: {:noreply, assign(socket, class: class)}

    def handle_info({:host_telemetry_changed, machine, reading}, socket) do
      OnticWeb.HostMeters.reload(self(), machine, reading)
      {:noreply, socket}
    end

    def render(assigns) do
      ~H"""
      <.live_component
        module={OnticWeb.HostMeters}
        id={OnticWeb.HostMeters.id("thread", @machine)}
        dom_id="thread-meters"
        machine={@machine}
        line={@line}
        class={@class}
      />
      """
    end
  end

  describe "the meters" do
    test "say what work waits for", %{conn: conn} do
      {:ok, view, _html} = live_isolated(conn, Page)
      look(view, "thread-meters")
      short = reading(%{memory_free: @gib, memory_stall: 20.0, working: [agent("Planner")]})
      tell(view, :here, short)
      assert has_element?(view, "#thread-meters [data-pressure=stuck]", "Work waits for memory")
      assert has_element?(view, "#thread-meters [data-part=memory][data-tone=stuck]", "97%")
      refute render(view) =~ "bg-turn"
    end

    test "names three agents, and all of them after a tap", %{conn: conn} do
      {:ok, view, _html} = live_isolated(conn, Page)
      look(view, "thread-meters")
      # The first has no thread of its own, so it opens nothing.
      working =
        for n <- 1..5,
            do: agent("Agent#{n}", %{cpu: 0.5 - n / 10, slug: (n > 1 && "a#{n}") || nil})

      tell(view, :here, reading(%{cpu: 0.9, working: working}))
      rows = "#thread-meters-working [data-agent]"
      assert view |> element("#thread-meters-working") |> render() =~ "Agent3"
      refute has_element?(view, rows, "Agent4")
      refute has_element?(view, "a[data-agent=Agent1]")
      view |> element("#thread-meters-more", "Show 2 more") |> render_click()
      assert has_element?(view, rows, "Agent5")
      view |> element("#thread-meters-more", "Show 3") |> render_click()
      refute has_element?(view, rows, "Agent5")
    end

    test "gets the columns once, then the one that runs", %{conn: conn} do
      {:ok, view, _html} = live_isolated(conn, Page)
      look(view, "thread-meters")
      assert_push_event(view, "machine:thread-meters", %{all: true})
      tell(view, :here, reading(%{working: [agent("Planner")]}))
      assert_push_event(view, "machine:thread-meters", %{all: false, names: names})
      assert names == %{"Planner" => "Planner"}
      tell(view, :here, reading(%{cpu: 0.6, working: [agent("Planner")]}))

      assert_push_event(view, "machine:thread-meters", %{
        all: false,
        names: names,
        columns: [_ | _]
      })

      assert names == %{}

      # The page around it drew anew, which says nothing of the machine.
      send(view.pid, {:class, "mt-2"})
      render(view)
      refute_push_event(view, "machine:thread-meters", %{}, 50)
    end
  end
end
