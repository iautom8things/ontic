defmodule OnticWeb.HostMetersTest do
  # The Machine section in a machine's sheet, on /instances and in a thread, and who works there.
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
      "capabilities" => %{"telemetry" => true},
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

    Ontic.Fleet.Store.update("annex", &put_in(&1.snapshot, Map.take(snapshot, ["host_load"])))
    view = page(conn, "/workers")
    assert has_element?(view, "#rail-machines-sheet-annex", "Load average")
    refute has_element?(view, "##{id} [data-meters]")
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
      "capabilities" => %{"telemetry" => true},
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

    at = Ontic.Stamp.clock(seen)
    assert has_element?(view, "#thread-meters", "Last heard at #{at}. The figures are from then.")
    assert has_element?(view, "#thread-meters-working", "Agent1")
    assert_push_event(view, "machine:thread-meters", %{off: true, heard: ^slot})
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
        section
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

  describe "a thread's Machine section" do
    # A page of its own, since the section is a live component.
    defmodule Page do
      use OnticWeb, :live_view

      def mount(_params, %{"waits" => waits?}, socket), do: {:ok, assign(socket, waits?: waits?)}
      def handle_info({:waits, waits?}, socket), do: {:noreply, assign(socket, waits?: waits?)}

      def handle_info({:host_telemetry_changed, machine, reading}, socket) do
        OnticWeb.HostMeters.reload(self(), machine, reading)
        {:noreply, socket}
      end

      def render(assigns) do
        ~H"""
        <.live_component
          module={OnticWeb.HostMeters}
          id={OnticWeb.HostMeters.id("thread", Ontic.Instances.name())}
          dom_id="thread-meters"
          machine={Ontic.Instances.name()}
          section
          waits?={@waits?}
        />
        """
      end
    end

    defp section(conn, waits?) do
      {:ok, view, _html} = live_isolated(conn, Page, session: %{"waits" => waits?})
      look(view, "thread-meters")
      tell(view, :here, reading(%{working: [agent("Planner")]}))
      view
    end

    test "is one line while something waits, until they pick", %{conn: conn} do
      view = section(conn, true)
      assert has_element?(view, "#thread-meters-line", "Memory 69%")
      refute has_element?(view, "#thread-meters [data-meters]")

      view |> element("#thread-meters-compact", "Expand") |> render_click()
      assert has_element?(view, "#thread-meters [data-meters]")
      assert has_element?(view, "#thread-meters-working", "Planner")

      # What comes to wait later leaves their pick alone.
      send(view.pid, {:waits, false})
      send(view.pid, {:waits, true})
      assert has_element?(view, "#thread-meters-compact", "Compact")
    end

    test "says how the machine is, and what is short in the compact line too", %{conn: conn} do
      view = section(conn, false)
      assert has_element?(view, "#thread-meters [data-pressure=quiet]", "Calm")
      assert has_element?(view, "#thread-meters [data-meters]")

      {:ok, view, _html} = live_isolated(conn, Page, session: %{"waits" => false})
      look(view, "thread-meters")
      short = reading(%{memory_free: @gib, memory_stall: 20.0, working: [agent("Planner")]})
      tell(view, :here, short)
      assert has_element?(view, "#thread-meters [data-pressure=stuck]", "Work waits for memory")
      assert has_element?(view, "#thread-meters [data-part=memory][data-tone=stuck]", "97%")
      view |> element("#thread-meters-compact", "Compact") |> render_click()
      assert has_element?(view, "#thread-meters [data-pressure=stuck]", "Waits for memory")
      assert has_element?(view, "#thread-meters-line a[href='/chat/planner']", "Planner")
      refute render(view) =~ "bg-turn"
    end

    test "names three agents, and all of them after a tap", %{conn: conn} do
      {:ok, view, _html} = live_isolated(conn, Page, session: %{"waits" => false})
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
      {:ok, view, _html} = live_isolated(conn, Page, session: %{"waits" => false})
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
      send(view.pid, {:waits, true})
      render(view)
      refute_push_event(view, "machine:thread-meters", %{}, 50)
    end
  end
end
