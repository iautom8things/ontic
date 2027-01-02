defmodule OnticWeb.TerminalsLiveTest do
  # The page and Cmd K over this machine and a second installation behind a real link.
  use OnticWeb.ConnCase, async: true

  import Ontic.RuntimeCase, only: [eventually: 1]
  import Phoenix.LiveViewTest

  alias Ontic.FakeTerminals, as: Fake
  alias Ontic.Fleet.Manager
  alias Ontic.{FleetStub, HostFiles, Instances, LinkInMiddle, Projects, SecondInstall}
  alias Ontic.{Terminals, Threads}
  alias OnticWeb.{DomainFocus, TerminalList}

  @moduletag :web_threads
  @moduletag spec: "ontic.terminals.page_all"

  setup :register_and_log_in_owner

  setup do
    FleetStub.use_stub!()
    Ontic.ToolsHelpers.seed!()
    Ontic.TestEnv.put(Terminals, backends: [{"fake", Fake}], on?: true)
    n = System.unique_integer([:positive])

    %{
      work: thread!("Oakfield", n, :work, "Tide tables"),
      home: thread!("Meadow", n, :personal, "Hedges")
    }
  end

  # A test keeps the name of its project until it ends, and two that share one can deadlock.
  defp thread!(name, n, domain, title) do
    slug = "#{String.downcase(name)}-#{n}"
    {:ok, project} = Projects.create(:owner, %{name: name, slug: slug, domain: domain})
    login = %{harness: :claude, profile: to_string(domain), title: title}
    {:ok, thread} = Threads.create(project, login, by: :owner)
    thread
  end

  defp open!(thread, title, facts \\ %{}, attrs \\ %{}) do
    attrs =
      Map.merge(
        %{origin: :human, cwd: "/work/app", title: title, project_id: thread.project_id},
        attrs
      )

    {:ok, terminal} = Terminals.create("thread:" <> thread.id, Threads.domain(thread), attrs)
    Fake.put_facts(terminal.backend_ref, facts)
    terminal
  end

  @runs %{idle_shell?: false, foreground: "node", canonical?: true, echo?: true}
  @asks %{idle_shell?: false, foreground: "sudo", canonical?: true, echo?: false}

  defp page!(c) do
    {:ok, view, _html} = live(c.conn, ~p"/terminals")
    render_async(view, 5_000)
    view
  end

  defp soon(view, selector, text \\ nil),
    do: assert(eventually(fn -> has_element?(view, selector, text) end))

  defp row(terminal, machine \\ "here"), do: "#terminal-#{machine}-#{terminal.id}"

  defp titles(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("a[id^=terminal-open-]")
    |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))
  end

  test "what waits comes first, then what runs, then the idle shells, each leading to its workbench",
       c do
    idle = open!(c.home, "scratch")
    runs = open!(c.home, "dev server", @runs, %{cwd: "/work/meadow"})
    agents = open!(c.work, "test watcher", @runs, %{origin: :agent})
    asks = open!(c.work, "migration", @asks)
    view = page!(c)

    assert titles(view) == ["migration", "dev server", "test watcher", "scratch"]
    assert has_element?(view, "#terminals-summary", "4 open")
    assert has_element?(view, "#terminals-summary", "1 needs you")
    refute has_element?(view, "#terminals-machines")

    assert has_element?(view, row(asks) <> " [data-lamp=turn]", "Needs password")
    assert has_element?(view, row(asks) <> " [data-open][data-kind=turn]", "Open")
    assert has_element?(view, row(asks), "Oakfield · Tide tables")
    assert has_element?(view, row(runs) <> " [data-lamp=live]", "Running")
    assert has_element?(view, row(runs) <> " [data-open][data-kind=quiet]", "Open")
    assert has_element?(view, row(runs), "/work/meadow")
    assert has_element?(view, row(agents) <> " [data-lamp=live]", "Agent typing")
    assert has_element?(view, row(idle) <> " [data-lamp=quiet]", "Idle")
    assert has_element?(view, row(idle) <> " [data-domain=personal]")

    path = "/chat/#{c.work.id}?terminal=#{asks.id}"
    assert has_element?(view, row(asks) <> " a[href='#{path}']", "migration")
    window = "/chat/#{c.work.id}/terminal/#{asks.id}"
    assert has_element?(view, row(asks) <> " a[href='#{window}'][target=_blank]")

    {:ok, thread, _html} = live(c.conn, path)
    render_async(thread)
    assert has_element?(thread, "#workbench-terminal", "migration")
  end

  test "a command that waits needs the owner, and a backend that cannot tell calls nobody", c do
    waits = open!(c.work, "checks", %{}, %{origin: :run_in_terminal})

    {:ok, _run} =
      Terminals.Hub.stage(waits.id, "make ship", "Triage PM", %{
        id: Ecto.UUID.generate(),
        session: Ecto.UUID.generate()
      })

    unknown = %{idle_shell?: :unknown, canonical?: :unknown, echo?: :unknown}
    silent = open!(c.work, "far shell", unknown)
    view = page!(c)
    assert has_element?(view, row(waits) <> " [data-lamp=turn]", "Command waits")
    assert has_element?(view, row(silent) <> " [data-lamp=quiet]", "No answer")
    assert has_element?(view, "#terminals-summary", "1 needs you")
  end

  test "the search, the state and the domain focus narrow the list", c do
    open!(c.home, "scratch")
    open!(c.home, "dev server", @runs, %{cwd: "/work/meadow-site"})
    open!(c.work, "migration", @asks)
    view = page!(c)
    search = &(view |> form("#terminals-search", %{q: &1}) |> render_change())

    for {words, found} <- [
          {"node", ["dev server"]},
          {"meadow-site", ["dev server"]},
          {"tide", ["migration"]},
          {"hedges", ["dev server", "scratch"]}
        ] do
      search.(words)
      assert titles(view) == found
    end

    search.("zzz")
    assert has_element?(view, "#terminals-none", "No terminal here matches “zzz”.")
    view |> element("#terminals-clear") |> render_click()
    view |> element("#terminals-state-needs") |> render_click()
    assert titles(view) == ["migration"]
    view |> element("#terminals-state-open") |> render_click()

    DomainFocus.set(:personal)
    assert eventually(fn -> titles(view) == ["dev server", "scratch"] end)
    refute has_element?(view, "#terminals [data-domain]")
  end

  test "an idle shell ends at once, and one with a program asks first", c do
    idle = open!(c.home, "scratch")
    runs = open!(c.home, "dev server", @runs)
    view = page!(c)

    view |> element("#terminal-close-here-#{idle.id}") |> render_click()
    soon(view, "#terminals-toast", "Ended scratch.")
    assert Terminals.get(idle.id) == nil

    view |> element("#terminal-close-here-#{runs.id}") |> render_click()

    assert has_element?(
             view,
             "#terminal-end-sheet",
             "End \"dev server\" and its running process?"
           )

    view |> element("#terminal-keep") |> render_click()
    refute has_element?(view, "#terminal-end-sheet")
    assert Terminals.get(runs.id)

    view |> element("#terminal-close-here-#{runs.id}") |> render_click()
    view |> element("#terminal-end") |> render_click()
    soon(view, "#terminals-empty", "No open terminals.")
    assert Terminals.get(runs.id) == nil

    # Both stand under Ended until they are taken out.
    view |> element("#terminals-state-ended") |> render_click()
    assert has_element?(view, row(runs) <> " [data-lamp=quiet]", "Ended")
    refute has_element?(view, row(runs) <> " a[href*=terminal]")
    view |> element("#terminal-close-here-#{runs.id}") |> render_click()
    soon(view, "#terminals-toast", "Removed dev server.")
    assert eventually(fn -> titles(view) == ["scratch"] end)
  end

  test "a shell that started a program since the last look is not ended without asking", c do
    shell = open!(c.home, "scratch")
    view = page!(c)
    Fake.put_facts(shell.backend_ref, @runs)
    view |> element("#terminal-close-here-#{shell.id}") |> render_click()
    soon(view, "#terminal-end-sheet", "scratch")
    assert Terminals.get(shell.id)
  end

  test "the app of a backend opens from the row, and says when it is not there", c do
    terminal = open!(c.home, "scratch")
    view = page!(c)
    native = "#terminal-native-here-#{terminal.id}"
    view |> element(native) |> render_click()
    soon(view, "#terminals-toast", "Opened scratch")
    Fake.put_facts(terminal.backend_ref, native: {:error, :no_app})
    view |> element(native) |> render_click()
    soon(view, "#terminals-toast", "connect it to this machine first")
    Fake.put_facts(terminal.backend_ref, native: {:error, "Rex.app did not open."})
    view |> element(native) |> render_click()
    soon(view, "#terminals-toast", "Rex.app did not open.")
  end

  @tag spec: "ontic.terminals.page_off"
  test "while terminals are off the page reads none and leads to the switch", c do
    open!(c.home, "scratch")
    Ontic.TestEnv.put(Terminals, backends: [{"fake", Fake}], on?: false)
    view = page!(c)
    assert has_element?(view, "#terminals-off a[href='/instances']")
    assert titles(view) == []
    search_palette(view, "terminal")
    refute has_element?(view, "#palette-group-open-terminals")
  end

  test "a link for one domain gets only the terminals of threads that it may open", c do
    open!(c.home, "scratch")
    open!(c.work, "migration")
    conn = &%Plug.Conn{assigns: %{peer_domains: &1, peer_name: "annex"}}
    titles = &(&1 |> conn.() |> TerminalList.answer() |> Enum.map(fn row -> row.title end))
    assert titles.([:work, :personal]) == ["scratch", "migration"]
    assert titles.([:personal]) == ["scratch"]
    assert titles.([:work]) == ["migration"]
    assert titles.([]) == []
  end

  defp search_palette(view, query) do
    view |> form("#palette-form", %{"q" => query}) |> render_change()
    render_async(view, 5_000)
  end

  @tag spec: "ontic.terminals.palette"
  test "Cmd K finds open terminals by title, program, folder and chat, below an exact name", c do
    open!(c.home, "scratch")
    runs = open!(c.home, "dev server", @runs, %{cwd: "/work/meadow-site"})
    open!(c.work, "migration", @asks)
    view = page!(c)
    found = "#palette-group-open-terminals [data-palette-row]"

    labels = fn ->
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(found)
      |> LazyHTML.attribute("data-label")
    end

    search_palette(view, "term")
    assert labels.() == ["migration", "dev server", "scratch"]
    assert has_element?(view, "#palette-terminals-count", "3 open")
    assert has_element?(view, "#palette-terminals-count", "1 needs you")
    assert has_element?(view, found <> " [data-lamp=turn]", "Needs password")
    path = "/chat/#{c.home.id}?terminal=#{runs.id}"
    assert has_element?(view, found <> " a[href='#{path}']", "dev server")

    search_palette(view, "node")
    assert labels.() == ["dev server"]
    assert has_element?(view, found, "node")

    search_palette(view, "hedges")
    assert labels.() == ["dev server", "scratch"]

    groups =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("[id^=palette-group-][role=group]")
      |> LazyHTML.attribute("id")

    assert Enum.take(groups, 2) == ["palette-group-threads", "palette-group-open-terminals"]

    search_palette(view, "zzz")
    assert labels.() == []
  end

  describe "a linked machine" do
    setup c do
      there =
        SecondInstall.start!("annex", fn conn ->
          OnticWeb.AgentEndpoint.call(conn, OnticWeb.AgentEndpoint.init([]))
        end)

      middle = LinkInMiddle.start!(there.port)
      SecondInstall.link!(%{there | port: middle.port}, "one-key")
      allow!(there, true)
      %{there: there, middle: middle, far: open!(c.work, "migration", @runs)}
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

    # Both installations have one database here, so each terminal stands on both.
    test "lists its terminals beside those of this one, and its own open and end there", c do
      view = page!(c)
      far = row(c.far, "annex")
      soon(view, far, "migration")
      assert has_element?(view, "#terminals-summary", "2 open across 2 machines")
      assert has_element?(view, far <> " [data-instance=annex]")
      assert has_element?(view, far <> " [data-lamp=live]", "Running")
      place = "/instances/annex/chat/#{c.work.id}"
      assert has_element?(view, far <> " a[href='#{place}?terminal=#{c.far.id}']", "migration")
      assert has_element?(view, far <> " a[href='#{place}/terminal/#{c.far.id}']")

      view |> element("#terminals-machine-annex") |> render_click()
      refute has_element?(view, row(c.far))
      assert has_element?(view, far)

      view |> element("#terminal-close-annex-#{c.far.id}") |> render_click()
      view |> element("#terminal-end") |> render_click()
      soon(view, "#terminals-toast", "Ended migration.")
      assert Terminals.get(c.far.id) == nil

      # One that ended without a failure can be taken out from here too.
      view |> element("#terminals-state-ended") |> render_click()
      soon(view, far, "Ended")
      view |> element("#terminal-close-annex-#{c.far.id}") |> render_click()
      soon(view, "#terminals-toast", "Removed migration.")
      assert Ontic.Repo.get(Terminals.Terminal, c.far.id) == nil
    end

    test "opens its workbench on that terminal", c do
      {:ok, view, _html} =
        live(c.conn, "/instances/annex/chat/#{c.work.id}?terminal=#{c.far.id}")

      render_hook(view, "workbench_room", %{"room" => "one"})
      soon(view, "#workbench-terminal", "migration")
    end

    test "that does not allow terminals, or is away, is named and the rest stays", c do
      view = page!(c)
      soon(view, row(c.far, "annex"))
      allow!(c.there, false)
      send(view.pid, :again)
      soon(view, "#terminals-linked-annex", "annex does not allow terminals")
      refute has_element?(view, row(c.far, "annex"))
      assert has_element?(view, row(c.far))

      LinkInMiddle.down(c.middle)
      assert eventually(fn -> Terminals.Linked.way("annex") == {:error, :offline} end)
      send(view.pid, :again)
      soon(view, "#terminals-linked-annex", "annex is out of reach")
    end

    @tag spec: "ontic.terminals.palette"
    test "has its terminals in Cmd K with its name, and a focus leaves the others out", c do
      view = page!(c)
      search_palette(view, "migration")
      far = "#palette-group-open-terminals [data-instance=annex]"
      soon(view, far)
      DomainFocus.set(:personal)
      search_palette(view, "migration")
      refute has_element?(view, far)
    end
  end
end
