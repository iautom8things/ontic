defmodule Ontic.Terminals.PolicyTest do
  # What an agent may do in a terminal (ontic.terminals.policy), and the gate it meets there.
  use Ontic.RuntimeCase, async: true

  alias Ontic.Holds
  alias Ontic.Runtime.Gate
  alias Ontic.Runtime.Gate.Rows
  alias Ontic.Terminals.{Policy, Terminal}

  @moduletag :runtime

  @idle %{
    alive?: true,
    cwd: "/tmp",
    foreground: "zsh",
    idle_shell?: true,
    canonical?: false,
    echo?: false,
    exit_code: nil,
    size: {80, 24},
    size_owner: :ontic
  }
  @acts [:read, :run, {:send, [:enter]}]

  defp decide(act, access, opts \\ []) do
    terminal = %Terminal{access: access, tainted_after_auth: opts[:tainted] == true}
    facts = Map.merge(@idle, Map.new(opts[:facts] || []))
    Policy.decide(act, terminal, facts, opts[:run_free?] == true)
  end

  defp worker!(s, permission) do
    worktree = Ontic.TestTmp.dir!("wt-policy")

    start!(s.worker,
      kind: :worker,
      ticket_ref: "bw-p",
      worktree: worktree,
      permission: permission
    )
  end

  defp denied?(verdict), do: match?({:deny, _}, verdict)

  @tag spec: "ontic.terminals.policy"
  test "the walls stand in Ask first and in Run free alike" do
    hidden = [
      [canonical?: true, echo?: false],
      [canonical?: :unknown, echo?: :unknown],
      [foreground: "sudo"],
      [foreground: "pinentry-curses"]
    ]

    for run_free? <- [true, false], act <- @acts do
      # A terminal of the owner's own says no more than one that is not there.
      assert {:deny, "There is no such terminal."} = decide(act, :private, run_free?: run_free?)

      for facts <- hidden,
          access <- [:read, :type],
          do: assert(denied?(decide(act, access, facts: facts, run_free?: run_free?)))

      tainted = decide(act, :type, tainted: true, run_free?: run_free?)
      if act == :read, do: assert(tainted == :allow), else: assert(denied?(tainted))
    end
  end

  @tag spec: "ontic.terminals.policy"
  test "what a program under sudo prints can be read while the echo is on, and nothing is typed" do
    for run_free? <- [true, false] do
      sudo = &[facts: [foreground: "sudo", idle_shell?: false, echo?: &1], run_free?: run_free?]
      assert decide(:read, :type, sudo.(true)) == :allow
      assert denied?(decide({:send, [:y, :enter]}, :type, sudo.(true)))
      assert denied?(decide(:run, :type, sudo.(true)))
      for echo <- [false, :unknown], do: assert(denied?(decide(:read, :type, sudo.(echo))))
    end
  end

  @tag spec: "ontic.terminals.policy"
  test "a shared terminal takes proposals, and one of the agent's own takes commands at its prompt" do
    assert decide(:read, :read) == :allow
    assert decide(:run, :read) == :propose
    assert denied?(decide({:send, [:ctrl_c]}, :read))

    assert decide(:run, :type) == :allow

    for idle? <- [false, :unknown],
        do: assert(denied?(decide(:run, :type, facts: [idle_shell?: idle?])))

    assert decide({:send, [:ctrl_c]}, :type, facts: [idle_shell?: false]) == :allow
    assert denied?(decide(:read, :type, facts: [alive?: false]))
  end

  @tag spec: "ontic.terminals.policy"
  test "Ask first types nothing at a prompt but ctrl_c, and a program still gets its keys" do
    for idle? <- [true, :unknown],
        key <- [:up, :down, :left, :right, :y, :n, :space, :tab, :enter, :esc, :ctrl_d, :ctrl_z] do
      assert denied?(decide({:send, [key]}, :type, facts: [idle_shell?: idle?])), "#{key}"
      assert denied?(decide({:send, [:ctrl_c, key]}, :type, facts: [idle_shell?: idle?]))
      assert decide({:send, [key]}, :type, facts: [idle_shell?: idle?], run_free?: true) == :allow
    end

    assert decide({:send, [:ctrl_c]}, :type) == :allow

    for keys <- [[:up, :tab, :space, :enter], [:y, :enter], [:enter, :ctrl_d], [:ctrl_c, :ctrl_c]],
        do: assert(decide({:send, keys}, :type, facts: [idle_shell?: false]) == :allow)
  end

  @tag spec: "ontic.terminals.policy"
  test "Ask first sends no key that waits for the shell behind a program" do
    # The first key can bring back the prompt, and the others would land there.
    for stop <- [:ctrl_c, :ctrl_d, :ctrl_z],
        do: assert(denied?(decide({:send, [stop, :n, :tab]}, :type, facts: [idle_shell?: false])))

    # What reads whole lines, or nothing at all, leaves the rest to the shell.
    lines = [idle_shell?: false, canonical?: true, echo?: true]
    assert denied?(decide({:send, [:n, :tab]}, :type, facts: lines))
    assert decide({:send, [:y, :enter]}, :type, facts: lines) == :allow
    assert decide({:send, [:ctrl_c]}, :type, facts: lines) == :allow
  end

  @tag spec: "ontic.terminals.policy_gate"
  test "text that the shell would read otherwise than the gate is not literal" do
    for command <- [
          "!!",
          "ls !rm",
          "^ls^rm",
          "ls\n^a^b",
          "ls\e[A",
          "l\ts",
          "ls\r",
          "pwd #; touch RAN",
          "#a",
          "a;#b"
        ],
        do: refute(Policy.literal?(command), command)

    for command <- [
          "ls -la",
          "a\nb",
          "[ a != b ]",
          "! grep x y",
          "echo hi!",
          "git log HEAD^",
          "echo a#b '#c'"
        ],
        do: assert(Policy.literal?(command), command)
  end

  @tag spec: "ontic.terminals.policy_gate"
  test "Ask first asks for what is no plain read, and one approval runs one command in one place",
       %{seeded: s} do
    row = Rows.get(start!(s.pm, permission: :ask))
    a = Ecto.UUID.generate()

    assert Gate.terminal(row, a, "ls -la", "/tmp") == {:allow, nil}
    assert {:hold, _} = Gate.terminal(row, a, "ls !rm", "/tmp")
    assert {:hold, _} = Gate.terminal(row, a, "pwd #; touch RAN", "/tmp")
    assert {:hold, text} = Gate.terminal(row, a, "mix test", "/tmp")
    [_, ref] = Regex.run(~r/hold (h-\d+)\./, text)
    hold = Holds.get(ref)
    assert %{class: nil, tool: "terminal.run", target: "mix test"} = hold
    assert Holds.label(hold) == "a command in a terminal"
    {:ok, _} = Holds.approve(:owner, hold)

    other = Rows.get(worker!(s, :ask))
    assert other.session_id != row.session_id

    for {row, terminal, command, cwd} <- [
          {row, Ecto.UUID.generate(), "mix test", "/tmp"},
          {row, a, "mix test --trace", "/tmp"},
          {row, a, "mix test", "/"},
          {other, a, "mix test", "/tmp"}
        ],
        do: assert({:hold, _} = Gate.terminal(row, terminal, command, cwd))

    # The approval is not for the same words outside the terminal either.
    assert {:allow, nil} = Gate.terminal(row, a, "mix test", "/tmp")
    assert {:hold, _} = Gate.terminal(row, a, "mix test", "/tmp")
  end

  @tag spec: "ontic.terminals.policy_gate"
  test "the floor reads the folder the shell stands in, and Run free asks nothing", %{seeded: s} do
    ask = Rows.get(start!(s.pm, permission: :ask))
    terminal = Ecto.UUID.generate()
    assert {:hold, text} = Gate.terminal(ask, terminal, "rm -rf build", "/Users/example/other")
    [_, ref] = Regex.run(~r/hold (h-\d+)\./, text)
    assert Holds.get(ref).class == :delete

    free = Rows.get(worker!(s, :run_free))
    assert free.session_id != ask.session_id

    for command <- ["rm -rf build", "ls !rm", "mix test"],
        do:
          assert(Gate.terminal(free, terminal, command, "/Users/example/other") == {:allow, nil})
  end
end
