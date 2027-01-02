defmodule Ontic.Host.TerminalToolsHostTest do
  # An agent's terminal tools with a real tmux, where the host has one. The server is named
  # after this run's state folder, so it is never the owner's nor another Ontic's.
  use Ontic.RuntimeCase, async: false

  alias Ontic.Repo
  alias Ontic.Sessions.Session
  alias Ontic.Terminals.Backend.Tmux
  alias Ontic.Terminals.Terminal
  alias Ontic.Tools.Context
  alias Ontic.Tools.Terminal, as: Tool

  @moduletag :host
  unless Tmux.available?(), do: @moduletag(skip: "no tmux 3.2 or newer")

  @tag spec: "ontic.terminals.tools"
  test "a command runs to its end, a prompt closes the terminal, and ctrl_c opens it", %{
    seeded: s
  } do
    Ontic.TestEnv.put(Ontic.Terminals, backends: [{"tmux", Tmux}])
    {:ok, thread} = Ontic.Threads.create(s.triage, %{title: "Terminals"}, by: :owner)
    id = start!(s.pm, thread_id: thread.id, permission: :run_free)
    ctx = Context.for_session(Repo.get!(Session, id))

    {:ok, backend_terminal} =
      Ontic.Terminals.create("thread:" <> thread.id, :work, %{
        origin: :agent,
        cwd: "/tmp",
        launch: {:command, ["/bin/bash", "--norc", "--noprofile"]}
      })

    %Terminal{id: terminal} = backend_terminal
    on_exit(fn -> Tmux.Server.run(["kill-server"]) end)
    run = &Tool.call("terminal.run", %{"terminal" => terminal, "command" => &1}, ctx)

    idle? = fn ->
      match?({:ok, %{idle_shell?: true}}, Tmux.facts(backend_terminal.backend_ref))
    end

    assert eventually(idle?)

    # What stood at the prompt is gone.
    {:ok, hub} = Ontic.Terminals.Hub.join(terminal)
    assert :ok = Ontic.Terminals.Hub.agent(terminal, {:send, [:y, :n]}, true)

    assert {:ok, %{finished: true, untrusted_terminal_output: text}} =
             run.("cd /usr && echo sum-$((40+2))")

    assert text =~ "\nsum-42\n"
    refute text =~ "yncd"
    assert {:ok, %{cwd: "/usr"}} = Tmux.facts(backend_terminal.backend_ref)

    assert {:ok, %{finished: true, untrusted_terminal_output: text}} =
             run.("echo a;\nsleep 1; echo b-$((1+1))")

    assert text =~ "b-2\n"

    assert {:ok, %{finished: false, message: "The command may ask for a password" <> _}} =
             run.("sh -c 'stty -echo; read x; stty echo'")

    # As the owner does: they type once they see that a prompt waits.
    assert_receive {:terminal, {:state, %{hidden_input: true}}}, 5_000
    read = fn -> Tool.call("terminal.read", %{"terminal" => terminal}, ctx) end
    assert {:error, "The terminal waits for a password" <> _} = read.()

    assert {:error, _} =
             Tool.call("terminal.send", %{"terminal" => terminal, "keys" => ["ctrl_c"]}, ctx)

    Ontic.Terminals.Hub.input(hub, {:bytes, "\x03"})
    assert eventually(idle?)
    assert {:ok, _} = read.()
    assert {:error, _} = run.("echo no")
    assert eventually(fn -> Repo.get!(Terminal, terminal).tainted_after_auth end)
    assert {:ok, %{closed: true}} = Tool.call("terminal.close", %{"terminal" => terminal}, ctx)
  end

  @tag spec: "ontic.terminals.proposals"
  test "the exit code of a command that the owner ran for the agent comes back", %{seeded: s} do
    bash = System.find_executable("bash")
    before = System.get_env("SHELL")
    System.put_env("SHELL", bash)

    on_exit(fn ->
      Tmux.Server.run(["kill-server"])
      if before, do: System.put_env("SHELL", before), else: System.delete_env("SHELL")
    end)

    Ontic.TestEnv.put(Ontic.Terminals, backends: [{"tmux", Tmux}])
    {:ok, thread} = Ontic.Threads.create(s.triage, %{title: "Terminals"}, by: :owner)
    ctx = Context.for_session(Repo.get!(Session, start!(s.pm, thread_id: thread.id)))

    {:ok, terminal} =
      Ontic.Terminals.create("thread:" <> thread.id, :work, %{origin: :human, cwd: "/tmp"})

    Ontic.Terminals.share(terminal, :read)
    args = %{"terminal" => terminal.id, "command" => "sleep 1; (exit 3)"}

    assert eventually(fn ->
             match?({:ok, %{idle_shell?: true}}, Tmux.facts(terminal.backend_ref))
           end)

    {:ok, hub} = Ontic.Terminals.Hub.join(terminal.id)
    assert {:ok, %{proposed: _}} = Tool.call("terminal.run", args, ctx)
    assert_receive {:terminal, {:staged, %{id: id}}}, 5_000
    read = fn -> elem(Tool.call("terminal.read", args, ctx), 1).proposed end
    assert %{state: "waits" <> _} = read.()
    Ontic.Terminals.Hub.answer(hub, id, :run)
    assert eventually(fn -> match?(%{exit_code: 3}, read.()) end)

    # What wakes the agent is on its way too.
    assert [%{args: %{"run" => ^id, "code" => 3}}] =
             Repo.all(from j in Oban.Job, where: j.worker == "Ontic.Jobs.ProposalEnded")

    :ok = Ontic.Terminals.close(terminal)
  end
end
