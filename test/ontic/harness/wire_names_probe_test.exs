defmodule Ontic.Harness.WireNamesProbeTest do
  # The probes of stage AG, recorded through Ontic's own
  # launch path with scripts/probes/tap.py and replayed here through each
  # harness module: agy lists Ontic's tools by their wire names and calls
  # one, Claude and Codex still do, and an agy helper reads its Claude
  # parent's thread with conversations_read.
  use Ontic.DataCase, async: true

  @moduletag :harness

  import Ontic.ToolsHelpers, only: [put_env: 2]

  alias Ontic.Activity
  alias Ontic.Harness.{ACP, Antigravity, Claude, Codex}
  alias Ontic.Runtime.Launch

  @fixtures Path.expand("../../fixtures", __DIR__)

  defmodule AskGate do
    @moduledoc false
    # No ask/2, so ask mode leaves a request for the owner without opening a hold.
    def answer(_call, _context), do: {:deny, "Not in this test."}
  end

  defp records(name) do
    @fixtures
    |> Path.join(name)
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.map(&Jason.decode!/1)
  end

  defp decode(lines) do
    lines
    |> List.wrap()
    |> Enum.flat_map(&(&1 |> IO.iodata_to_binary() |> String.split("\n", trim: true)))
    |> Enum.map(&Jason.decode!/1)
  end

  defp launch(attrs) do
    struct!(
      %Launch{
        session_id: "0193f1c2-7a4e-7b10-9c3d-5e6f7a8b9c0d",
        harness: :antigravity,
        executable: "/shims/probe",
        argv: [],
        env: [],
        cwd: "/tmp/ontic-work",
        profile: "personal",
        permission: :ask,
        instructions: "",
        mcpd_mounts: []
      },
      attrs
    )
  end

  # "in" lines go to handle_line/2, and the recorded prompt goes in through
  # command/2, as the session core sends it. {events, written, state}.
  defp replay(module, name, state, prompt_method) do
    Enum.reduce(records(name), {[], [], state}, fn
      %{"dir" => "in", "msg" => msg}, {events, written, state} ->
        {e, w, state} = module.handle_line(Jason.encode!(msg), state)
        {events ++ e, written ++ decode(w), state}

      %{"dir" => "out", "msg" => %{"method" => ^prompt_method}}, {events, written, state} ->
        prompt = %{
          message_id: "m-1",
          text: "Call ontology_search for Support triage.",
          context: nil
        }

        {:write, line, state} = module.command({:prompt, prompt}, state)
        {events, written ++ decode(line), state}

      _out, acc ->
        acc
    end)
  end

  defp agy(name, model) do
    {_init, state} =
      ACP.start(Antigravity, launch(harness: :antigravity, model: model),
        harness: :antigravity,
        home: "/tmp/ontic-test/home/.gemini"
      )

    replay(ACP, name, state, "session/prompt")
  end

  defp said(events), do: for({:text_delta, %{text: t}} <- events, into: "", do: t)

  defp ontic_calls(events) do
    started = for {:tool_started, %{name: "mcp__ontic__" <> _} = call} <- events, do: call

    done =
      for {:tool_updated, %{call_id: id, status: status}} <- events, into: %{}, do: {id, status}

    Enum.map(started, &{&1.name, Activity.call(&1.name, %{}).tool, done[&1.call_id]})
  end

  @tag spec: "ontic.harness.acp.req.agy_ontic_tools"
  @tag spec: "ontic.harness.acp.scn.agy_probe_ontic_tools"
  @tag spec: "ontic.harness.acp.scn.agy_helper_reads_parent"
  test "the agy probes: agy calls ontology_search by wire name, and a helper reads its Claude parent's thread" do
    names =
      for %{"dir" => "in", "msg" => %{"params" => %{"update" => %{"name" => n}}}} <-
            records("antigravity/probe_ag_ontic_tools.jsonl"),
          uniq: true,
          do: n

    assert names == ["mcp_ontic_ontology_search"]

    {events, written, _state} = agy("antigravity/probe_ag_ontic_tools.jsonl", "gemini-4-hydrogen")

    assert ontic_calls(events) ==
             [{"mcp__ontic__ontology_search", "ontology.search", :completed}]

    refute Enum.any?(events, &match?({:approval_requested, _}, &1))

    assert [%{"result" => %{"outcome" => %{"outcome" => "selected"}}}] =
             Enum.filter(written, &Map.has_key?(&1, "result"))

    assert said(events) =~ "Found 1 node for Support triage."
    assert Enum.any?(events, &match?({:turn_done, _}, &1))

    [brief] =
      for %{"dir" => "out", "msg" => %{"method" => "session/prompt", "params" => p}} <-
            records("antigravity/probe_ag_helper_reads_parent.jsonl"),
          do: p["prompt"] |> Enum.map_join(&(&1["text"] || ""))

    assert brief =~ "conversations_read reads its thread."

    {events, _written, _state} =
      agy("antigravity/probe_ag_helper_reads_parent.jsonl", "gemini-4-hydrogen-low")

    assert ontic_calls(events) ==
             [{"mcp__ontic__conversations_read", "conversations.read", :completed}]

    assert said(events) =~ "Call ontology_search for Support triage"
  end

  @tag spec: "ontic.harness.claude.req.ontic_tools_wire_names"
  @tag spec: "ontic.harness.claude.scn.probe_ontic_tools"
  @tag spec: "ontic.harness.codex.req.ontic_tools_wire_names"
  @tag spec: "ontic.harness.codex.scenario.probe_ontic_tools"
  test "the Claude and Codex probes: both call ontology_search by wire name and it completes" do
    lines = records("claude/probe_ag_ontic_tools.jsonl")

    [tools] =
      for %{"dir" => "in", "msg" => %{"type" => "system", "subtype" => "init", "tools" => t}} <-
            lines,
          do: Enum.filter(t, &String.starts_with?(&1, "mcp__ontic__"))

    assert "mcp__ontic__ontology_search" in tools
    assert Enum.all?(tools, &(&1 =~ ~r/^[a-zA-Z0-9_-]{1,64}$/))

    {_hello, state} = Claude.handshake(launch(harness: :claude, permission: :run_free))

    {events, _written, _state} =
      Enum.reduce(lines, {[], [], state}, fn
        %{"dir" => "in", "msg" => msg}, {events, written, state} ->
          {e, w, state} = Claude.handle_line(Jason.encode!(msg), state)
          {events ++ e, written ++ w, state}

        _out, acc ->
          acc
      end)

    assert ontic_calls(events) ==
             [{"mcp__ontic__ontology_search", "ontology.search", :completed}]

    put_env(Codex, gate: AskGate)

    {_init, state} =
      Codex.handshake(
        launch(
          harness: :codex,
          model: "gpt-6.2-astra",
          profile: "team",
          profile_home: "/tmp/ontic-test/.codex-team"
        )
      )

    {events, written, _state} =
      replay(Codex, "codex/probes/probe_ag_ontic_tools.jsonl", state, "turn/start")

    assert ontic_calls(events) ==
             [{"mcp__ontic__ontology_search", "ontology.search", :completed}]

    assert Enum.any?(written, &match?(%{"result" => %{"action" => "accept"}}, &1))
  end
end
