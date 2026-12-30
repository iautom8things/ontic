defmodule Ontic.Helpers.LaunchTest do
  # What a launch carries for the Ontic way (ontic.helpers, ontic.tools):
  # effort per harness, the hidden skills, Claude's alwaysLoad and the house
  # routing lines, each beside the recorded probe that proved the harness
  # takes it (test/fixtures/{claude,codex/probes,antigravity}/probe_ow_*).
  use ExUnit.Case, async: true

  @moduletag :runtime

  import Ontic.ToolsHelpers, only: [put_env: 2]

  alias Ontic.Agents.HouseLines
  alias Ontic.Harness.{Antigravity, Claude, Codex, Grok, Models}
  alias Ontic.Runtime.{Launch, Profiles}

  @fixtures Path.expand("../../fixtures", __DIR__)

  setup do
    Ontic.TestEnv.mark_async()
    registry = Ontic.TestTmp.dir!("ow-launch")

    for harness <- ~w(claude codex grok) do
      path = Path.join([registry, "#{harness}-profiles", "config.json"])
      File.mkdir_p!(Path.dirname(path))

      File.write!(
        path,
        Jason.encode!(%{"profiles" => %{"personal" => %{"config_dir" => "/tmp/reg/#{harness}"}}})
      )
    end

    put_env(Launch, shim_dir: "/opt/shims", grok: "/opt/grok/bin/grok")
    put_env(Profiles, root: registry)
    :ok
  end

  defp build(harness, model, effort, opts \\ []) do
    version = %{
      harness: harness,
      model: model,
      profile: "personal",
      permission: :run_free,
      instructions: Keyword.get(opts, :instructions, "Answer the brief."),
      tools: Keyword.get(opts, :tools, []),
      mcpd_mounts: []
    }

    session = %{
      id: Ecto.UUID.generate(),
      kind: :helper,
      token: "t",
      effort: effort,
      resume_id: opts[:resume_id]
    }

    {:ok, launch} = Launch.build(version, session, nil)
    launch
  end

  defp pairs(argv), do: Enum.chunk_every(argv, 2, 1)

  defp after_flag(argv, flag),
    do:
      Enum.find_value(pairs(argv), fn
        [^flag, v] -> v
        _ -> nil
      end)

  defp records(path) do
    path
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.map(&Jason.decode!/1)
  end

  defp msgs(path, dir), do: for(%{"dir" => ^dir, "msg" => m} <- records(path), do: m)

  describe "Claude" do
    @tag spec: "ontic.harness.claude.req.effort_hidden_always_load"
    @tag spec: "ontic.runtime.session.req.effort_everywhere"
    test "a launch passes --effort, omits skillOverrides, and loads Ontic's tools up front" do
      launch = build(:claude, "opus", "xhigh")
      argv = Claude.argv(launch)

      assert ["--effort", "xhigh"] in pairs(argv)

      assert Jason.decode!(after_flag(argv, "--settings")) == %{
               "env" => %{
                 "CLAUDE_CODE_EXPERIMENTAL_CODE_MODE" => "1",
                 "CLAUDE_CODE_ENABLE_TODO_TOOLS" => "1",
                 "CLAUDE_CODE_ENABLE_TASKS" => "0"
               }
             }

      ontic = Jason.decode!(launch.mcp_config.contents)["mcpServers"]["ontic"]
      assert ontic["alwaysLoad"] == true

      refute "--effort" in Claude.argv(build(:claude, "opus", nil))
    end
  end

  describe "Codex" do
    @tag spec: "ontic.harness.codex.req.effort_and_hidden_skills"
    test "a launch passes model_reasoning_effort and does not suppress skills" do
      argv = Codex.argv(build(:codex, "gpt-6.2-astra", "xhigh"))
      assert ["-c", ~s(model_reasoning_effort="xhigh")] in pairs(argv)

      for effort <- ~w(ultra persistent) do
        assert ["-c", ~s(model_reasoning_effort="#{effort}")] in pairs(
                 Codex.argv(build(:codex, "gpt-6.3-astra", effort))
               )
      end

      refute Enum.any?(argv, &String.starts_with?(&1, "skills.config="))
    end
  end

  describe "Antigravity and Grok" do
    @tag spec: "ontic.harness.acp.req.agy_effort_suffix"
    test "an agy helper at xhigh sends model gemini-4-neon and thought_level xhigh" do
      launch = build(:antigravity, "gemini-4-neon", "xhigh")
      assert launch.model == "gemini-4-neon-xhigh"

      new =
        Enum.find_value(
          msgs(Path.join(@fixtures, "antigravity/probe_ow_skills_hide.jsonl"), "in"),
          fn
            %{"result" => %{"configOptions" => _} = result} -> result
            _ -> nil
          end
        )

      options = Enum.map(new["configOptions"], &Map.put(&1, "currentValue", nil))

      assert Antigravity.configure(%{"configOptions" => options}, %{model: launch.model}) ==
               [{"model", "gemini-4-neon"}, {"thought_level", "xhigh"}]

      assert build(:grok, "grok-4.7", "low").model == "grok-4.7-low"
      assert Grok.configure(%{}, %{model: "grok-4.7-low"}) == [{"model", "grok-4.7-low"}]
    end
  end

  describe "the house lines" do
    @tag spec: "ontic.tools.house_lines"
    test "each routing sentence shows only for its granted family, and no shell line" do
      both = HouseLines.text(["helpers.*", "workers.*"])
      assert both =~ "call `helpers_ask`"
      assert both =~ "Code work on a bw ticket goes to `workers_start`."
      refute both =~ "If you need another agent and have no tool for it, say so."

      workers = HouseLines.text(["workers.start"])
      refute workers =~ "helpers_ask`."
      assert workers =~ "workers_start"

      none = HouseLines.text(["ontology.*"])
      assert none =~ "If you need another agent and have no tool for it, say so."

      for text <- [both, workers, none], do: refute(text =~ "from a shell")
    end

    @tag spec: "ontic.tools.wire_names"
    test "the instructions name Ontic's tools as the agent sees them, and leave other dotted words" do
      launch =
        build(:antigravity, "gemini-4-neon", nil,
          tools: ["helpers.*", "workers.*", "conversations.read"],
          instructions: "Read past threads with conversations.read. Notes live in notes.md."
        )

      assert launch.instructions =~ "Read past threads with conversations_read."
      assert launch.instructions =~ "Notes live in notes.md."
      assert launch.instructions =~ "call `helpers_ask`"
      assert launch.instructions =~ "call `helpers_council` with 2 or more members"
      assert launch.instructions =~ "goes to `workers_start`"

      refute launch.instructions =~
               ~r/\b(conversations\.read|helpers\.ask|helpers\.council|workers\.start)\b/
    end
  end

  describe "models" do
    @tag spec: "ontic.helpers.ask_starts_helper"
    test "one list feeds the Runs on picker and helpers.ask, gemini-4-neon included" do
      assert "gemini-4-neon" in Models.models(:antigravity)
      assert OnticWeb.AgentLive.Grid.models(:antigravity) == Models.models(:antigravity)

      tools = Map.new(Ontic.Tools.Helpers.tools(), &{&1.name, &1})
      ask = Map.fetch!(tools, "helpers.ask")
      council = Map.fetch!(tools, "helpers.council")
      assert Map.fetch!(tools, "helpers.settle").input_schema["required"] == ["session_id"]

      for tool <- [ask, council] do
        assert tool.description =~ "Fallback models"
        assert tool.description =~ "Codex gpt-6.3-astra, gpt-6.2-sol"
        assert tool.description =~ "Effort levels vary by model"
      end

      member = council.input_schema["properties"]["members"]["items"]

      for schema <- [ask.input_schema, member] do
        description = schema["properties"]["model"]["description"]
        assert description =~ "profile's first visible model"
        assert description =~ "first fallback model"
      end

      assert ask.description =~ "Antigravity gemini-4-neon"
      assert ask.description =~ "Spin up, launch or start another agent"
      assert council.name == "helpers.council"
      assert council.description =~ "Antigravity gemini-4-neon"

      assert Models.check(:claude, nil, "max") == {:ok, "opus", "max"}
      assert {:error, _} = Models.check(:antigravity, nil, "max")
    end
  end
end
