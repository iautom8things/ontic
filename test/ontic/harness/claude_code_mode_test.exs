defmodule Ontic.Harness.ClaudeCodeModeTest do
  # Claude's Code Mode in Ontic: the launch switch, and the probes recorded
  # through Ontic's own launch path (test/fixtures/claude/probe_cm_*.jsonl),
  # replayed line by line through Ontic.Harness.Claude. No model call.
  use Ontic.RuntimeCase, async: true

  @moduletag :harness

  import Ontic.ToolsHelpers, only: [put_env: 2]

  alias Ontic.Activity
  alias Ontic.Harness.Claude
  alias Ontic.Runtime.{Launch, Profiles}

  @fixtures Path.expand("../../fixtures/claude", __DIR__)
  @code_mode %{
    "CLAUDE_CODE_EXPERIMENTAL_CODE_MODE" => "1",
    "CLAUDE_CODE_ENABLE_TODO_TOOLS" => "1",
    "CLAUDE_CODE_ENABLE_TASKS" => "0"
  }
  @batch "Batch independent tool calls into one REPL script rather than one call per step."

  setup do
    registry = Ontic.TestTmp.dir!("cm-launch")
    path = Path.join([registry, "claude-profiles", "config.json"])
    File.mkdir_p!(Path.dirname(path))
    profiles = %{"profiles" => %{"personal" => %{"config_dir" => "/tmp/reg/claude"}}}
    File.write!(path, Jason.encode!(profiles))
    put_env(Launch, shim_dir: "/opt/shims")
    put_env(Profiles, root: registry)
    :ok
  end

  defp records(name) do
    @fixtures
    |> Path.join(name)
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.map(&Jason.decode!/1)
  end

  defp launch(kind, version \\ %{}) do
    version =
      Map.merge(
        %{
          harness: :claude,
          model: "sonnet",
          profile: "personal",
          permission: :ask,
          instructions: "Answer the brief.",
          tools: [],
          mcpd_mounts: []
        },
        version
      )

    session = %{
      id: Ecto.UUID.generate(),
      kind: kind,
      token: "t",
      worktree: Ontic.TestTmp.dir!("cm-wt")
    }

    {:ok, launch} = Launch.build(version, session, nil)
    launch
  end

  defp settings(argv) do
    Enum.find_value(Enum.chunk_every(argv, 2, 1), fn
      ["--settings", json] -> Jason.decode!(json)
      _ -> nil
    end)
  end

  # Replays a probe through the module with the owner's prompt going in at the
  # recorded user line: the events, in order.
  defp replay(name, state) do
    name
    |> records()
    |> Enum.reduce({[], state}, fn
      %{"dir" => "in", "msg" => msg}, {events, state} ->
        {new, _replies, state} = Claude.handle_line(Jason.encode!(msg), state)
        {events ++ new, state}

      %{"dir" => "out", "msg" => %{"type" => "user"}}, {events, state} ->
        prompt = %{message_id: "m-1", text: "go", context: nil}
        {:write, _line, state} = Claude.command({:prompt, prompt}, state)
        {events, state}

      _record, acc ->
        acc
    end)
    |> elem(0)
  end

  defp state(permission) do
    %Launch{
      session_id: Ecto.UUID.generate(),
      harness: :claude,
      executable: "/shims/claude",
      argv: [],
      env: [],
      cwd: "/tmp/ontic-work",
      profile: "personal",
      profile_home: "/tmp/claude-personal",
      permission: permission,
      mcpd_mounts: []
    }
    |> Claude.handshake()
    |> elem(1)
  end

  describe "the launch" do
    @tag spec: "ontic.harness.claude.req.code_mode"
    @tag spec: "ontic.runtime.session.req.plan_nudge"
    test "chats, workers and helpers carry Code Mode in the one --settings, and the batching line" do
      for kind <- [:chat, :worker, :helper] do
        launch = launch(kind)
        settings = settings(Claude.argv(launch))

        assert settings == %{"env" => @code_mode}
        assert launch.instructions =~ @batch
        refute Enum.any?(launch.env, &match?({"CLAUDE_CODE_EXPERIMENTAL_CODE_MODE", _}, &1))
      end

      off = launch(:helper, %{builtin_tools: false})
      assert settings(Claude.argv(off)) == nil
      refute off.instructions =~ @batch

      put_env(:claude_code_mode, false)
      off = launch(:helper)

      assert settings(Claude.argv(off)) == nil
      refute off.instructions =~ @batch
    end
  end

  describe "a script's calls in the stream" do
    @tag spec: "ontic.harness.claude.req.code_mode_inner_calls"
    test "each call a script ran becomes its own tool events, and the script itself never shows" do
      events = replay("probe_cm_floor.jsonl", state(:run_free))

      started = for {:tool_started, call} <- events, do: call
      updated = for {:tool_updated, call} <- events, do: call

      assert [
               %{name: "Bash", input: %{"command" => "echo allowed-ok"}},
               %{name: "Bash", input: %{"command" => "touch made-by-script.txt"}},
               %{name: "Bash", input: %{"command" => "rm " <> _}}
             ] = started

      ids = Enum.map(started, & &1.call_id)
      assert Enum.all?(ids, &String.starts_with?(&1, "toolu_cc_"))
      refute Enum.any?(started, &(&1.name in ["REPL", "Poll"]))

      assert [
               %{status: :completed, output: "allowed-ok"},
               %{status: :completed},
               %{status: :failed, output: held}
             ] = Enum.filter(updated, &(&1.call_id in ids))

      assert held =~ "HELD"

      # The calls read as a run of their own; the failed delete counts apart.
      calls =
        for {call, done} <- Enum.zip(started, Enum.filter(updated, &(&1.call_id in ids))),
            do: Map.put(Activity.call(call.name, call.input), :status, done.status)

      assert Activity.run_text(calls) == "Ran 2 commands"

      # Read back from the session file, each inner call keeps its output and names its script.
      {_id, pointer} = Ontic.ClaudeTranscript.write!(records("probe_cm_transcript.jsonl"), "cm")
      {:ok, messages} = Ontic.Harness.History.Claude.read(pointer)
      tools = Enum.flat_map(messages, & &1.tools)

      assert [%{name: "REPL", output: returned} = script | inner] = tools
      assert returned =~ "echo: { exitCode: 0, output: 'allowed-ok'"
      refute returned =~ "<repl-output>"
      refute Map.has_key?(script, :script_id)

      assert [
               %{output: "allowed-ok", error: false},
               %{output: "", error: false},
               %{output: "Permission denied for Bash: " <> _, error: true}
             ] = inner

      assert Enum.all?(inner, &(&1.script_id == script.call_id))
    end

    @tag spec: "ontic.harness.claude.req.code_mode_floor"
    test "in ask mode Claude asks for a call inside a script under its own id, as for a direct call" do
      events = replay("probe_cm_floor.jsonl", state(:ask))

      [touch] =
        for {:tool_started, %{input: %{"command" => "touch" <> _}} = call} <- events, do: call

      assert [%{call_id: call_id, tool: "Bash"}] =
               for({:approval_requested, ask} <- events, do: ask)

      assert call_id == touch.call_id
    end
  end
end
