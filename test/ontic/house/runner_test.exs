defmodule Ontic.House.RunnerTest do
  # How Ontic's own model starts: the exact switches and variables of each kind of run. What the
  # programs do with them only a real one shows (scripts/probes/sealed.py).
  use Ontic.DataCase, async: true

  import ExUnit.CaptureLog

  alias Ontic.House.Runner

  @moduletag :web_platform
  @moduletag spec: "ontic.house.req.lean_runner"

  @codex %{harness: :codex, model: "m-1", profile: "work"}

  @plain ~w(exec --ephemeral --skip-git-repo-check --color never -s read-only) ++
           ["-c", ~s(approval_policy="never"), "-c", "mcp_servers={}"] ++
           ["-c", "check_for_update_on_startup=false", "-m", "m-1"] ++
           ["--output-last-message", "/out", "-"]

  test "Claude starts with no tools, no servers, no settings and no hooks, for a card question too" do
    pick = %{harness: :claude, model: "m-1", profile: "work"}

    argv =
      ~w(--print --output-format json --max-turns 1 --no-session-persistence --model m-1 --tools) ++
        [
          "",
          "--strict-mcp-config",
          "--mcp-config",
          ~s({"mcpServers":{}}),
          "--setting-sources",
          ""
        ] ++
        ["--settings", ~s({"disableAllHooks":true}), "--system-prompt", "Be short."]

    assert Runner.argv(pick, "Be short.", nil) == argv
    assert Runner.argv(Map.put(pick, :restricted, true), "Be short.", nil) == argv
  end

  test "Codex starts with its switches as they are for Ontic's own model" do
    assert Runner.argv(@codex, "", "/out") == @plain
  end

  @tag spec: "ontic.attention.card_asks"
  test "Codex starts with all its tools off for a card question, a judge and the Scribe" do
    assert Runner.argv(Map.put(@codex, :restricted, true), "", "/out") ==
             ["exec", "--no-subagents", "--disable", "view_image", "--disable", "apps"] ++
               ["--disable", "multi_agent", "--disable", "multi_agent_v2"] ++
               ["--disable", "code_mode_host", "--disable", "image_generation"] ++
               ["--disable", "goals", "--disable", "shell_tool", "--disable", "unified_exec"] ++
               ["--disable", "hooks", "--disable", "plugins", "-c", ~s(web_search="disabled")] ++
               tl(@plain)
  end

  describe "the environment" do
    setup do
      Ontic.FakeHarness.setup()
      :ok
    end

    # A program that answers with the variable, as each of the two answers.
    defp program!(harness, script) do
      exe = Path.join(Ontic.TestTmp.dir!("runner"), to_string(harness))

      File.write!(
        exe,
        "#!/bin/sh\ncat > /dev/null\nseen=${CLAUDE_CODE_DISABLE_ATTACHMENTS:-none}\n" <> script
      )

      File.chmod!(exe, 0o755)
      Ontic.TestEnv.put(Ontic.Runtime.Executables, [{harness, exe}])
    end

    test "keeps Claude from opening a file that the prompt names, in every run" do
      program!(:claude, ~S(printf '{"is_error":false,"result":"%s"}' "$seen"))
      pick = %{harness: :claude, model: "m-1", profile: "work"}
      assert {:ok, %{text: "1"}} = Runner.run(pick, "system", "See @/etc/hosts")
    end

    test "says nothing of it to Codex" do
      program!(:codex, """
      while [ $# -gt 0 ]; do [ "$1" = --output-last-message ] && out=$2; shift; done
      printf '%s' "$seen" > "$out"
      """)

      assert {:ok, %{text: "none"}} = Runner.run(@codex, "system", "input")
    end
  end

  describe "a Codex that does not know a switch" do
    setup do
      Ontic.FakeHarness.setup()
      :ok
    end

    # Writes its switches to a file on each start, refuses `unknown` with `says` as Codex does,
    # and answers "ok" without it.
    defp codex!(unknown, says) do
      dir = Ontic.TestTmp.dir!("runner")
      exe = Path.join(dir, "codex")

      File.write!(exe, """
      #!/bin/sh
      cat > /dev/null
      echo "$*" >> #{dir}/starts
      case " $* " in *" #{unknown} "*) printf '%s\\n' "#{says}" >&2; exit 1;; esac
      while [ $# -gt 0 ]; do [ "$1" = --output-last-message ] && out=$2; shift; done
      printf ok > "$out"
      """)

      File.chmod!(exe, 0o755)
      Ontic.TestEnv.put(Ontic.Runtime.Executables, codex: exe)
      fn -> dir |> Path.join("starts") |> File.read!() |> String.split("\n", trim: true) end
    end

    test "runs once more without the newer switches, and one line in the log says so" do
      for {unknown, says} <- [
            {"goals", "Error: Unknown feature flag: goals"},
            {"--no-subagents",
             "error: unexpected argument '--no-subagents' found\n\nFor more information, try '--help'."}
          ] do
        starts = codex!(unknown, says)

        log =
          capture_log(fn ->
            pick = Map.put(@codex, :restricted, true)
            assert {:ok, %{text: "ok"}} = Runner.run(pick, "system", "input")
          end)

        assert [first, second] = starts.()
        assert first =~ "--no-subagents --disable view_image"
        refute second =~ "--no-subagents"
        refute second =~ "view_image"
        assert second =~ "exec --disable shell_tool --disable unified_exec"
        assert log =~ "without the switches for its other tools"
        refute log =~ "For more information"
      end
    end

    test "gives up after the second start, and takes no second one for another error" do
      starts = codex!("shell_tool", "Error: Unknown feature flag: shell_tool")

      capture_log(fn ->
        assert {:error, why} = Runner.run(Map.put(@codex, :restricted, true), "system", "input")
        assert why =~ "shell_tool"
      end)

      assert length(starts.()) == 2

      starts = codex!("exec", "Error: usage limit reached")
      assert {:error, _why} = Runner.run(Map.put(@codex, :restricted, true), "system", "input")
      assert length(starts.()) == 1
    end

    test "is not asked again when the run had none of the newer switches" do
      starts = codex!("exec", "Error: Unknown feature flag: other")
      assert {:error, _why} = Runner.run(@codex, "system", "input")
      assert length(starts.()) == 1
    end
  end
end
