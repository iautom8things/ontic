defmodule Ontic.Runtime.Gate.DesktopTest do
  # The pointer to the desktop driver (ontic.runtime.floor.desktop_pointer).
  use ExUnit.Case, async: true

  @moduletag :runtime

  alias Ontic.{Desktop, TestEnv}
  alias Ontic.Harness.Antigravity.Hook
  alias Ontic.Runtime.Gate
  alias Ontic.Runtime.Gate.Rows

  @driver "/opt/demo/cua-driver"

  setup do
    TestEnv.mark_async()
    TestEnv.put(Desktop, driver: @driver)
    id = Ecto.UUID.generate()

    row =
      [cwd: "/tmp", mode: :run_free]
      |> Gate.context()
      |> Map.put(:harness, :claude)

    Rows.open(id, row)
    on_exit(fn -> Rows.close(id) end)
    %{id: id}
  end

  defp check(id, command, call \\ nil),
    do: Gate.check(Rows.get(id), %{"tool" => "Bash", "command" => command, "tool_use_id" => call})

  @tag spec: "ontic.runtime.floor.desktop_pointer"
  test "each raw program is stopped once with the driver's path, then it runs", %{id: id} do
    why = Desktop.pointer(@driver)
    assert why =~ "`#{@driver}`"

    assert {:deny, ^why} = check(id, "cd /tmp && /usr/sbin/screencapture -x a.png", "t-1")
    # A second check of that very call hears the same, another call goes through.
    assert {:deny, ^why} = check(id, "screencapture -x a.png", "t-1")
    assert {:allow, nil} = check(id, "screencapture -x a.png", "t-2")

    assert {:deny, ^why} = check(id, "bash -c 'cliclick c:1,2'")
    assert {:allow, nil} = check(id, "cliclick c:1,2")

    script = "osascript <<'EOF'\ntell application \"System Events\" to keystroke \"a\"\nEOF"
    assert {:deny, ^why} = check(id, script)
    assert {:allow, nil} = check(id, script)
  end

  @tag spec: "ontic.runtime.floor.desktop_pointer"
  test "a raw program beside arithmetic is stopped once too", %{id: id} do
    why = Desktop.pointer(@driver)

    for command <- [
          "((1)); screencapture -x a.png",
          "bash -c '((1)) && cliclick c:1,2'",
          "((1)) && osascript -e 'tell application \"System Events\" to keystroke \"a\"'"
        ] do
      assert {:deny, ^why} = check(id, command)
      assert {:allow, nil} = check(id, command)
    end

    assert {:allow, nil} = check(id, "((1)); echo cliclick")
  end

  @tag spec: "ontic.runtime.floor.desktop_pointer"
  test "other commands run, and so does everything without the driver or with nobody to tell", %{
    id: id
  } do
    for command <- [
          "rg screencapture lib",
          "echo cliclick",
          ~s(osascript -e 'display notification "done"'),
          "#{@driver} call list_apps"
        ],
        do: assert({:allow, nil} = check(id, command), command)

    call = %{tool: "Bash", input: %{"command" => "screencapture a.png"}, tool_use_id: "t-1"}
    assert :allow = Gate.answer(call, %{session_id: id, cwd: "/tmp", mute?: true})

    TestEnv.put(Desktop, driver: nil)
    assert {:allow, nil} = check(id, "screencapture a.png")

    # A check that breaks lets the call through.
    TestEnv.put(Desktop, :broken)
    assert {:allow, nil} = check(id, "screencapture a.png")

    TestEnv.put(Desktop, driver: @driver)
    assert {:deny, _why} = Gate.answer(call, %{session_id: id, cwd: "/tmp"})
  end

  @tag spec: "ontic.runtime.floor.desktop_pointer"
  test "in Ask me the agent reads the pointer before the owner is asked", %{id: id} do
    Rows.update(id, &Map.put(&1, :mode, :ask))
    call = %{tool: "Bash", input: %{"command" => "screencapture a.png"}, tool_use_id: "t-1"}
    assert {:deny, why} = Gate.ask(call, %{session_id: id, cwd: "/tmp"})
    assert Desktop.pointer?(why)
  end

  @tag spec: "ontic.runtime.floor.desktop_pointer"
  test "Antigravity's hook asks Ontic about a raw command alone, and a command runs when Ontic is away",
       %{
         id: id
       } do
    hooks = fn ->
      [%{"PreToolUse" => hooks}] =
        id |> Hook.new() |> Map.get(:contents) |> Jason.decode!() |> Map.values()

      hooks
    end

    assert [_mcp, %{"matcher" => "run_command", "hooks" => [%{"command" => script}]}] = hooks.()

    # A curl that shows what it was given stands in for the real one.
    bin = Ontic.TestTmp.dir!("desktop-hook")
    curl = Path.join(bin, "curl")
    File.write!(curl, "#!/bin/sh\necho \"$*\"; /bin/cat\n")
    File.chmod!(curl, 0o755)

    run = fn input, path ->
      file = Path.join(bin, "input")
      File.write!(file, input)
      env = [{"PATH", path}, {"ONTIC_GATE_URL", "http://demo/gate"}, {"ONTIC_SESSION", "s-1"}]
      System.cmd("/bin/sh", ["-c", "(#{script}) < #{file}"], env: env)
    end

    assert {said, 0} = run.("{screencapture}", "#{bin}:/bin:/usr/bin")
    assert said =~ "http://demo/gate/desktop?session=s-1" and said =~ "{screencapture}"
    assert {"", 0} = run.("{mix test}", "#{bin}:/bin:/usr/bin")

    # With Ontic away the hook says nothing, and agy runs the command.
    File.write!(curl, "#!/bin/sh\nexit 7\n")
    assert {"", 0} = run.("{screencapture}", "#{bin}:/bin:/usr/bin")

    TestEnv.put(Desktop, driver: nil)
    assert [_mcp] = hooks.()
  end
end
