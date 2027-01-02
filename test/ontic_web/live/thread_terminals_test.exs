Code.require_file("../../ontic/workers/helpers.exs", __DIR__)

defmodule OnticWeb.ThreadTerminalsTest do
  use OnticWeb.ConnCase, async: true

  import Ontic.RuntimeCase, only: [eventually: 1]
  import Phoenix.LiveViewTest

  alias Ontic.FakeTerminals, as: Fake
  alias Ontic.{Repo, Terminals, Threads}
  alias Ontic.Terminals.Terminal

  @moduletag :web_threads

  setup :register_and_log_in_owner

  setup do
    Ontic.TestEnv.put(Ontic.Terminals, on?: true, backends: [{"fake", Fake}])
    project = Ontic.Projects.get_by_slug("triage")
    {:ok, thread} = Threads.create(project, %{title: "Tide tables"}, by: :owner)
    %{thread: thread, project: project}
  end

  defp open!(c, attrs \\ %{}) do
    attrs = Map.merge(%{origin: :human, cwd: "/work/app", title: "shell"}, attrs)
    {:ok, terminal} = Terminals.create("thread:" <> c.thread.id, Threads.domain(c.thread), attrs)
    terminal
  end

  defp page!(c, slug \\ nil) do
    {:ok, view, _html} = live(c.conn, "/chat/#{slug || c.thread.id}")
    render_hook(view, "workbench_room", %{"room" => "one"})
    render_async(view)
    view
  end

  # A page tells its panel of a change in a message of its own, so it can come a moment later.
  defp soon(view, selector, text \\ nil),
    do: Ontic.RuntimeCase.eventually(fn -> has_element?(view, selector, text) end)

  defp now(view, id, now),
    do: view |> element(".o-terminals") |> render_hook("terminal_now", %{id: id, now: now})

  @tag spec: "ontic.terminals.page_off"
  test "without the switch a thread shows no terminal and its window shows none", c do
    terminal = open!(c)
    Ontic.TestEnv.put(Ontic.Terminals, on?: false, backends: [{"fake", Fake}])
    view = page!(c)
    refute has_element?(view, "#workbench-terminals")
    refute has_element?(view, "#terminals-first")
    {:ok, window, _html} = live(c.conn, "/chat/#{c.thread.id}/terminal/#{terminal.id}")
    refute has_element?(window, "#terminal-screens")
  end

  @tag spec: "ontic.terminals.page_list"
  test "the first terminal comes from one row, and the fifth is refused", c do
    view = page!(c)
    refute has_element?(view, "#workbench-terminal-list")
    view |> element("#terminals-first") |> render_click()
    assert has_element?(view, "#workbench-terminal-list [aria-current=true]", "shell")
    for _ <- 1..3, do: view |> element("#terminals-new") |> render_click()
    titles = Terminals.list("thread:" <> c.thread.id) |> Enum.map(& &1.title)
    assert titles == ["shell", "shell 2", "shell 3", "shell 4"]
    assert has_element?(view, "#terminals-new[disabled]")

    assert {:error, :full} =
             Terminals.create("thread:" <> c.thread.id, :work, %{origin: :human, cwd: "/"})
  end

  @tag spec: "ontic.terminals.page_list"
  test "an agent's own chat and a worker have terminals too, in their own folders", c do
    agent = Ontic.Agents.get("triage-pm")
    there = Ontic.TestTmp.dir!("worker-terminal")
    ref = "bw-term#{System.unique_integer([:positive])}"
    Ontic.WorkersHelpers.worker_session!(ref, %{project_id: c.project.id, cwd: there})

    for {slug, key} <- [{agent.slug, "chat:" <> agent.id}, {ref, "worker:" <> ref}] do
      view = page!(c, slug)
      view |> element("#terminals-first") |> render_click()
      assert has_element?(view, "#workbench-terminal-list [aria-current=true]", "shell")
      assert [%{cwd: "/" <> _ = cwd, project_id: project} = terminal] = Terminals.list(key)
      assert project == c.project.id
      if slug == ref, do: assert(cwd == there)

      # Its window, and a page that hears of one that an agent opened.
      {:ok, window, _html} = live(c.conn, "/chat/#{slug}/terminal/#{terminal.id}")
      assert has_element?(window, "#terminal-screens")
      attrs = %{origin: :agent, cwd: "/tmp", title: "tide server"}
      {:ok, _} = Terminals.create(key, terminal.domain, attrs)
      assert soon(view, "#workbench-terminal-list", "tide server")
    end

    # Its worktree went, and no shell starts in another folder.
    File.rm_rf!(there)
    view = page!(c, ref)
    view |> element("#terminals-new") |> render_click()
    assert has_element?(view, "#workbench-body", "The folder of this thread is not there.")
  end

  @tag spec: "ontic.terminals.setup"
  test "a machine without tmux says what to install, and Check again opens the terminal", c do
    missing = %{tmux: nil, os: {:unix, :linux}, release: "ID=debian\n"}
    Ontic.TestEnv.put(Ontic.Terminals, on?: true, backends: [])
    Ontic.TestEnv.put(Ontic.Terminals.Setup, facts: missing)
    view = page!(c)
    view |> element("#terminals-first") |> render_click()
    assert has_element?(view, "#terminals-setup", Ontic.Instances.name())
    assert has_element?(view, "#terminals-setup-command-copy[data-copy='sudo apt install tmux']")
    refute has_element?(view, "#terminals-setup [role=status]")
    view |> element("#terminals-setup-again") |> render_click()
    assert has_element?(view, "#terminals-setup [role=status]", "Nothing changed yet")
    assert Terminals.list("thread:" <> c.thread.id) == []

    Ontic.TestEnv.put(Ontic.Terminals, on?: true, backends: [{"fake", Fake}])
    view |> element("#terminals-setup-again") |> render_click()
    refute has_element?(view, "#terminals-setup")
    assert [%{title: "shell"}] = Terminals.list("thread:" <> c.thread.id)
  end

  @tag :tmp_dir
  @tag spec: "ontic.terminals.setup"
  test "a Rex that does not start says so, and Check again tries once more", c do
    alias Ontic.Terminals.Backend.Rex
    rex = Path.join(c.tmp_dir, "rex")
    File.write!(rex, "#!/bin/sh\nexit 1\n")
    File.chmod!(rex, 0o755)
    Ontic.TestEnv.put(Rex, socket: Path.join(c.tmp_dir, "s"), program: rex, link: :no_link)
    Ontic.TestEnv.put(Ontic.Terminals, on?: true, backends: [{"rex", Rex}, {"fake", Fake}])
    view = page!(c)
    view |> element("#terminals-first") |> render_click()
    assert has_element?(view, "#terminals-setup", "Rex is not running")
    assert has_element?(view, "#terminals-setup [role=status]", "Rex did not start")
    assert has_element?(view, "#terminals-setup-command-copy[data-copy='rex server start']")
    assert Terminals.list("thread:" <> c.thread.id) == []

    Ontic.TestEnv.put(Ontic.Terminals, on?: true, backends: [{"fake", Fake}])
    view |> element("#terminals-setup-again") |> render_click()
    refute has_element?(view, "#terminals-setup")
    assert [%{title: "shell"}] = Terminals.list("thread:" <> c.thread.id)
  end

  @tag spec: "ontic.terminals.page_list"
  test "a new terminal starts at the size that the panel measured", c do
    view = page!(c)
    room = &(view |> element(".o-terminals") |> render_hook("terminal_room", &1))
    size = fn -> Terminals.list("thread:" <> c.thread.id) |> List.last() |> Terminals.facts() end

    view |> element("#terminals-first") |> render_click()
    assert {:ok, %{size: {80, 24}}} = size.()
    room.(%{cols: 53, rows: 14})
    view |> element("#terminals-new") |> render_click()
    assert {:ok, %{size: {53, 14}}} = size.()

    # What no screen can be counts as nothing said.
    room.(%{cols: "53; ls", rows: 0})
    view |> element("#terminals-new") |> render_click()
    assert {:ok, %{size: {80, 24}}} = size.()
  end

  @tag :tmp_dir
  @tag spec: "ontic.terminals.setup"
  test "one tap installs tmux and opens the terminal, and a failure leaves the command", c do
    brew = Path.join(c.tmp_dir, "brew")
    File.write!(brew, "#!/bin/sh\nsleep 0.5\necho 'Error: No room left'\nexit 1\n")
    File.chmod!(brew, 0o755)
    missing = %{tmux: nil, os: {:unix, :darwin}, release: "", brew: brew}
    Ontic.TestEnv.put(Ontic.Terminals, on?: true, backends: [])
    Ontic.TestEnv.put(Ontic.Terminals.Setup, facts: missing)
    view = page!(c)

    # Nothing is installed before the card offers it.
    view |> element(".o-terminals") |> render_hook("terminal_install", %{})
    view |> element("#terminals-first") |> render_click()
    assert has_element?(view, "#terminals-setup", "Install runs brew install tmux")
    refute has_element?(view, "#terminals-setup-command")

    ExUnit.CaptureLog.capture_log(fn ->
      view |> element("#terminals-setup-install") |> render_click()
      view |> element("#terminals-first") |> render_click()
      assert has_element?(view, "#terminals-setup-install[disabled]", "Installing tmux")
      render_async(view, 5_000)
    end)

    assert has_element?(view, "#terminals-setup [role=status]", "No room left")
    assert has_element?(view, "#terminals-setup-command", "brew install tmux")

    File.write!(brew, "#!/bin/sh\nexit 0\n")
    view |> element("#terminals-setup-again") |> render_click()
    Ontic.TestEnv.put(Ontic.Terminals, on?: true, backends: [{"fake", Fake}])
    view |> element("#terminals-setup-install") |> render_click()
    render_async(view, 5_000)
    refute has_element?(view, "#terminals-setup")
    assert [%{title: "shell"}] = Terminals.list("thread:" <> c.thread.id)
  end

  @tag spec: "ontic.terminals.setup"
  test "with a good tmux that cannot be used the page blames nothing it does not know", c do
    Ontic.TestEnv.put(Ontic.Terminals, on?: true, backends: [])

    Ontic.TestEnv.put(Ontic.Terminals.Setup,
      facts: %{tmux: "3.4", os: {:unix, :linux}, release: ""}
    )

    view = page!(c)
    view |> element("#terminals-first") |> render_click()
    assert has_element?(view, "#terminals-refused", "no terminal program")
  end

  @tag spec: "ontic.terminals.page_docked"
  test "an open terminal stands below the list, alone, and away", c do
    terminal = open!(c)
    view = page!(c)
    view |> element("#terminal-row-#{terminal.id}") |> render_click()
    assert has_element?(view, "#workbench-body[data-split] #workbench-terminal[data-place=split]")
    assert has_element?(view, "#workbench-terminals[data-open='#{terminal.id}']")
    view |> element("#terminal-more-hide") |> render_click()
    assert has_element?(view, "#workbench-terminal[data-place=alone]")
    view |> element("#workbench-back") |> render_click()
    assert has_element?(view, "#workbench-terminal[data-place=split]")
    view |> element("#workbench-full") |> render_click()
    assert has_element?(view, "#workbench-terminal[data-place=full]")
    view |> element("#workbench-full") |> render_click()
    view |> element("#terminal-away") |> render_click()
    refute has_element?(view, "#workbench-terminal")
    assert has_element?(view, "#terminal-row-#{terminal.id}")
  end

  @tag spec: "ontic.terminals.page_foot"
  test "the foot says the one state that matters most, and sharing is theirs", c do
    terminal = open!(c)
    view = page!(c)
    view |> element("#terminal-row-#{terminal.id}") |> render_click()
    assert has_element?(view, "#terminal-says[data-says=private]")
    view |> element("#terminal-access-read") |> render_click()
    assert %{access: :read} = Repo.get!(Terminal, terminal.id)
    assert has_element?(view, "#terminal-says[data-says=read]")
    now(view, terminal.id, %{hidden_input: true})
    assert has_element?(view, "#terminal-says[data-says=password]", "Needs your password")
    assert has_element?(view, "#terminal-says", "Nobody sees what you type")
    now(view, terminal.id, %{line: false, tired: false})
    assert has_element?(view, "#terminal-says[data-says=away]", "Keys do nothing")
    refute has_element?(view, "#terminal-retry")
    now(view, terminal.id, %{line: false, tired: true})
    assert has_element?(view, "#terminal-retry", "Try again")
    now(view, terminal.id, %{line: true, tired: false})
    refute has_element?(view, "#terminal-retry")
  end

  @tag spec: "ontic.terminals.page_foot"
  test "where an agent types, the foot says who opened what asks for a password", c do
    terminal = open!(c, %{origin: :agent})
    view = page!(c)
    view |> element("#terminal-row-#{terminal.id}") |> render_click()
    now(view, terminal.id, %{hidden_input: true, foreground: "python3"})
    assert has_element?(view, "#terminal-says[data-says=password]", "opened this terminal")
    assert has_element?(view, "#terminal-says", "python3 gets what you type")
    refute has_element?(view, "#terminal-says", "Nobody sees")
    now(view, terminal.id, %{hidden_input: true, foreground: nil})
    assert has_element?(view, "#terminal-says", "It gets what you type")
  end

  @tag spec: "ontic.terminals.page_native"
  test "Open in Rex says how it went, and only a backend with an app offers it", c do
    Ontic.TestEnv.put(Ontic.Terminals, on?: true, backends: [{"rex", Fake}])
    terminal = open!(c)
    view = page!(c)
    view |> element("#terminal-row-#{terminal.id}") |> render_click()
    view |> element("#terminal-more-native") |> render_click()
    render_async(view)
    assert has_element?(view, "#terminal-native[data-native=ok]", "Opened in Rex")
    view |> element("#terminal-native-dismiss") |> render_click()
    refute has_element?(view, "#terminal-native")

    for {answer, words} <- [
          {{:error, :no_app}, "Open Rex and connect it to this machine first"},
          {{:error, "Rex.app did not open."}, "Rex.app did not open."},
          {{:error, {:refused, "Rex did not answer."}}, "Rex did not answer."},
          {{:error, :unavailable}, "It did not open in Rex"}
        ] do
      Fake.put_facts(terminal.backend_ref, native: answer)
      view |> element("#terminal-more-native") |> render_click()
      render_async(view)
      assert has_element?(view, "#terminal-native", words)
      assert has_element?(view, "#terminal-native-again")
    end

    Ontic.TestEnv.put(Ontic.Terminals,
      on?: true,
      backends: [{"rex", Ontic.Terminals.Backend.Tmux}]
    )

    refute Terminals.native?(terminal)
  end

  @tag spec: "ontic.terminals.page_foot"
  test "a password they gave shows at once what it changes, until they dismiss it", c do
    terminal = open!(c)
    view = page!(c)
    view |> element("#terminal-row-#{terminal.id}") |> render_click()
    refute has_element?(view, "#terminal-taint")
    Terminals.taint(terminal.id)
    assert soon(view, "#terminal-taint", "You gave a password here")
    view |> element("#terminal-taint-dismiss") |> render_click()
    refute has_element?(view, "#terminal-taint")
  end

  defp code(view, text, lang \\ "sh", more \\ %{}) do
    view
    |> element(".o-terminals")
    |> render_hook("terminal_code", Map.merge(%{text: text, lang: lang}, more))

    render_async(view)
  end

  @tag spec: "ontic.terminals.page_chat"
  test "the code of a message opens a terminal and waits beside it, then goes to the same one",
       c do
    view = page!(c)
    code(view, "IO.puts(1)", "elixir")
    assert Terminals.list("thread:" <> c.thread.id) == []

    code(view, "mix test\n")

    assert [%{title: "mix test", origin: :run_in_terminal} = terminal] =
             Terminals.list("thread:" <> c.thread.id)

    assert has_element?(view, "#workbench-terminals[data-open='#{terminal.id}']")
    {:ok, _hub} = Ontic.Terminals.Hub.join(terminal.id)
    assert_receive {:terminal, {:staged, %{command: "mix test", by: "From the chat"}}}

    code(view, "$ git diff\n+ one", "console")
    assert_receive {:terminal, {:staged, %{command: "git diff"}}}
    assert [_one] = Terminals.list("thread:" <> c.thread.id)
    assert Fake.inputs(terminal.backend_ref) == []
  end

  @tag spec: "ontic.terminals.page_chat"
  test "one plain line runs at once, and its bar says how it went", c do
    terminal = open!(c, %{origin: :run_in_terminal})
    view = page!(c)
    at = %{now: true, key: "e-1 0"}
    code(view, "mix test", "sh", at)
    assert_push_event(view, "terminal_ran", %{key: "e-1 0", words: "Running"})
    assert {:paste, "mix test"} in Fake.inputs(terminal.backend_ref)
    assert_push_event(view, "terminal_ran", %{key: "e-1 0", words: words, failed: false}, 5_000)
    assert words =~ ~r/^[\d.]+s$/

    topic = Terminals.topic()
    code(view, "make tides", "sh", %{at | now: false})
    {:ok, hub} = Terminals.Hub.join(terminal.id)
    assert_receive {:terminal, {:staged, %{id: run}}}
    Terminals.Hub.answer(hub, run, :dismiss)
    ran = %{terminal: terminal.id, run: run, code: 2, ms: 61_000}
    Phoenix.PubSub.broadcast(Ontic.PubSub, topic, {:terminal_ran, "thread:" <> c.thread.id, ran})
    assert_push_event(view, "terminal_ran", %{words: "Exit 2 · 1:01", failed: true})
  end

  @tag spec: "ontic.terminals.page_chat"
  test "the page knows that a program runs where the code would go", c do
    terminal = open!(c, %{origin: :run_in_terminal})
    Fake.put_facts(terminal.backend_ref, idle_shell?: false)
    view = page!(c)
    assert soon(view, ".o-terminals[data-busy]")
  end

  @tag spec: "ontic.terminals.page_chat"
  test "a line that cannot run at once waits instead", c do
    terminal = open!(c, %{origin: :run_in_terminal})
    view = page!(c)
    {:ok, _hub} = Terminals.Hub.join(terminal.id)
    code(view, "rm -rf ~/quay", "sh", %{now: true, key: "e-1 0"})
    assert_receive {:terminal, {:staged, %{command: "rm -rf ~/quay"}}}
    assert_push_event(view, "terminal_waits", %{})
    refute {:paste, "rm -rf ~/quay"} in Fake.inputs(terminal.backend_ref)
  end

  @tag spec: "ontic.terminals.page_waits"
  test "a command that an agent proposed stands at the end of its thread until they decide", c do
    terminal = open!(c, %{origin: :run_in_terminal, title: "checks"})
    agent = %{id: "agent-1", session: "session-1"}
    view = page!(c)
    {:ok, _id} = Terminals.Hub.stage(terminal.id, "make", "From the chat")
    {:ok, id} = Terminals.Hub.stage(terminal.id, "git add -A\ngit commit", "Triage PM", agent)
    row = "#terminal-waits [data-open-terminal='#{terminal.id}']"
    assert soon(view, row, "git add -A ↵ git commit")
    assert has_element?(view, row, "Your call")
    assert has_element?(page!(c), row, "checks")

    {:ok, hub} = Terminals.Hub.join(terminal.id)
    Terminals.Hub.answer(hub, id, :dismiss)
    assert eventually(fn -> not has_element?(view, "#terminal-waits") end)

    {:ok, _id} = Terminals.Hub.stage(terminal.id, "make", "Triage PM", agent)
    assert soon(view, row, "make")
    {:ok, _id} = Terminals.Hub.stage(terminal.id, "make tides", "From the chat")
    assert eventually(fn -> not has_element?(view, "#terminal-waits") end)
  end

  @tag spec: "ontic.terminals.page_tray"
  test "a staged command shows whole with its reason, and whose it is", c do
    terminal = open!(c)
    view = page!(c)
    view |> element("#terminal-row-#{terminal.id}") |> render_click()
    staged = %{id: "1", command: "rm -rf build\nmake <all>", by: "From the chat", why: nil}
    now(view, terminal.id, %{staged: staged})
    assert has_element?(view, "#terminal-tray[data-own]", "Nothing runs before you say so")
    assert has_element?(view, "#terminal-tray-command", "make <all>")
    assert has_element?(view, "#terminal-tray-lines[hidden]", "2 lines")
    assert has_element?(view, "#terminal-says[data-says=staged]", "Enter runs it")

    now(view, terminal.id, %{staged: %{staged | by: "Tide clerk", why: "A program runs."}})
    assert has_element?(view, "#terminal-tray:not([data-own])", "Tide clerk staged a command")
    assert has_element?(view, "#terminal-tray-note", "A program runs.")
    now(view, terminal.id, %{staged: %{id: 1}})
    assert has_element?(view, "#terminal-tray")
    now(view, terminal.id, %{staged: nil})
    refute has_element?(view, "#terminal-tray")
  end

  @tag spec: "ontic.terminals.page_keyboard"
  test "the foot of an agent's terminal says who types, and gives the keyboard back", c do
    terminal = open!(c, %{origin: :agent})
    view = page!(c)
    view |> element("#terminal-row-#{terminal.id}") |> render_click()

    assert has_element?(
             view,
             "#terminal-row-#{terminal.id} [data-standing=typing]",
             "Agent typing"
           )

    assert has_element?(view, "#terminal-says[data-says=typing]", "Any key takes over")
    refute has_element?(view, "#terminal-access")

    now(view, terminal.id, %{keyboard: "owner", unsent: true})
    assert has_element?(view, "#terminal-says", "Send or clear your line first")
    assert has_element?(view, "#terminal-hand-back[disabled]")
    now(view, terminal.id, %{unsent: false})
    assert has_element?(view, "#terminal-says[data-says=keyboard]", "You have the keyboard")
    assert has_element?(view, "#terminal-hand-back:not([disabled])")

    Terminals.taint(terminal.id)
    render(view)
    assert has_element?(view, "#terminal-says[data-says=read]")
  end

  @tag spec: "ontic.terminals.page_end"
  test "a program that failed keeps its row until Close, one that ended well until they return",
       c do
    [bad, good] = [open!(c), open!(c, %{title: "shell 2"})]
    view = page!(c)
    Terminals.closed(bad.id, 2)
    Terminals.closed(good.id, 0)
    # The page hands the change on to its panel, so it is there a moment later.
    assert eventually(fn -> has_element?(view, "#terminal-row-#{bad.id}", "Exit 2") end)
    assert eventually(fn -> has_element?(view, "#terminal-row-#{good.id}", "Exit 0") end)

    again = page!(c)
    refute has_element?(again, "#terminal-row-#{good.id}")
    again |> element("#terminal-row-#{bad.id}") |> render_click()
    assert has_element?(again, "#terminal-again", "Run again")
    again |> element("#terminal-close") |> render_click()
    refute Repo.get(Terminal, bad.id)
    assert has_element?(again, "#terminals-first")
  end

  @tag spec: "ontic.terminals.page_window"
  test "the window of a terminal shows it, and the panel leaves the screen to it", c do
    terminal = open!(c)
    {:ok, window, _html} = live(c.conn, "/chat/#{c.thread.id}/terminal/#{terminal.id}")
    assert has_element?(window, "#terminal-window-bar", "shell")
    assert has_element?(window, "#terminal-screens[data-open='#{terminal.id}']")

    view = page!(c)
    view |> element("#terminal-row-#{terminal.id}") |> render_click()
    now(view, terminal.id, %{out: true})
    assert has_element?(view, "#terminal-out", "open in its own window")
    refute has_element?(view, "#terminal-room")
  end

  @tag spec: "ontic.terminals.page_window"
  test "the window has the foot of the workbench, and both follow each other", c do
    terminal = open!(c)
    {:ok, window, _html} = live(c.conn, "/chat/#{c.thread.id}/terminal/#{terminal.id}")
    view = page!(c)
    view |> element("#terminal-row-#{terminal.id}") |> render_click()

    window |> element("#terminal-access-read") |> render_click()
    assert soon(view, "#terminal-says[data-says=read]")
    view |> element("#terminal-access-private") |> render_click()
    assert soon(window, "#terminal-says[data-says=private]")

    now(window, terminal.id, %{hidden_input: true, owner: "other", cols: 140, wider: true})
    assert has_element?(window, "#terminal-says[data-says=password]", "Needs your password")
    assert has_element?(window, "#terminal-width #terminal-sideways")

    Terminals.closed(terminal.id, 2)
    assert soon(window, "#terminal-says[data-says=ended]", "Exit 2")
    refute has_element?(window, "#terminal-access")
  end

  @tag spec: "ontic.terminals.page_window"
  test "a terminal of another thread has no window here", c do
    terminal = open!(c)
    {:ok, other} = Threads.create(c.project, %{title: "Other"}, by: :owner)
    {:ok, window, _html} = live(c.conn, "/chat/#{other.id}/terminal/#{terminal.id}")
    refute has_element?(window, "#terminal-screens")
  end
end
