defmodule Ontic.House.RunnerTest do
  # How Ontic's own model starts: the exact switches and variables of each kind of run. What the
  # programs do with them only a real one shows (scripts/probes/sealed.py).
  use Ontic.DataCase, async: true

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
    assert Runner.argv(Map.put(pick, :sealed, true), "Be short.", nil) == argv
  end

  test "Codex starts as before for Ontic's own model, and for a judge and the Scribe" do
    assert Runner.argv(@codex, "", "/out") == @plain

    assert Runner.argv(Map.put(@codex, :restricted, true), "", "/out") ==
             ["exec", "--disable", "shell_tool", "--disable", "unified_exec"] ++
               ["--disable", "hooks", "--disable", "plugins", "-c", ~s(web_search="disabled")] ++
               tl(@plain)
  end

  @tag spec: "ontic.attention.card_asks"
  test "Codex answers a card question with all switches of its tools off" do
    assert Runner.argv(Map.put(@codex, :sealed, true), "", "/out") ==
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
end
