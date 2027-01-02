defmodule Ontic.Terminals.HubTest do
  use Ontic.DataCase, async: true

  alias Ontic.FakeTerminals, as: Fake
  alias Ontic.Terminals
  alias Ontic.Terminals.{Hub, Terminal}
  alias Ontic.Threads.Thread

  @moduletag :runtime

  defmodule Away do
    def open(_ref, _sink), do: {:error, :unavailable}
  end

  setup do
    Ontic.TestEnv.put(Ontic.Terminals, backends: [{"fake", Fake}])
    agent = Repo.one!(from a in Ontic.Agents.Agent, where: a.slug == "triage-pm")
    row = %Thread{agent_id: agent.id, harness: :claude, profile: "work", permission: :ask}
    thread = Repo.insert!(row)

    {:ok, terminal} =
      Terminals.create("thread:" <> thread.id, :work, %{origin: :human, cwd: "/work/app"})

    on_exit(fn -> stop_hub(terminal.id) end)
    %{thread: thread, terminal: terminal, ref: terminal.backend_ref}
  end

  # It outlives the viewers by a minute, and the test's database by as much.
  defp stop_hub(id) do
    for {pid, _} <- Registry.lookup(Ontic.Terminals.Registry, id),
        do: DynamicSupervisor.terminate_child(Ontic.Terminals.Hubs, pid)
  end

  # What a viewer got until now. The Hub answers a call after all it was sent before, and a seed it
  # asked for meanwhile stands before the second one.
  defp got(hub) do
    :sys.get_state(hub)
    :sys.get_state(hub)
    drain([])
  end

  defp drain(events) do
    receive do
      {:terminal, event} -> drain([event | events])
    after
      0 -> Enum.reverse(events)
    end
  end

  defp output(events), do: for({:output, bytes} <- events, into: "", do: bytes)

  # Sends what waits for the 8 ms to end.
  defp flush(hub) do
    send(hub, :flush)
    got(hub)
  end

  @tag spec: "ontic.terminals.rows"
  test "create keeps a row that list finds until the program ends", c do
    assert [%Terminal{backend: "fake", access: :private}] =
             Terminals.list("thread:" <> c.thread.id)

    {:ok, hub} = Hub.join(c.terminal.id)
    down = Process.monitor(hub)
    Fake.exit_program(c.ref, 3)
    assert_receive {:terminal, {:closed, :exited}}
    assert_receive {:DOWN, ^down, _, _, :normal}
    assert Terminals.list("thread:" <> c.thread.id) == []
    assert %{last_exit_code: 3, closed_at: %DateTime{}} = Repo.get!(Terminal, c.terminal.id)
    assert {:error, :gone} = Hub.join(c.terminal.id)
  end

  @tag spec: "ontic.terminals.rows"
  test "a terminal whose backend is away keeps its row, and close ends one", c do
    {:ok, _hub} = Hub.join(c.terminal.id)
    Fake.lose(c.ref)
    assert_receive {:terminal, {:closed, :gone}}
    assert [terminal] = Terminals.list("thread:" <> c.thread.id)
    assert :ok = Terminals.close(terminal)
    assert Terminals.list("thread:" <> c.thread.id) == []
  end

  # Rex can tell the Hub the signal of a program it killed before close/1 has its answer.
  @tag spec: "ontic.terminals.rows"
  test "one they ended has no exit code, also when the Hub hears one first", c do
    Terminals.closed(c.terminal.id, 129)
    assert :ok = Terminals.close(c.terminal)
    assert %{last_exit_code: nil, closed_at: %DateTime{}} = Repo.get!(Terminal, c.terminal.id)
    assert Terminals.shown("thread:" <> c.thread.id) == []
  end

  @tag spec: "ontic.terminals.rows"
  test "a program that ended while nobody watched closes its row, a backend that is away does not",
       c do
    Ontic.TestEnv.put(Ontic.Terminals, backends: [{"fake", Away}])
    assert {:error, :unavailable} = Hub.join(c.terminal.id)
    assert [_open] = Terminals.list("thread:" <> c.thread.id)

    Ontic.TestEnv.put(Ontic.Terminals, backends: [{"fake", Fake}])
    Fake.exit_program(c.ref, 3)
    assert {:error, :gone} = Hub.join(c.terminal.id)
    assert Terminals.list("thread:" <> c.thread.id) == []
    assert %{last_exit_code: nil, closed_at: %DateTime{}} = Repo.get!(Terminal, c.terminal.id)
  end

  @tag spec: "ontic.terminals.rows"
  test "a terminal that is gone without a word closes its row too", c do
    {:ok, hub} = Hub.join(c.terminal.id)
    got(hub)
    Fake.vanish(c.ref)
    send(hub, :look)
    assert_receive {:terminal, {:closed, :exited}}, 3_000
    assert Terminals.list("thread:" <> c.thread.id) == []
  end

  @tag spec: "ontic.terminals.rows"
  test "without a backend nothing opens", c do
    Ontic.TestEnv.put(Ontic.Terminals, backends: [])
    attrs = %{origin: :human, cwd: "/"}
    assert {:error, :unavailable} = Terminals.create("thread:" <> c.thread.id, :work, attrs)
    assert {:error, :unavailable} = Hub.join(c.terminal.id)
  end

  @tag spec: "ontic.terminals.hub"
  test "a viewer gets the screen and then what comes after, once", c do
    Fake.print(c.ref, "before\e[6n")
    {:ok, hub} = Hub.join(c.terminal.id)

    assert [{:seed_start, {80, 24}}, {:output, "before"}, :seed_end, {:state, state}] = got(hub)

    assert state == %{
             access: :private,
             foreground: "sh",
             idle: true,
             hidden_input: false,
             viewers: 1
           }

    Fake.print(c.ref, "one")
    assert output(got(hub)) == "one"
    Fake.print(c.ref, "two\e[c")
    Fake.print(c.ref, "three")
    assert output(flush(hub)) == "twothree"
  end

  @tag spec: "ontic.terminals.hub"
  test "a second viewer gets a seed of its own, and the first loses nothing by it", c do
    {:ok, hub} = Hub.join(c.terminal.id)
    got(hub)
    test = self()

    # "x" came before the seed, so the seed has it, and the first viewer gets it by itself.
    :sys.suspend(hub)
    second = spawn_link(fn -> second(c.terminal.id, test) end)
    Fake.print(c.ref, "x")
    :sys.resume(hub)
    assert_receive {:second, [{:seed_start, _}, {:output, "x"}, :seed_end, {:state, _}]}
    assert output(flush(hub)) == "x"

    Fake.print(c.ref, "y")
    assert output(flush(hub)) == "y"
    send(second, {:more, hub})
    assert_receive {:second, [{:output, "y"}]}
  end

  @tag spec: "ontic.terminals.hub"
  test "a seed nobody asked for starts every viewer again", c do
    {:ok, hub} = Hub.join(c.terminal.id)
    Fake.print(c.ref, "screen")
    got(hub)
    :ok = Fake.seed(c.ref, 1_000)
    assert [{:seed_start, _}, {:output, "screen"}, :seed_end | _] = got(hub)
  end

  @tag spec: "ontic.terminals.prefer"
  test "a host can prefer another backend, and gets the next one when that is away", c do
    defmodule NotThere do
      def available?, do: false
    end

    Ontic.TestEnv.put(Ontic.Terminals, backends: [{"fake", Fake}, {"tmux", Fake}])

    create = fn ->
      Terminals.create("thread:" <> c.thread.id, :work, %{origin: :human, cwd: "/"})
    end

    assert {:ok, %{backend: "fake"}} = create.()
    Ontic.TestEnv.put(:host_file, %{terminals: %{backend: "tmux"}})
    assert {:ok, %{backend: "tmux"}} = create.()
    Ontic.TestEnv.put(Ontic.Terminals, backends: [{"fake", Fake}, {"tmux", NotThere}])
    assert {:ok, %{backend: "fake"}} = create.()
  end

  @tag spec: "ontic.terminals.hub"
  test "what follows the seed at once reaches the new viewer", c do
    {:ok, hub} = Hub.join(c.terminal.id)
    got(hub)
    viewer = spawn(fn -> receive(do: (:never -> :ok)) end)
    {:ok, ^hub} = Hub.join(c.terminal.id, viewer)
    Fake.print(c.ref, "after")
    flush(hub)
    {:messages, messages} = Process.info(viewer, :messages)
    assert "after" == output(for {:terminal, event} <- messages, do: event)
    Process.exit(viewer, :kill)
  end

  defp second(id, test) do
    {:ok, hub} = Hub.join(id)
    send(test, {:second, got(hub)})

    receive do
      {:more, hub} -> send(test, {:second, got(hub)})
    end
  end

  @tag spec: "ontic.terminals.credit"
  test "a viewer that draws too slowly misses the middle and then sees the screen again", c do
    {:ok, hub} = Hub.join(c.terminal.id)
    got(hub)
    chunk = String.duplicate("a", 200 * 1024)

    sent = for _ <- 1..5, do: (Fake.print(c.ref, chunk) && flush(hub)) |> output() |> byte_size()
    assert Enum.sum(sent) == 2 * byte_size(chunk)

    # Half of it is not enough.
    Hub.ack(hub, byte_size(chunk))
    assert got(hub) == []
    Fake.print(c.ref, "end")
    Hub.ack(hub, byte_size(chunk))
    assert [{:seed_start, _}, {:output, seed}, :seed_end | _] = got(hub)
    assert byte_size(seed) == 256 * 1024
    assert String.ends_with?(seed, "end")

    Hub.ack(hub, byte_size(seed))
    Fake.print(c.ref, "on")
    assert output(flush(hub)) == "on"
  end

  @tag spec: "ontic.terminals.credit"
  test "one that does not catch up is let go, and holds up nobody", c do
    {:ok, hub} = Hub.join(c.terminal.id)
    got(hub)
    for _ <- 1..4, do: Fake.print(c.ref, String.duplicate("a", 200 * 1024))
    flush(hub)
    me = self()
    %{viewers: %{^me => %{at: {:behind, since}}}} = :sys.get_state(hub)
    send(hub, {:slow, me, since})
    assert {:closed, :slow} in got(hub)
    assert %{viewers: viewers} = :sys.get_state(hub)
    assert viewers == %{}
  end

  @tag spec: "ontic.terminals.hub"
  test "it ends when nobody watches, the program does not, and the next viewer starts one", c do
    viewer = spawn(fn -> receive(do: (:stop -> :ok)) end)
    {:ok, hub} = Hub.join(c.terminal.id, viewer)
    send(hub, :idle)
    assert %{viewers: %{^viewer => _}} = :sys.get_state(hub)

    down = Process.monitor(hub)
    gone = Process.monitor(viewer)
    send(viewer, :stop)
    assert_receive {:DOWN, ^gone, _, _, _}
    eventually_empty(hub)
    send(hub, :idle)
    assert_receive {:DOWN, ^down, _, _, :normal}
    assert {:ok, %{alive?: true}} = Fake.facts(c.ref)
    assert {:ok, next} = Hub.join(c.terminal.id)
    assert next != hub
  end

  # The viewer's end reaches the Hub and this test in no fixed order.
  defp eventually_empty(hub) do
    if :sys.get_state(hub).viewers != %{}, do: eventually_empty(hub)
  end

  @tag spec: "ontic.terminals.input"
  test "input reaches the program in order and in pieces, and a size as asked", c do
    {:ok, hub} = Hub.join(c.terminal.id)
    long = String.duplicate("é", 50_000)
    Hub.input(hub, {:bytes, long})
    Hub.input(hub, {:paste, "two\nlines"})
    Hub.resize(hub, {100, 30}, :take)
    assert {:size, 100, 30, :ontic} in got(hub)
    assert [{:bytes, one}, {:bytes, two}, {:paste, "two\nlines"}] = Fake.inputs(c.ref)
    assert one <> two == long
    assert String.valid?(one)
  end

  @tag spec: "ontic.terminals.hidden_input"
  test "viewers hear when a password prompt waits", c do
    {:ok, hub} = Hub.join(c.terminal.id)
    got(hub)
    Fake.put_facts(c.ref, canonical?: true, echo?: false, foreground: "sudo")
    send(hub, :look)
    assert [{:state, %{hidden_input: true, foreground: "sudo"}}] = got(hub)
    send(hub, :look)
    assert got(hub) == []
  end

  @tag spec: "ontic.terminals.taint"
  test "what is typed at a hidden prompt closes the terminal to agents for good", c do
    tainted? = fn -> Repo.get!(Terminal, c.terminal.id).tainted_after_auth end
    {:ok, hub} = Hub.join(c.terminal.id)
    Hub.input(hub, {:bytes, "ls\r"})
    got(hub)
    send(hub, :look)
    got(hub)
    Fake.put_facts(c.ref, canonical?: true, echo?: false)
    send(hub, :look)
    got(hub)
    # A plain answer to a program under sudo is no secret.
    Fake.put_facts(c.ref, foreground: "sudo", echo?: true)
    send(hub, :look)
    Hub.input(hub, {:bytes, "y"})
    send(hub, :look)
    got(hub)
    refute tainted?.()
    Fake.put_facts(c.ref, echo?: false)
    send(hub, :look)
    got(hub)
    # The prompt alone closes nothing.
    refute tainted?.()
    Hub.input(hub, {:bytes, "s"})
    got(hub)
    assert tainted?.()

    Fake.put_facts(c.ref, canonical?: false)
    send(hub, :look)
    got(hub)
    assert tainted?.()
  end

  @tag spec: "ontic.terminals.taint"
  test "a prompt that printed nothing is found as soon as somebody types", c do
    {:ok, hub} = Hub.join(c.terminal.id)
    got(hub)
    Fake.put_facts(c.ref, canonical?: true, echo?: false)
    :sys.replace_state(hub, &%{&1 | looked_at: &1.looked_at - 501})
    Hub.input(hub, {:bytes, "secret\r"})
    got(hub)
    assert Repo.get!(Terminal, c.terminal.id).tainted_after_auth
  end

  @tag spec: "ontic.terminals.keyboard"
  test "a staged command runs only at an idle prompt, and waits with a reason otherwise", c do
    {:ok, hub} = Hub.join(c.terminal.id)
    {:ok, id} = Hub.stage(c.terminal.id, "mix test", "Triage")
    assert_receive {:terminal, {:staged, %{id: ^id, why: nil}}}

    for facts <- [
          # An editor, then a password prompt, then sudo with its echo off.
          [foreground: "vim", idle_shell?: false],
          [foreground: "sh", idle_shell?: false, canonical?: true, echo?: false],
          [foreground: "sudo", idle_shell?: true, canonical?: false, echo?: false],
          [foreground: "sh", idle_shell?: :unknown, canonical?: true, echo?: true]
        ] do
      Fake.put_facts(c.ref, facts)
      Hub.answer(hub, id, :run)

      assert_receive {:terminal,
                      {:staged, %{id: ^id, why: "A program runs in the terminal" <> _}}}

      assert Fake.inputs(c.ref) == []
    end

    Fake.put_facts(c.ref, foreground: "sh", idle_shell?: true, canonical?: false, echo?: false)
    Hub.answer(hub, id, :run)
    assert_receive {:terminal, {:staged, nil}}
    assert {:paste, "mix test"} in Fake.inputs(c.ref)
  end

  @tag spec: "ontic.terminals.taint"
  test "a look always follows what came while one was due", c do
    {:ok, hub} = Hub.join(c.terminal.id)
    Hub.input(hub, {:bytes, "a"})
    Hub.input(hub, {:bytes, "b"})
    got(hub)
    send(hub, :look)
    assert %{look: timer, look_again?: false} = :sys.get_state(hub)
    assert is_reference(timer)
  end

  @tag spec: "ontic.terminals.taint"
  test "a secret typed before anybody looked at the prompt counts too", c do
    {:ok, hub} = Hub.join(c.terminal.id)
    got(hub)
    Fake.put_facts(c.ref, canonical?: true, echo?: false)
    Hub.input(hub, {:paste, "secret"})
    send(hub, :look)
    got(hub)
    assert Repo.get!(Terminal, c.terminal.id).tainted_after_auth
  end

  # What a shell with the hook prints around a command.
  defp starts(c), do: Fake.print(c.ref, "\e]133;C;aid=#{c.terminal.id}\a")
  defp ends(c, code), do: Fake.print(c.ref, "\e]133;D;#{code};aid=#{c.terminal.id}\a")

  defp look(hub) do
    send(hub, :look)
    got(hub)
  end

  defp follow!(c) do
    Phoenix.PubSub.subscribe(Ontic.PubSub, Terminals.topic())
    {:ok, hub} = Hub.join(c.terminal.id)
    got(hub)
    hub
  end

  @tag spec: "ontic.terminals.codes"
  test "a command of Ontic tells its code and its time, and no mark is shown", c do
    hub = follow!(c)
    {:ok, run} = Hub.run(c.terminal.id, "mix test")
    assert {:paste, "mix test"} in Fake.inputs(c.ref)
    starts(c)
    Fake.print(c.ref, "1 failure\r\n\e]133;D;9;aid=another\a")
    ends(c, 2)
    {thread, terminal} = {"thread:" <> c.thread.id, c.terminal.id}

    assert_receive {:terminal_ran, ^thread, %{terminal: ^terminal, run: ^run, code: 2, ms: ms}}
    assert ms in 0..5_000
    assert output(flush(hub)) == "1 failure\r\n\e]133;D;9;aid=another\a"

    # One that the owner types next tells nothing.
    Hub.input(hub, {:bytes, "ls\r"})
    starts(c)
    ends(c, 0)
    look(hub)
    look(hub)
    refute_received {:terminal_ran, _, _}
  end

  @tag spec: "ontic.terminals.codes"
  test "a staged command tells its end under the id it was staged with", c do
    hub = follow!(c)
    {:ok, id} = Hub.stage(c.terminal.id, "make", "From the chat")
    Hub.answer(hub, id, :run)
    got(hub)
    starts(c)
    ends(c, 0)
    assert_receive {:terminal_ran, _, %{run: ^id, code: 0}}
  end

  @tag spec: "ontic.terminals.codes"
  test "without marks the time comes alone, at the second look at an idle prompt", c do
    hub = follow!(c)
    {:ok, run} = Hub.run(c.terminal.id, "sleep 1")
    Fake.put_facts(c.ref, idle_shell?: false, foreground: "sleep")
    look(hub)
    look(hub)
    refute_received {:terminal_ran, _, _}
    Fake.put_facts(c.ref, idle_shell?: true, foreground: "sh")
    look(hub)
    refute_received {:terminal_ran, _, _}
    look(hub)
    assert_received {:terminal_ran, _, %{run: ^run, code: nil}}
  end

  @tag spec: "ontic.terminals.codes"
  test "a shell that sent marks before is not done until this command has one", c do
    hub = follow!(c)
    starts(c)
    ends(c, 0)
    {:ok, _run} = Hub.run(c.terminal.id, "make")
    for _ <- 1..3, do: look(hub)
    refute_received {:terminal_ran, _, _}
    starts(c)
    ends(c, 1)
    assert_receive {:terminal_ran, _, %{code: 1}}

    # One with a mistake in it never starts, and its code is not taken for another's.
    {:ok, _run} = Hub.run(c.terminal.id, "if")
    ends(c, 2)
    look(hub)
    look(hub)
    assert_received {:terminal_ran, _, %{code: nil}}
  end

  @tag spec: "ontic.terminals.codes"
  test "an Enter of the owner right before takes no code for ours", c do
    hub = follow!(c)
    Hub.input(hub, {:bytes, "false\r"})
    {:ok, run} = Hub.run(c.terminal.id, "true")
    starts(c)
    ends(c, 1)
    starts(c)
    ends(c, 0)
    look(hub)
    look(hub)
    assert_received {:terminal_ran, _, %{run: ^run, code: nil}}
  end

  @tag spec: "ontic.terminals.codes"
  test "several lines tell the code of the last one", c do
    hub = follow!(c)
    {:ok, _run} = Hub.run(c.terminal.id, "false\ntrue")
    starts(c)
    ends(c, 1)
    starts(c)
    ends(c, 0)
    look(hub)
    refute_received {:terminal_ran, _, _}
    look(hub)
    assert_received {:terminal_ran, _, %{code: 0}}

    {:ok, _run} = Hub.run(c.terminal.id, "false\ntrue")
    starts(c)
    Hub.input(hub, {:bytes, "ls\r"})
    ends(c, 0)
    look(hub)
    look(hub)
    assert_received {:terminal_ran, _, %{code: nil}}
  end

  @tag spec: "ontic.terminals.codes"
  test "a command waits for a shell that comes up, and never for a hidden prompt", c do
    follow!(c)
    Fake.put_facts(c.ref, idle_shell?: false)
    run = Task.async(fn -> Hub.run(c.terminal.id, "make") end)
    assert nil == Task.yield(run, 60)
    assert Fake.inputs(c.ref) == []
    Fake.put_facts(c.ref, idle_shell?: true)
    assert {:ok, _run} = Task.await(run)
    Fake.put_facts(c.ref, canonical?: true, echo?: false)
    assert {:error, "A program runs in the terminal" <> _} = Hub.run(c.terminal.id, "make")
  end

  @tag spec: "ontic.terminals.codes"
  test "the Hub stays for a command that nobody watches", c do
    Phoenix.PubSub.subscribe(Ontic.PubSub, Terminals.topic())
    {:ok, _run} = Hub.run(c.terminal.id, "make")
    hub = Ontic.Terminals.Supervisor.whereis(c.terminal.id)
    send(hub, :idle)
    starts(c)
    ends(c, 0)
    assert_receive {:terminal_ran, _, %{code: 0}}
    down = Process.monitor(hub)
    send(hub, :idle)
    assert_receive {:DOWN, ^down, _, _, :normal}
  end
end
