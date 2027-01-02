defmodule Ontic.Host.TerminalCodesHostTest do
  # The hook for exit codes in the real bash and zsh of this host, on a tmux of this run alone.
  use Ontic.RuntimeCase, async: false

  alias Ontic.Terminals
  alias Ontic.Terminals.Backend.Tmux
  alias Ontic.Terminals.Hub

  @moduletag :host
  @moduletag timeout: 120_000
  unless Tmux.available?(), do: @moduletag(skip: "no tmux 3.2 or newer")

  @runs [
    {"true", 0},
    {"(exit 42)", 42},
    {"cat /none-such", 1},
    {"false\ntrue", 0},
    {"true\nfalse", 1},
    {"sh -c 'kill -INT $$'", 130},
    {"env | grep -c '__ontic_\\|^PROMPT_COMMAND\\|^PS0'", 1}
  ]

  for shell <- ~w(bash zsh), path = System.find_executable(shell) do
    @tag spec: "ontic.terminals.codes"
    test "#{shell} tells the code of each command and shows nothing of it", %{seeded: s} do
      # Read before the shell starts, so zsh does not ask how to set itself up.
      home = Ontic.TestTmp.dir!("home")
      File.write!(Path.join(home, ".zshrc"), "precmd() { : }\n")
      File.write!(Path.join(home, ".bash_profile"), "PROMPT_COMMAND=\"$PROMPT_COMMAND; :\"\n")
      before = %{"SHELL" => System.get_env("SHELL")}
      System.put_env("SHELL", unquote(path))

      on_exit(fn ->
        Tmux.Server.run(["kill-server"])
        System.put_env(before)
      end)

      # The home of the terminals alone.
      :ok = Tmux.Server.start()
      {:ok, _} = Tmux.Server.run(["set-environment", "-g", "HOME", home])
      Ontic.TestEnv.put(Terminals, backends: [{"tmux", Tmux}])
      {:ok, thread} = Ontic.Threads.create(s.triage, %{title: "Codes"}, by: :owner)

      {:ok, %{id: id} = terminal} =
        Terminals.create("thread:" <> thread.id, :work, %{origin: :human, cwd: "/tmp"})

      Phoenix.PubSub.subscribe(Ontic.PubSub, Terminals.topic())

      for {command, code} <- @runs do
        {:ok, run} = Hub.run(id, command)
        assert_receive {:terminal_ran, _, %{run: ^run} = told}, 10_000
        assert {command, told.code} == {command, code}
      end

      {:ok, run} = Hub.run(id, "sleep 1")
      assert_receive {:terminal_ran, _, %{run: ^run, code: 0, ms: ms}}, 10_000
      assert ms in 900..1_900

      {:ok, text} = Tmux.read_text(terminal.backend_ref, lines: 200)
      refute text =~ "133;"
      assert text =~ ~r/^0$/m
      :ok = Terminals.close(terminal)
    end
  end
end
