defmodule Ontic.Harness.PlanToolTest do
  # Which launches turn a program's plan tool on, and which ask the agent to use it.
  use Ontic.DataCase, async: true

  import ExUnit.CaptureLog

  alias Ontic.Harness.{Claude, Codex, PlanTool}
  alias Ontic.Runtime.{Launch, Records}
  alias Ontic.ToolsHelpers

  @moduletag :harness
  @moduletag spec: "ontic.runtime.session.req.plan_nudge"

  @nudge "For tasks of 3 or more steps, show the owner a short step list first"

  setup do
    ToolsHelpers.seed!()
    :ok
  end

  defp version(harness, attrs \\ %{}) do
    Map.merge(
      %{harness: harness, model: "opus", instructions: "Go.", tools: [], mcpd_mounts: []},
      attrs
    )
  end

  defp text(version, kind, plan?),
    do: version |> Launch.layers(kind, nil, plan?) |> Enum.map_join(& &1.text)

  defp ran(harness, minutes, attrs) do
    %{
      harness: harness,
      model: "opus",
      status: :ended,
      inserted_at: DateTime.add(~U[2026-12-30 09:00:00.000000Z], minutes, :minute)
    }
    |> Map.merge(Map.new(attrs))
    |> then(&ToolsHelpers.session!(Ontic.Agents.get("triage-pm"), &1))
  end

  test "chats, workers and helpers are asked for a list only when the tool is known" do
    for harness <- [:claude, :codex, :grok], kind <- [:chat, :worker, :helper] do
      assert text(version(harness), kind, true) =~ @nudge
      refute text(version(harness), kind, false) =~ @nudge
    end

    for kind <- [:eval, :side_chat, :extractor],
        do: refute(text(version(:claude), kind, true) =~ @nudge)
  end

  test "Claude counts as having it until the newest session of the model lists none" do
    opus = version(:claude)
    assert PlanTool.known?(opus)
    ran(:claude, 1, plan_tool: false)
    refute PlanTool.known?(opus)
    assert PlanTool.known?(%{opus | model: "sonnet"})
    ran(:claude, 2, plan_tool: nil)
    refute PlanTool.known?(opus)
    ran(:claude, 3, plan_tool: true)
    assert PlanTool.known?(opus)
  end

  test "Codex and Grok need a version the tool was tried on, and Antigravity is never asked" do
    for {harness, old, tried} <- [{:codex, "0.174.0", "0.180.0"}, {:grok, "1.0.90", "1.0.122"}] do
      refute PlanTool.known?(version(harness))
      ran(harness, 1, binary_version: tried)
      assert PlanTool.known?(version(harness))
      ran(harness, 2, binary_version: old)
      refute PlanTool.known?(version(harness))
      ran(harness, 3, binary_version: "nightly")
      refute PlanTool.known?(version(harness))
    end

    refute PlanTool.known?(version(:antigravity))
  end

  test "Codex gets the setting for a new and a resumed thread, and never as a flag" do
    {_init, state} = Codex.handshake(started(:codex))
    on = %{"tools.update_plan.enabled" => true}
    assert %{"config" => ^on} = Codex.thread_params(state)
    assert %{"config" => ^on, "threadId" => "t"} = Codex.thread_params(%{state | resume_id: "t"})
    refute Enum.any?(Codex.argv(started(:codex)), &(&1 =~ "update_plan"))
  end

  test "a Claude session keeps whether the tool it asked for was listed" do
    session = ran(:claude, 1, plan_tool: nil)

    listed = fn tools, plan? ->
      {_init, state} = Claude.handshake(%{started(:claude) | plan_tool?: plan?})

      init =
        Jason.encode!(%{
          type: "system",
          subtype: "init",
          session_id: Ecto.UUID.generate(),
          model: "opus",
          claude_code_version: "2.1.358",
          tools: tools
        })

      {[{:session_started, info} | _], _replies, _state} = Claude.handle_line(init, state)
      Records.apply!(session, {:pointer, info})
      Repo.reload!(session).plan_tool
    end

    assert listed.(["Bash"], false) == nil
    assert listed.([], true) == nil
    assert listed.(["Bash", "TodoWrite"], true) == true

    assert capture_log(fn -> assert listed.(["Bash"], true) == false end) =~
             "no TodoWrite on opus"
  end

  defp started(harness) do
    %Launch{
      session_id: Ecto.UUID.generate(),
      harness: harness,
      executable: "/shims/#{harness}",
      argv: [],
      env: [],
      cwd: "/tmp/ontic-work",
      profile: "personal",
      profile_home: "/tmp/#{harness}-personal",
      permission: :ask,
      mcpd_mounts: []
    }
  end
end
