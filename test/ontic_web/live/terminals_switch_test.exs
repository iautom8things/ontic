defmodule OnticWeb.TerminalsSwitchTest do
  # The owner turns terminals on and off on /instances, and everything follows at once.
  use OnticWeb.ConnCase, async: true

  import Ontic.RuntimeCase, only: [eventually: 1]
  import Phoenix.LiveViewTest

  alias Ontic.FakeTerminals, as: Fake
  alias Ontic.{Settings, Terminals, Threads, Tools}

  @moduletag :web_pages
  @moduletag spec: "ontic.terminals.switch"

  setup :register_and_log_in_owner

  setup do
    Ontic.FleetStub.use_stub!()
    %{triage: project} = Ontic.ToolsHelpers.seed!()
    # No `on?` here, so the owner's own switch decides.
    Ontic.TestEnv.put(Terminals, backends: [{"fake", Fake}])
    {:ok, thread} = Threads.create(project, %{title: "Tide tables"}, by: :owner)
    attrs = %{origin: :human, cwd: "/tmp", title: "shell"}
    {:ok, terminal} = Terminals.create("thread:" <> thread.id, Threads.domain(thread), attrs)
    %{thread: thread, terminal: terminal}
  end

  defp instances!(conn) do
    {:ok, view, _html} = live(conn, ~p"/instances")
    render_async(view)
    view
  end

  defp tap!(view), do: view |> element("#instance-terminals-switch") |> render_click()
  defp tools, do: for(%{family: Ontic.Tools.Terminal, name: name} <- Tools.all(), do: name)

  test "it is on with nothing set, also where other settings were saved before, and a stored off stays" do
    assert Terminals.on?()
    {:ok, _} = Settings.put_limits(:owner, %{"worker_cap" => 3}, 0)
    assert Terminals.on?()
    assert length(tools()) == 6

    :ok = Terminals.switch(:owner, false)
    {:ok, _} = Settings.put_limits(:owner, %{"worker_cap" => 4}, 2)
    refute Terminals.on?()
    assert tools() == []
  end

  test "a tap takes terminals off open pages, and the next shows them again", c do
    :ok = Terminals.switch(:owner, false)
    {:ok, page, _html} = live(c.conn, "/chat/#{c.thread.id}")
    render_hook(page, "workbench_room", %{"room" => "one"})
    view = instances!(c.conn)
    assert has_element?(view, "#instance-terminals-switch[aria-checked=false]")
    refute has_element?(page, ".o-terminals")
    assert tools() == []

    tap!(view)
    assert Terminals.on?()
    assert has_element?(view, "#instance-terminals-switch[aria-checked=true]")
    assert eventually(fn -> has_element?(page, "#workbench-terminal-list", "shell") end)
    assert length(tools()) == 6
    {:ok, window, _html} = live(c.conn, "/chat/#{c.thread.id}/terminal/#{c.terminal.id}")
    assert has_element?(window, "#terminal-room")

    tap!(view)
    refute Terminals.on?()
    assert eventually(fn -> not has_element?(page, ".o-terminals, #workbench-terminal-list") end)
    assert eventually(fn -> not has_element?(window, "#terminal-room") end)
    assert tools() == []

    # What runs there goes on, and is back with the next tap.
    assert Terminals.get(c.terminal.id).closed_at == nil
    tap!(view)
    assert eventually(fn -> has_element?(page, "#workbench-terminal-list", "shell") end)
  end

  test "only the owner switches, and the settings beside it stay", c do
    {:ok, _} = Settings.put_limits(:owner, %{"worker_cap" => 3}, 0)

    for actor <- [{:agent, "a"}, {:system, :seeds}, {:owner, "peer:laptop"}],
        do: assert({:error, :owner_only} = Terminals.switch(actor, false))

    assert Terminals.on?()
    tap!(instances!(c.conn))
    refute Terminals.on?()
    assert Settings.limit(:worker_cap) == 3
  end

  test "an open socket closes as the owner turns terminals off", c do
    {:ok, state} = OnticWeb.TerminalSocket.init(OnticWeb.TerminalSocket.linked(c.terminal))
    :ok = Terminals.switch(:owner, false)
    assert_receive {:terminals_switched, false} = told

    assert {:stop, :normal, {4404, _why}, _state} =
             OnticWeb.TerminalSocket.handle_info(told, state)
  end
end
