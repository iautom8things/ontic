defmodule OnticWeb.HostMetersTest do
  # The meters of a machine in its sheet and on /instances, and who works there.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages
  @moduletag spec: "ontic.web.shell.req.host_telemetry"

  import Phoenix.LiveViewTest

  alias Ontic.{FleetStub, Instances, ToolsHelpers}
  alias Ontic.Ops.{HostLoad, HostTelemetry}
  alias OnticWeb.Components.HostTelemetry, as: Meters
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

  defp text(html),
    do: html |> LazyHTML.from_fragment() |> LazyHTML.text() |> String.replace(~r/\s+/, " ")

  test "a sheet in sight follows the machine, and one out of sight stays as it was", %{conn: conn} do
    for {path, strip} <- [{"/workers", "rail-machines"}, {"/threads", "threads-machines"}] do
      view = page(conn, path)
      id = MachineStrip.dom_id(strip, :meters, Instances.name())
      tell(view, :here, reading())
      refute has_element?(view, "##{id}", "54%")

      look(view, id)
      tell(view, :here, reading(%{working: [agent("Planner")]}))
      assert has_element?(view, "##{id} [role=meter][aria-valuenow='54']")
      assert has_element?(view, "##{id}", "22 / 32 GB")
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
    tell(view, :here, reading())
    assert has_element?(view, "#instance-meters [data-part=disk]", "148 / 256 GB")
    refute has_element?(view, "#instance-meters-working")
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

    look(view, id)
    tell(view, "annex", reading(%{working: [agent("Planner")], more: 2}))
    assert has_element?(view, "##{id}-working a[href='/instances/annex/chat/planner']")
    assert has_element?(view, "##{id}-working summary", "(3)")
    assert has_element?(view, "##{id}-working", "2 more")

    Ontic.Fleet.Store.update("annex", &put_in(&1.snapshot, Map.take(snapshot, ["host_load"])))
    view = page(conn, "/workers")
    assert has_element?(view, "#rail-machines-sheet-annex", "Load average")
    refute has_element?(view, "##{id} [data-meters]")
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
      assert has_element?(view, "#thread-meters-line", "Memory 22 / 32 GB")
      refute has_element?(view, "#thread-meters [data-meters]")

      view |> element("#thread-meters-compact", "Expand") |> render_click()
      assert has_element?(view, "#thread-meters [data-meters]")
      assert has_element?(view, "#thread-meters-working", "Planner")

      # What comes to wait later leaves their pick alone.
      send(view.pid, {:waits, false})
      send(view.pid, {:waits, true})
      assert has_element?(view, "#thread-meters-compact", "Compact")
    end

    test "says how the machine is, and names what is short in one line too", %{conn: conn} do
      view = section(conn, false)
      assert has_element?(view, "#thread-meters [data-pressure=quiet]", "Calm")
      assert has_element?(view, "#thread-meters [data-meters]")

      tell(view, :here, reading(%{memory_free: @gib, memory_stall: 20.0}))
      assert has_element?(view, "#thread-meters [data-pressure=stuck]", "High pressure")
      view |> element("#thread-meters-compact", "Compact") |> render_click()
      assert has_element?(view, "#thread-meters-line .text-stuck-ink", "Memory 31 / 32 GB")
    end
  end

  describe "telemetry/1" do
    defp meters(reading, load \\ nil) do
      render_component(&Meters.telemetry/1,
        id: "m",
        machine: "annex",
        here?: true,
        reading: reading,
        load: load
      )
    end

    test "is red with words where work waits, and never orange" do
      hot = HostLoad.snapshot({50.0, 1.0, 1.0}, 16)
      full = %{cpu: 0.92, memory_free: @gib, memory_stall: 20.0, swap_used: 4 * @gib}
      html = meters(reading(full), hot)

      for words <- ["92%", "16 cores · 3.12× load", "Work waits for the CPU"],
          do: assert(text(html) =~ words)

      assert text(html) =~ "Work waits for memory"
      doc = LazyHTML.from_fragment(html)

      tones =
        for part <- ~w(cpu memory swap disk) do
          doc |> LazyHTML.query("#m-#{part}") |> LazyHTML.attribute("data-tone") |> hd()
        end

      assert tones == ~w(stuck stuck ink quiet)
      refute html =~ "turn"
    end

    test "has no swap row without swap, and a dash for what is unknown" do
      html = meters(reading(%{swap_total: 0, swap_used: 0, cpu: nil}))
      refute html =~ "Swap"
      doc = LazyHTML.from_fragment(html)
      assert doc |> LazyHTML.query("[data-part=cpu]") |> LazyHTML.text() =~ "–"
      assert Enum.empty?(LazyHTML.query(doc, "#m-cpu"))
    end

    test "names five agents and counts the rest" do
      working = for n <- 1..7, do: agent("Agent#{n}", %{slug: if(n > 1, do: "a#{n}")})
      html = meters(reading(%{working: working}))
      assert text(html) =~ "(7)"
      assert text(html) =~ "2 more"
      assert html =~ "Agent5"
      refute html =~ "Agent6"
      # One without a thread of its own opens nothing.
      refute html =~ "/chat/agent1"
    end
  end
end
