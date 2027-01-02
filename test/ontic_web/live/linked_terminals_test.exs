defmodule OnticWeb.LinkedTerminalsTest do
  # The page here and a thread of a second installation, over a real link.
  use OnticWeb.ConnCase, async: true

  import Ontic.RuntimeCase, only: [eventually: 1]
  import Phoenix.LiveViewTest

  alias Ontic.FakeTerminals, as: Fake
  alias Ontic.Fleet.{Manager, Store}

  alias Ontic.{
    FleetStub,
    Holds,
    HostFiles,
    Instances,
    LinkInMiddle,
    Projects,
    SecondInstall,
    Terminals,
    Threads
  }

  alias OnticWeb.ThreadLive.Remote

  @moduletag :web_threads
  @moduletag spec: "ontic.terminals.page_linked"

  setup :register_and_log_in_owner

  setup do
    FleetStub.use_stub!()
    Ontic.ToolsHelpers.seed!()
    Ontic.TestEnv.put(Terminals, backends: [{"fake", Fake}], on?: true)

    there =
      SecondInstall.start!("annex", fn conn ->
        OnticWeb.AgentEndpoint.call(conn, OnticWeb.AgentEndpoint.init([]))
      end)

    middle = LinkInMiddle.start!(there.port)
    SecondInstall.link!(%{there | port: middle.port}, "one-key")
    allow!(there, true)
    # A test keeps the name of its project until it ends, and two that share one can deadlock.
    n = System.unique_integer([:positive])
    project = %{name: "Oakfield #{n}", slug: "oakfield-#{n}", domain: :work}
    {:ok, project} = Projects.create(:owner, project)
    login = %{harness: :claude, profile: "work", title: "Tide tables"}
    {:ok, thread} = Threads.create(project, login, by: :owner)
    thread = thread |> Ecto.Changeset.change(worktree: "/work/oakfield") |> Ontic.Repo.update!()
    %{there: there, middle: middle, thread: thread}
  end

  defp allow!(there, on?) do
    SecondInstall.at(there, fn ->
      change =
        &{:ok,
         Enum.map(&1, fn link ->
           Map.merge(link, %{"may_terminal_here" => on?, "terminals_off" => not on?})
         end)}

      :ok = HostFiles.update_json(Instances.peers_path(), [], change)
      Manager.check_now()
    end)
  end

  defp page!(c) do
    {:ok, view, _html} = live(c.conn, "/instances/annex/chat/#{c.thread.id}")
    render_hook(view, "workbench_room", %{"room" => "one"})
    loaded(view)
  end

  # The stream from there is open, so what it tells from now on arrives.
  defp loaded(view) do
    assert eventually(fn -> :sys.get_state(view.pid).socket.assigns.remote.loaded end)
    view
  end

  defp soon(view, selector, text \\ nil),
    do: assert(eventually(fn -> has_element?(view, selector, text) end))

  defp open!(view) do
    soon(view, "#terminals-first:not([disabled])")
    view |> element("#terminals-first") |> render_click()
    soon(view, "#workbench-terminal")
    [terminal | _] = Terminals.Terminal |> Ontic.Repo.all() |> Enum.sort_by(& &1.inserted_at)
    terminal
  end

  defp now(view, id, now),
    do: view |> element(".o-terminals") |> render_hook("terminal_now", %{id: id, now: now})

  test "a thread there opens, shares and ends a terminal, and the page gets its address", c do
    # A terminal opens on a device that is known.
    view = page!(%{c | conn: Plug.Conn.delete_session(c.conn, :unlisted)})
    terminal = open!(view)
    soon(view, "#workbench-terminal-list [aria-current=true] [data-instance=annex]")
    assert has_element?(view, "#terminal-machine", "annex")

    # Add output to message goes as a chip over the field that keeps this draft.
    [draft] =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(".o-terminals")
      |> LazyHTML.attribute("data-thread")

    assert has_element?(
             view,
             "#composer-input[data-thread='#{draft}'], #composer [data-thread='#{draft}'], #composer[data-thread='#{draft}']"
           )

    assert has_element?(view, "#composer[data-chips=true]")
    render_hook(view, "chip-add", %{kind: "output", label: "shell", body: "$ make\nok"})
    assert has_element?(view, "#composer-chips [data-chip=output]", "last 2 lines")

    place = "/instances/annex/chat/#{c.thread.id}"
    assert has_element?(view, "#terminal-pop")
    assert has_element?(view, ".o-terminals[data-place='#{place}']")

    view |> element(".o-terminals") |> render_hook("terminal_token", %{id: terminal.id})
    assert_reply view, %{at: "/live/linked-terminal/websocket"} = reply
    assert is_binary(reply.token)

    view |> element("#terminal-access-read") |> render_click()
    assert eventually(fn -> Terminals.get(terminal.id).access == :read end)
    soon(view, "#terminal-says[data-says=read]")

    view |> element("#terminal-more-end") |> render_click()
    soon(view, "#terminals-first")
    assert Terminals.get(terminal.id) == nil
  end

  defp paste(view, text),
    do:
      view
      |> element(".o-terminals")
      |> render_hook("terminal_code", %{"text" => text, "lang" => "sh"})

  @tag spec: "ontic.terminals.page_chat"
  test "the code of a message waits in a terminal there, in theirs and not in an agent's", c do
    attrs = %{origin: :agent, cwd: "/work/oakfield", title: "agent", access: :type}
    {:ok, %{id: agents}} = Terminals.create("thread:" <> c.thread.id, :work, attrs)
    view = page!(c)
    paste(view, "git status\n")
    soon(view, "#workbench-terminal-list [aria-current=true]", "git status")
    [%{id: theirs}] = for t <- Terminals.list("thread:" <> c.thread.id), t.id != agents, do: t
    {:ok, _hub} = Terminals.Hub.join(theirs)
    assert_receive {:terminal, {:staged, %{command: "git status", by: "From the chat"}}}

    # The next one goes beside the same, in place of the first.
    paste(view, "ls")
    assert_receive {:terminal, {:staged, %{command: "ls"}}}
    assert length(Terminals.list("thread:" <> c.thread.id)) == 2

    assert Enum.all?(
             Terminals.list("thread:" <> c.thread.id),
             &(Fake.inputs(&1.backend_ref) == [])
           )
  end

  defp run(view, text, key \\ "e-1 0") do
    code = %{"text" => text, "lang" => "sh", "now" => true, "key" => key}
    view |> element(".o-terminals") |> render_hook("terminal_code", code)
  end

  @tag spec: "ontic.terminals.page_chat"
  test "one plain line runs there at once, and the stream says how it ended", c do
    view = page!(c)
    assert has_element?(view, ".o-terminals:not([data-busy])")
    run(view, "mix test")
    assert_push_event(view, "terminal_ran", %{key: "e-1 0", words: "Running"}, 10_000)
    [terminal] = Terminals.list("thread:" <> c.thread.id)
    assert {:paste, "mix test"} in Fake.inputs(terminal.backend_ref)
    assert_push_event(view, "terminal_ran", %{words: words, failed: false}, 10_000)
    assert words =~ ~r/^[\d.]+s$/
  end

  defp ended!(c, terminal, run, code \\ 2) do
    ran = %{terminal: terminal.id, run: run, code: code, ms: 61_000}
    told = {:terminal_ran, "thread:" <> c.thread.id, ran}

    SecondInstall.at(c.there, fn ->
      Phoenix.PubSub.broadcast(Ontic.PubSub, Terminals.topic(), told)
    end)
  end

  @tag spec: "ontic.terminals.page_chat"
  test "a line that may not run there waits, and one that waits says how it ended", c do
    view = page!(c)
    run(view, "rm -rf ~/quay", "e-2 1")
    assert_push_event(view, "terminal_waits", %{}, 10_000)
    [terminal] = Terminals.list("thread:" <> c.thread.id)
    {:ok, _hub} = Terminals.Hub.join(terminal.id)
    assert_receive {:terminal, {:staged, %{id: run, command: "rm -rf ~/quay"}}}
    assert Fake.inputs(terminal.backend_ref) == []
    ended!(c, terminal, run)
    words = "Exit 2 · 1:01"
    assert_push_event(view, "terminal_ran", %{key: "e-2 1", words: ^words, failed: true}, 5_000)
  end

  test "without the switch a run opens the workbench with the reason, and no end is told", c do
    view = page!(c)
    run(view, "rm -rf ~/quay")
    assert_push_event(view, "terminal_waits", %{}, 10_000)
    [terminal] = Terminals.list("thread:" <> c.thread.id)
    {:ok, _hub} = Terminals.Hub.join(terminal.id)
    assert_receive {:terminal, {:staged, %{id: run}}}
    allow!(c.there, false)
    ended!(c, terminal, run)
    refute_push_event(view, "terminal_ran", %{words: "Exit 2 · 1:01"}, 300)

    run(view, "ls")
    assert_push_event(view, "terminal_waits", %{}, 5_000)
    soon(view, "#terminal-no-way[data-why=not_allowed]")
  end

  test "after a gap in the stream a run that nobody heard of names its terminal", c do
    view = page!(c)
    run(view, "mix test")
    assert_push_event(view, "terminal_ran", %{words: "Running"}, 10_000)
    LinkInMiddle.down(c.middle)
    assert eventually(fn -> Terminals.Linked.way("annex") == {:error, :offline} end)
    LinkInMiddle.up(c.middle)
    assert_push_event(view, "terminal_ran", %{words: "See its terminal"}, 20_000)
  end

  # As an agent of the thread there proposes it.
  defp proposed!(c, command) do
    SecondInstall.at(c.there, fn ->
      attrs = %{origin: :run_in_terminal, cwd: "/work/oakfield", title: "checks"}
      {:ok, terminal} = Terminals.create("thread:" <> c.thread.id, :work, attrs)
      agent = %{id: "agent-1", session: "session-1"}
      {:ok, id} = Terminals.Hub.stage(terminal.id, command, "Triage PM", agent)
      {terminal, id}
    end)
  end

  defp closed!(c) do
    {:ok, view, _html} = live(c.conn, "/instances/annex/chat/#{c.thread.id}")
    loaded(view)
  end

  @tag spec: "ontic.terminals.page_waits"
  test "a command that an agent there proposed stands at the thread's end until they decide", c do
    view = closed!(c)
    {terminal, staged} = proposed!(c, "git add -A\ngit commit")
    row = "#terminal-waits [data-open-terminal='#{terminal.id}']"
    soon(view, row, "git add -A ↵ git commit")
    soon(closed!(c), row, "checks")

    # The row opens a terminal that the closed workbench did not list yet.
    render_hook(view, "open_workbench", %{"id" => nil})
    view |> element(".o-terminals") |> render_hook("terminal", %{"id" => terminal.id})
    soon(view, "#workbench-terminal-list [aria-current=true]", "checks")

    SecondInstall.at(c.there, fn ->
      terminal.id |> Terminals.Supervisor.whereis() |> Terminals.Hub.answer(staged, :dismiss)
    end)

    assert eventually(fn -> not has_element?(view, "#terminal-waits") end)
  end

  # As Ask first holds commands of the thread's agent there.
  defp held!(c, terminal, commands) do
    SecondInstall.at(c.there, fn ->
      attrs = %{thread_id: c.thread.id, project_id: c.thread.project_id, domain: :work}
      session = Ontic.ToolsHelpers.session!(Ontic.Agents.get(c.thread.agent_id), attrs)
      row = %{agent_id: session.agent_id, session_id: session.id, project_id: nil, turn: 1}

      for command <- commands do
        call = %Ontic.Runtime.Gate.Call{
          tool: "terminal.run",
          command: command,
          cwd: "/work/oakfield",
          input: %{"terminal" => terminal.id, "title" => terminal.title}
        }

        {:ok, hold} = Holds.open_tool(row, call, :delete, "held-#{System.unique_integer()}")
        :ok = Ontic.Attention.broadcast()
        hold
      end
    end)
  end

  defp agents!(c) do
    SecondInstall.at(c.there, fn ->
      attrs = %{origin: :agent, cwd: "/work/oakfield", title: "tide server", access: :type}
      {:ok, terminal} = Terminals.create("thread:" <> c.thread.id, :work, attrs)
      terminal
    end)
  end

  @tag spec: "ontic.terminals.held"
  test "a command held there is answered in the tray of its terminal, the tapped one first", c do
    terminal = agents!(c)
    [first, second] = held!(c, terminal, ["rm -rf build\nmake", "make tides"])
    view = closed!(c)
    row = &"[id$='hold-#{&1.ref}-marker']"
    soon(view, row.(second), "make tides")

    # The page takes an answer once the snapshot from there has the hold too.
    waits = fn -> Enum.map(:sys.get_state(view.pid).socket.assigns.attention.rows, & &1.id) end
    assert eventually(fn -> "peer-annex--hold-#{second.ref}" in waits.() end)
    soon(view, ".o-terminals[data-listed*='#{terminal.id}']")

    view |> element(row.(second)) |> render_click()
    soon(view, "#terminal-tray[data-held=#{second.ref}]", "make tides")
    name = :sys.get_state(view.pid).socket.assigns.remote.thread.speaker
    assert is_binary(name) and name != c.thread.title
    assert has_element?(view, "#terminal-tray-title", "#{name} wants to run this")
    assert has_element?(view, "#terminal-tray-more", "1 more waits after it.")
    view |> element("#terminal-deny") |> render_click()
    assert eventually(fn -> Holds.get(second.id).status == :denied end)
    soon(view, "#terminal-tray[data-held=#{first.ref}]", "rm -rf build")

    {:ok, window, _html} =
      live(c.conn, "/instances/annex/chat/#{c.thread.id}/terminal/#{terminal.id}")

    soon(window, "#terminal-tray[data-held=#{first.ref}]")
    assert has_element?(window, "#terminal-tray-title", "#{name} wants to run this")
    assert has_element?(window, "#terminal-says[data-says=held]", "#{name} waits")
    window |> element("#terminal-allow") |> render_click()
    assert eventually(fn -> Holds.get(first.id).status == :approved end)
    refute has_element?(window, "#terminal-tray[data-held=#{first.ref}]")
  end

  @tag spec: "ontic.terminals.held"
  test "where the link has no terminals, a command held there opens its card", c do
    allow!(c.there, false)
    [hold] = held!(c, agents!(c), ["make tides"])
    view = closed!(c)
    row = "[id$='hold-#{hold.ref}-marker']"
    soon(view, row)
    view |> element(row) |> render_click()
    soon(view, "#workbench-meta[data-card]")
    refute has_element?(view, "#terminal-tray")
  end

  @tag spec: "ontic.terminals.page_waits"
  test "without the switch the stream names no terminal and no command", c do
    fleet = Ontic.Env.get(Ontic.Fleet, [])
    Ontic.TestEnv.put(Ontic.Fleet, Keyword.put(fleet, :heartbeat_ms, 50))
    allow!(c.there, false)
    view = closed!(c)
    {%{id: id}, _staged} = proposed!(c, "make tides")
    soon(view, ".o-terminals[data-unsure]")

    # A row that asks for one all the same gets the reason.
    render_hook(view, "open_workbench", %{"id" => nil})
    view |> element(".o-terminals") |> render_hook("terminal", %{"id" => id})
    soon(view, "#terminals-no-way[data-why=not_allowed]")
    allow!(c.there, true)
    # What it says once it may is the first that arrives.
    soon(view, "#terminal-waits", "make tides")
  end

  @tag spec: "ontic.terminals.page_opened"
  test "a list that changes there changes in an open workbench", c do
    view = closed!(c)
    render_hook(view, "open_workbench", %{"id" => nil})
    open!(view)
    {terminal, _id} = proposed!(c, "make")
    soon(view, "#workbench-terminal-list", "checks")

    # The rows of the messages go by the list, also once the workbench is closed.
    render_hook(view, "close_workbench", %{})
    refute has_element?(view, "#workbench-body[data-open]")
    {%{id: id}, _staged} = proposed!(c, "make tides")
    soon(view, ".o-terminals[data-listed*='#{id}']")
    assert has_element?(view, ".o-terminals[data-listed*='#{terminal.id}']")
  end

  @tag spec: "ontic.terminals.page_opened"
  test "the row where an agent opened a terminal comes over the link" do
    terminal = %{id: "t-1", title: "tide server"}
    at = ~U[2026-12-09 08:00:00Z]
    answer = %{harness: :claude, name: "Triage PM", note: nil}
    entry = %{id: "terminal-c-1", type: :terminal, terminal: terminal, head?: true, at: at}

    json = entry |> Map.put(:answer, answer) |> Remote.entry_json() |> Jason.encode!()
    assert [read] = json |> Jason.decode!() |> Remote.decoded("annex")
    assert %{type: :terminal, terminal: ^terminal, head?: true, at: ^at} = read
    assert read.answer.name == "Triage PM"
  end

  test "an Ontic there before the step that runs gets Paste alone", c do
    Store.update("annex", &put_in(&1, [:snapshot, "protocol_version"], 20))
    view = page!(c)
    soon(view, ".o-terminals[data-busy]")
  end

  test "code that cannot go there says why, and a closed panel asks nothing", c do
    Store.update("annex", &put_in(&1, [:snapshot, "protocol_version"], 19))
    {:ok, view, _html} = live(c.conn, "/instances/annex/chat/#{c.thread.id}")
    assert has_element?(view, ".o-terminals")
    refute has_element?(view, "#terminals-first")
    render_hook(view, "workbench_room", %{"room" => "one"})
    paste(view, "ls")
    soon(view, "#terminals-refused", "Update annex to paste code")
    assert Terminals.list("thread:" <> c.thread.id) == []

    Store.update("annex", &put_in(&1, [:snapshot, "protocol_version"], 20))
    allow!(c.there, false)
    paste(view, "ls")
    soon(view, "#terminals-no-way[data-why=not_allowed]")
  end

  test "a link without the switch is quiet until they ask, and then says where it is", c do
    allow!(c.there, false)
    view = page!(c)
    soon(view, "#terminals-first")
    refute has_element?(view, "#terminals-no-way")
    view |> element("#terminals-first") |> render_click()
    soon(view, "#terminals-no-way[data-why=not_allowed]", "Allow terminals")
    assert has_element?(view, "#terminals-no-way", "in its link to birch")
  end

  test "taking the switch back takes the screen away, and giving it again brings it back", c do
    view = page!(c)
    terminal = open!(view)
    allow!(c.there, false)
    # The page tells that its line broke, and asks there why.
    now(view, terminal.id, %{line: false})
    soon(view, "#terminal-no-way[data-why=not_allowed]")
    assert has_element?(view, ".o-terminals[data-listed='[]']:not([data-open])")
    assert has_element?(view, "#terminal-row-#{terminal.id} [data-standing=not_allowed]")
    refute has_element?(view, "#terminal-room")

    allow!(c.there, true)
    view |> element("#terminal-row-#{terminal.id}") |> render_click()
    soon(view, ".o-terminals[data-open='#{terminal.id}']")

    # Its own window came back, and may have got what this page was refused.
    allow!(c.there, false)
    now(view, terminal.id, %{out: true, line: false})
    soon(view, "#terminal-no-way")
    allow!(c.there, true)
    now(view, terminal.id, %{out: false})
    soon(view, ".o-terminals[data-open='#{terminal.id}']")
  end

  test "a machine that goes away leaves the last screen, and its line brings it back", c do
    view = page!(c)
    terminal = open!(view)
    LinkInMiddle.down(c.middle)
    assert eventually(fn -> Terminals.Linked.way("annex") == {:error, :offline} end)
    now(view, terminal.id, %{line: false, tired: true})
    soon(view, "#terminal-machine-away", "annex is away.")
    assert has_element?(view, "#terminal-room")
    assert has_element?(view, "#terminal-says[data-says=away]")
    assert has_element?(view, "#terminal-row-#{terminal.id} [data-standing=away]")
    refute has_element?(view, "#terminal-retry")
    view |> element("#terminal-machine-try") |> render_click()
    soon(view, "#terminal-machine-away", "annex is still away.")

    LinkInMiddle.up(c.middle)
    assert eventually(fn -> Terminals.Linked.way("annex") == :ok end)
    now(view, terminal.id, %{line: true})
    assert eventually(fn -> not has_element?(view, "#terminal-machine-away") end)
  end

  test "Try says that the machine is still away, also when the page reads the list again meanwhile",
       c do
    view = page!(c)
    open!(view)
    LinkInMiddle.down(c.middle)
    assert eventually(fn -> Terminals.Linked.way("annex") == {:error, :offline} end)

    # The page finds its stream gone at its own time. Here it reads again right after the tap.
    page = view.pid
    id = {__MODULE__, make_ref()}

    :telemetry.attach(
      id,
      [:phoenix, :live_component, :handle_event, :start],
      fn _event, _at, %{event: event}, _config ->
        if self() == page and event == "terminal_try",
          do:
            Phoenix.LiveView.send_update(OnticWeb.ThreadPanel,
              id: "workbench-linked",
              terminals_changed: true
            )
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)

    Phoenix.LiveView.send_update(page, OnticWeb.ThreadPanel,
      id: "workbench-linked",
      terminals_changed: true
    )

    soon(view, "#terminal-machine-away", "annex is away.")
    view |> element("#terminal-machine-try") |> render_click()
    soon(view, "#terminal-machine-away", "annex is still away.")
  end

  defp window!(c, id) do
    {:ok, window, _html} = live(c.conn, "/instances/annex/chat/#{c.thread.id}/terminal/#{id}")
    window
  end

  test "a terminal there has a window of its own, which shares and ends with it", c do
    terminal = open!(page!(c))
    window = window!(%{c | conn: Plug.Conn.delete_session(c.conn, :unlisted)}, terminal.id)
    soon(window, "#terminal-window-bar", terminal.title)
    assert has_element?(window, "#terminal-machine", "annex")
    assert has_element?(window, ".o-terminals[data-window][data-open='#{terminal.id}']")

    window |> element(".o-terminals") |> render_hook("terminal_token", %{id: terminal.id})
    assert_reply window, %{at: "/live/linked-terminal/websocket"} = reply
    assert is_binary(reply.token)

    window |> element("#terminal-access-read") |> render_click()
    soon(window, "#terminal-says[data-says=read]")

    Terminals.closed(terminal.id, 3)
    now(window, terminal.id, %{closed: true})
    soon(window, "#terminal-says[data-says=ended]", "Exit 3")
    refute has_element?(window, "#terminal-again")
  end

  test "the window says why it has no way, and is back as soon as the machine is", c do
    terminal = open!(page!(c))
    window = window!(c, terminal.id)
    soon(window, "#terminal-room")
    LinkInMiddle.down(c.middle)
    assert eventually(fn -> Terminals.Linked.way("annex") == {:error, :offline} end)
    now(window, terminal.id, %{line: false})
    soon(window, "#terminal-machine-away", "annex is away.")
    LinkInMiddle.up(c.middle)
    assert eventually(fn -> not has_element?(window, "#terminal-machine-away") end)

    allow!(c.there, false)
    now(window, terminal.id, %{line: false})
    soon(window, "#terminal-no-way[data-why=not_allowed]")
    assert has_element?(window, ".o-terminals[data-listed='[]']:not([data-open])")
    soon(window!(c, terminal.id), "#terminal-no-way[data-why=not_allowed]")
  end

  test "a terminal of no thread there has no window, and without the switch none has", c do
    open!(page!(c))
    window = window!(c, Ecto.UUID.generate())
    soon(window, "#terminal-window", "it was never here")
    Ontic.TestEnv.put(Terminals, backends: [{"fake", Fake}])
    refute has_element?(window!(c, Ecto.UUID.generate()), ".o-terminals")
  end

  test "an older Ontic there asks for its update", c do
    Store.update("annex", &put_in(&1, [:snapshot, "protocol_version"], 13))
    view = page!(c)
    soon(view, "#terminals-first")
    view |> element("#terminals-first") |> render_click()
    soon(view, "#terminals-no-way[data-why=updating]", "Update annex")
  end

  test "one that ended there stays with its last screen until they close it", c do
    view = page!(c)
    terminal = open!(view)
    Terminals.closed(terminal.id, 0)
    now(view, terminal.id, %{closed: true})
    soon(view, "#terminal-row-#{terminal.id} [data-standing=ended]")
    view |> element("#terminal-close") |> render_click()
    soon(view, "#terminals-first")
  end
end
