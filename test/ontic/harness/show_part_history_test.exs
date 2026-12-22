defmodule Ontic.Harness.ShowPartHistoryTest do
  use ExUnit.Case, async: true

  @moduletag :harness

  alias Ontic.Harness.{Claude, Codex}
  alias OnticWeb.ThreadCost
  alias OnticWeb.ThreadLive.Entries

  @id "chart-probe"
  @tool "thread_show_part"
  @ref_value "p-0123456789abcdef"

  setup do
    # Each native store holds the same call with a result as it arrived over MCP.
    %{
      home: Ontic.TestTmp.dir!("chart-history"),
      input: ThreadCost.chart("bar", ThreadCost.points(2)),
      output: Jason.encode!(%{part_ref: @ref_value, source: nil})
    }
  end

  @tag spec: "ontic.web.threads.req.shown_charts"
  test "Claude's recorded request for a chart reloads with all ten rows", f do
    path = Path.join([f.home, "projects", "charts", @id <> ".jsonl"])
    fixture = Path.expand("../../fixtures/claude/probe_vf_show_part.jsonl", __DIR__)
    File.mkdir_p!(Path.dirname(path))
    File.cp!(fixture, path)

    assert {:ok, messages} = Claude.history(%{"home" => f.home, "id" => @id})

    assert [%{type: :part, input: input}] =
             Enum.filter(Entries.stored(messages), &(&1.type == :part))

    assert {:ok, chart} = Ontic.Parts.validate(input)
    assert length(chart.points) == 10
    assert chart.mark == "bar"
  end

  @tag spec: "ontic.web.threads.req.shown_charts"
  test "Codex's rollout keeps the chart's arguments and result", f do
    path = Path.join([f.home, "sessions", "rollout-2026-12-08-" <> @id <> ".jsonl"])

    item = %{
      type: "McpToolCall",
      id: @id,
      server: "ontic",
      tool: @tool,
      status: "completed",
      arguments: f.input,
      result: %{content: [%{type: "text", text: f.output}]}
    }

    write!(path, [%{type: "event_msg", payload: %{type: "item_completed", item: item}}])
    assert_reloaded(Codex, f)
  end

  defp assert_reloaded(harness, f) do
    assert {:ok, messages} = harness.history(%{"home" => f.home, "id" => @id})
    input = f.input
    output = f.output
    assert [%{call_id: @id, input: ^input, output: ^output}] = Enum.flat_map(messages, & &1.tools)

    assert [%{id: "part-" <> @id, input: ^input, ref: %{id: @ref_value}}] =
             Enum.filter(Entries.stored(messages), &(&1.type == :part))
  end

  defp write!(path, records) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, Enum.map_join(records, "\n", &Jason.encode!/1) <> "\n")
  end
end
