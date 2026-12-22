defmodule Ontic.Agents.BlueprintsTest do
  use ExUnit.Case, async: true

  @moduletag :agents

  alias Ontic.Agents.Blueprints
  alias Ontic.Autonomy
  alias Ontic.Schedules.Cadence
  alias OnticWeb.AgentComponents

  @tag spec: "ontic.agents.blueprint_autonomy_loops"
  test "exposes the five starter blueprints with valid tools, autonomy and suggested loop crons" do
    blueprints = Blueprints.all()

    assert Enum.map(blueprints, & &1.key) == [
             "project_pm",
             "slack_jira_monitor",
             "pr_watchdog",
             "research_analyst",
             "worker_template"
           ]

    for bp <- blueprints do
      assert Blueprints.get(bp.key) == bp
      assert Blueprints.label(bp.key) == bp.label
      assert bp.kind in [:chat, :worker_template]
      assert bp.permission in [:run_free, :ask]
      assert is_binary(bp.instructions) and String.trim(bp.instructions) != ""

      for tool <- bp.tools do
        assert AgentComponents.known_tool?(tool),
               "blueprint #{bp.key} references unknown tool #{inspect(tool)}"
      end

      assert {:ok, _normalized} = Autonomy.validate(bp.autonomy)

      for loop <- bp.suggested_loops do
        assert :ok == Cadence.check(loop.cron),
               "blueprint #{bp.key} loop #{loop.name} has invalid cron #{inspect(loop.cron)}"
      end
    end

    assert Blueprints.get("missing") == nil
    assert Blueprints.get(nil) == nil
    assert Blueprints.label("missing") == nil
    assert Blueprints.suggested_loops("missing") == []
  end

  @tag spec: "ontic.agents.blueprint_autonomy_loops"
  test "apply_to_draft prefills role fields while keeping owner identity, host and harness policy" do
    draft = %{
      name: "Release PM",
      project_id: "proj-1",
      kind: :chat,
      instructions: "",
      tools: ["ontology.*"],
      skills: ["custom"],
      mcpd_mounts: [],
      builtin_tools: true,
      harness: :codex,
      model: "gpt-5.4",
      profile: "work",
      permission: :ask,
      autonomy: %{},
      blueprint_role: nil,
      default_instance: "annex"
    }

    applied =
      Blueprints.apply_to_draft(draft, "project_pm",
        permission_allowed?: fn perm -> perm == :ask end
      )

    assert applied.blueprint_role == "project_pm"
    assert applied.name == "Release PM"
    assert applied.project_id == "proj-1"
    assert applied.harness == :codex
    assert applied.model == "gpt-5.4"
    assert applied.profile == "work"
    assert applied.default_instance == "annex"
    # Codex only allows :ask, so permission_allowed? keeps :ask instead of forcing :run_free.
    assert applied.permission == :ask
    assert "watches.*" in applied.tools
    assert "pr.*" in applied.tools
    assert "routines.*" in applied.tools
    assert applied.instructions =~ "Coordinate work for this project"

    monitor = Blueprints.apply_to_draft(draft, "slack_jira_monitor")
    assert monitor.blueprint_role == "slack_jira_monitor"
    assert monitor.mcpd_mounts == ["slack", "jira"]
    assert monitor.autonomy["slack_react_mark"] == true
    assert monitor.autonomy["slack_reply"] == false

    worker = Blueprints.apply_to_draft(draft, "worker_template")
    assert worker.kind == :worker_template
    assert worker.permission == :run_free

    assert Blueprints.apply_to_draft(draft, "unknown") == draft
  end

  @tag spec: "ontic.agents.blueprint_autonomy_loops"
  test "every blueprint icon class is referenced literally under lib/ontic_web for Tailwind v4 scanning" do
    web_sources =
      Path.wildcard("lib/ontic_web/**/*.{ex,heex}")
      |> Enum.map_join("\n", &File.read!/1)

    for bp <- Blueprints.all() do
      assert String.contains?(web_sources, bp.icon),
             "blueprint #{bp.key} icon #{inspect(bp.icon)} must appear literally in lib/ontic_web/ so Tailwind v4 emits its CSS"
    end
  end
end
