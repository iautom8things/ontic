defmodule Ontic.Runtime.LivePermissionTest do
  # The owner's permission pick on a live session, on the fake harness: Run
  # free takes an ask-me session gate-answered with no restart, and the gate
  # answers the asks still waiting; Ask me drops a run-free session as the
  # floor does.
  use Ontic.RuntimeCase, async: true

  @moduletag :runtime

  alias Ontic.{FakeHarness, Holds, Pending, Repo, Runtime}
  alias Ontic.Harness.Claude
  alias Ontic.Holds.Hold
  alias Ontic.Runtime.{Asks, Gate, Launch}
  alias Ontic.Runtime.Gate.Rows
  alias Ontic.Runtime.Session, as: SessionProcess
  alias Ontic.Sessions.Session

  @outside_rm "rm -rf /Users/example/dev/home/other"

  @tag spec: "ontic.runtime.floor.gate_hot_path"
  test "a late gate update cannot reopen a closed session" do
    id = Ecto.UUID.generate()
    :ok = Rows.open(id, %{pid: self(), mode: :ask})

    :ok =
      Rows.update(id, fn row ->
        :ok = Rows.close(id)
        %{row | mode: :gate_answered}
      end)

    refute Rows.get(id)
  end

  # An ask-me session whose turn waits on req-1 for `command`, the ask
  # hold opened as a harness opens it, through Gate.ask/2.
  defp waiting!(command) do
    %{agent: agent} = env_pm!()
    id = start!(agent)
    await_event(id, {:session_started, _})

    hold = ask!(id, command, "req-1")
    say!(id, "m-1", "!approval Bash\n!reply done")
    await_event(id, {:approval_requested, %{request_id: "req-1"}})
    {id, hold}
  end

  defp ask!(id, command, request_id) do
    call = %{
      tool: "Bash",
      input: %{"command" => command},
      tool_use_id: "call-a1",
      request_id: request_id
    }

    {:ask, hold} = Gate.ask(call, %{session_id: id, cwd: Repo.get!(Session, id).cwd})
    hold
  end

  @tag spec: "ontic.runtime.floor.live_permission"
  test "Run free answers an ask whose request id is a number" do
    %{agent: agent} = env_pm!()
    id = start!(agent)
    await_event(id, {:session_started, _})
    hold = ask!(id, "mix test", 42)
    Rows.update(id, &%{&1 | mode: :gate_answered})

    assert Asks.gate_answer(id, [42]) == [{42, :allow, nil}]
    assert Repo.reload!(hold).status == :approved
  end

  @tag spec: "ontic.runtime.floor.live_permission"
  test "Run free takes an ask session gate-answered with no restart, and the gate allows its safe ask",
       %{log: log} do
    {id, hold} = waiting!("mix test")
    {pid, _ref} = monitor!(id)

    assert {:ok, :gate_answered} = SessionProcess.set_permission(id, :run_free)

    %{event: {:notice, %{text: text}}} = await_event(id, {:notice, _})

    assert text ==
             "Switched to Run free. Tools run without asking you. Slack and Jira posts still come to you as drafts."

    assert_receive {:session, ^id, {:mode, :gate_answered}}
    await_event(id, {:approval_resolved, %{request_id: "req-1", decision: :allow, by: :gate}})
    await_event(id, {:turn_done, _})

    assert Runtime.whereis(id) == pid
    assert [%{"value" => "gate_answered"}] = FakeHarness.entries(log, "permission_mode")
    assert [%{"value" => "allow"}] = FakeHarness.entries(log, "approval")
    assert Repo.get!(Session, id).mode == :gate_answered

    assert %Hold{status: :approved, result: "Allowed when you switched to Run free."} =
             Repo.reload!(hold)

    assert Pending.open_for(:hold, "hold_id", hold.id) == []
  end

  @tag spec: "ontic.runtime.floor.live_permission"
  @tag spec: "ontic.runtime.session.req.session_records"
  test "Ask me drops a run-free session as the floor does, and Run free after it is gate-answered",
       %{seeded: s, log: log} do
    assert Ontic.Agents.current_version(s.pm).permission == :run_free
    id = start!(s.pm)
    await_event(id, {:session_started, _})
    {pid, _ref} = monitor!(id)

    assert {:ok, :ask} = SessionProcess.set_permission(id, :ask)
    %{event: {:notice, %{text: text}}} = await_event(id, {:notice, _})

    assert text ==
             "Switched to Ask me. Tool calls now wait for you to allow them, apart from Ontic's own and ones you allowed for this session."

    assert_receive {:session, ^id, {:mode, :ask}}
    assert eventually(fn -> FakeHarness.entries(log, "permission_mode") != [] end)
    assert [%{"value" => "ask"}] = FakeHarness.entries(log, "permission_mode")
    assert Repo.get!(Session, id).mode == :ask

    # Never back to an unchecked bypass: the gate answers from here on.
    assert {:ok, :gate_answered} = SessionProcess.set_permission(id, :run_free)
    assert Repo.get!(Session, id).mode == :gate_answered
    assert Runtime.whereis(id) == pid
    assert SessionProcess.set_permission(Ecto.UUID.generate(), :ask) == {:error, :not_live}
  end

  @tag spec: "ontic.runtime.floor.live_permission"
  @tag spec: "ontic.runtime.floor.one_time_allowance"
  @tag spec: "ontic.harness.claude.req.can_use_tool"
  test "Claude gate-answered after the switch answers a call the callback checked from that check: an approved rm runs once, and a held one opens no second hold" do
    %{agent: agent} = env_pm!()
    id = start!(agent)
    await_event(id, {:session_started, _})
    row = Rows.get(id)
    rm = %{tool: "Bash", input: %{"command" => @outside_rm}, cwd: row.cwd}
    state = claude_gate_answered!(id, row.cwd)

    # The callback held the rm, the owner approved it, and the retry passed the
    # callback on that allowance before Claude asked about it.
    assert {:hold, _} = Gate.check(row, Map.put(rm, :tool_use_id, "toolu_1"))
    [held] = tool_holds()
    {:ok, _} = Holds.approve(:owner, held)
    assert {:allow, nil} = Gate.check(row, Map.put(rm, :tool_use_id, "toolu_2"))

    assert {"allow", state} = can_use_tool(state, "req-2", "toolu_2", @outside_rm)
    assert [%Hold{status: :approved, used_at: %DateTime{}}] = tool_holds()

    # With the allowance spent, the callback's check of the next rm opens a
    # hold. Claude asking anyway reads the recorded hold, and no second hold
    # opens.
    assert {:hold, _} = Gate.check(row, Map.put(rm, :tool_use_id, "toolu_3"))
    assert {"deny", _state} = can_use_tool(state, "req-3", "toolu_3", @outside_rm)
    assert [%Hold{status: :approved}, %Hold{status: :pending}] = tool_holds()
  end

  @tag spec: "ontic.runtime.floor.harness_reach"
  @tag spec: "ontic.runtime.floor.scenario.one_call_checked_twice"
  @tag spec: "ontic.harness.claude.req.gate_callback"
  test "a Claude call the gate gets from the callback and from a host's hook opens one hold and spends one allowance" do
    %{agent: agent} = env_pm!()
    id = start!(agent)
    await_event(id, {:session_started, _})
    row = Rows.get(id)
    state = claude_state!(id, row.cwd)
    posted = &%{"tool" => "Bash", "command" => @outside_rm, "cwd" => row.cwd, "tool_use_id" => &1}

    assert {:deny, held} = callback(state, "toolu_1", @outside_rm, row.cwd)
    [hold] = tool_holds()
    assert held == Holds.held_text(hold)
    assert {:hold, "This call is already held." <> _} = Gate.check(row, posted.("toolu_1"))
    assert [%Hold{status: :pending}] = tool_holds()

    {:ok, _} = Holds.approve(:owner, hold)

    # Claude runs its hooks side by side, so the two checks can race.
    checks =
      for check <- [
            fn -> callback(state, "toolu_2", @outside_rm, row.cwd) end,
            fn -> row |> Gate.check(posted.("toolu_2")) |> elem(0) end
          ],
          do: Task.async(check)

    assert Task.await_many(checks) == [:allow, :allow]
    assert [%Hold{status: :approved, used_at: %DateTime{}}] = tool_holds()

    # The next rm is a new call, so it is held again.
    assert {:deny, _held} = callback(state, "toolu_3", @outside_rm, row.cwd)
    assert [%Hold{status: :approved}, %Hold{status: :pending}] = tool_holds()
  end

  # What Ontic answers Claude's PreToolUse callback for a Bash command.
  defp callback(state, tool_use_id, command, cwd) do
    request =
      Jason.encode!(%{
        "type" => "control_request",
        "request_id" => "hook-" <> tool_use_id,
        "request" => %{
          "subtype" => "hook_callback",
          "callback_id" => "ontic_gate",
          "tool_use_id" => tool_use_id,
          "input" => %{
            "tool_name" => "Bash",
            "tool_input" => %{"command" => command},
            "tool_use_id" => tool_use_id,
            "cwd" => cwd
          }
        }
      })

    {[], [reply], _state} = Claude.handle_line(request, state)

    case reply |> IO.iodata_to_binary() |> Jason.decode!() |> get_in(["response", "response"]) do
      answer when answer == %{} -> :allow
      %{"hookSpecificOutput" => output} -> {:deny, output["permissionDecisionReason"]}
    end
  end

  defp tool_holds, do: Repo.all(from h in Hold, where: h.kind == :tool, order_by: h.n)

  # A Claude harness state for live session `session_id` that started ask-me
  # and went gate-answered, as the owner's Run free takes it.
  defp claude_gate_answered!(session_id, cwd) do
    {:write, _line, state} =
      Claude.command({:permission_mode, :gate_answered}, claude_state!(session_id, cwd))

    state
  end

  defp claude_state!(session_id, cwd) do
    %Launch{
      session_id: session_id,
      harness: :claude,
      executable: "/shims/claude",
      argv: [],
      env: [],
      cwd: cwd,
      profile: "work",
      profile_home: "/tmp/claude-work",
      permission: :ask,
      mcpd_mounts: []
    }
    |> Claude.handshake()
    |> elem(1)
  end

  # Claude's can_use_tool for a Bash command; the behavior Ontic answered.
  defp can_use_tool(state, request_id, tool_use_id, command) do
    request =
      Jason.encode!(%{
        "type" => "control_request",
        "request_id" => request_id,
        "request" => %{
          "subtype" => "can_use_tool",
          "tool_name" => "Bash",
          "input" => %{"command" => command},
          "tool_use_id" => tool_use_id
        }
      })

    {[], [reply], state} = Claude.handle_line(request, state)

    %{"response" => %{"request_id" => ^request_id, "response" => %{"behavior" => behavior}}} =
      reply |> IO.iodata_to_binary() |> Jason.decode!()

    {behavior, state}
  end
end
