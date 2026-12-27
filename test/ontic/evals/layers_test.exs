defmodule Ontic.Evals.LayersTest do
  use Ontic.DataCase, async: true

  @moduletag :evals

  alias Ontic.Agents.{HouseLines, Version, WritingRule}
  alias Ontic.Evals.Layers
  alias Ontic.Runtime.Launch

  @heading "How to start another agent in Ontic:"

  defp version(harness, text, attrs \\ %{}) do
    struct!(
      %Version{
        harness: harness,
        profile: "work",
        model: "m",
        instructions: text,
        tools: ["helpers.ask", "bw.list"],
        mcpd_mounts: []
      },
      attrs
    )
  end

  defp names(layers), do: Enum.map(layers, & &1.name)
  defp joined(layers), do: Enum.map_join(layers, & &1.text)

  # Today's joining, written out, so a change to the cut can never change the text.
  defp whole(version, kind) do
    grants = Ontic.Tools.held(version, kind)

    text =
      if kind in [:chat, :thread, :side_chat],
        do: WritingRule.append(version.instructions),
        else: version.instructions || ""

    HouseLines.append(text, grants,
      code_mode?: version.harness == :claude and Launch.code_mode?(),
      harness: if(kind not in [:eval, :extractor], do: version.harness),
      exoterm?: false,
      memory?: kind not in [:eval, :side_chat, :extractor],
      runs_workers?: false,
      autonomy: Ontic.Autonomy.effective(nil, version)
    )
  end

  @tag spec: "ontic.evals.layers_kept_apart"
  test "the layers joined are the text each program gets, whatever the agent's text holds" do
    rule = WritingRule.text()

    texts = [
      nil,
      "",
      "  ",
      "Be brief.\n\n",
      "Use bw.list first.",
      "Top " <> rule <> " end",
      "Top\n\n" <> @heading <> "\n- an old line\n\nAfter bw.list.",
      "Use bw.list" <> @heading <> "\n- an old line",
      rule <> "\n\n" <> @heading <> "\n- an old line\n\n" <> rule
    ]

    for harness <- [:claude, :codex, :antigravity, :grok],
        kind <- [:chat, :worker, :helper, :eval, :side_chat, :extractor],
        text <- texts do
      version = version(harness, text)
      layers = Launch.layers(version, kind, nil)

      assert joined(layers) == whole(version, kind)
      assert :house_lines in names(layers)
    end
  end

  @tag spec: "ontic.evals.layers_kept_apart"
  test "each layer holds its own part, and a refreshed text keeps what stands after the lines" do
    assert [agent, rule, house] = Launch.layers(version(:claude, "Be brief."), :chat, nil)
    assert {agent.name, agent.text} == {:agent, "Be brief.\n\n"}
    assert {rule.name, rule.text} == {:writing_rule, WritingRule.text() <> "\n\n"}
    assert house.name == :house_lines
    assert String.starts_with?(house.text, @heading)

    assert [:agent, :house_lines] = names(Launch.layers(version(:codex, "Go."), :worker, nil))
    assert [:writing_rule, :house_lines] = names(Launch.layers(version(:grok, nil), :chat, nil))

    old = "Top\n\n" <> @heading <> "\n- an old line\n\nAfter."
    assert [top, _house, rest] = Launch.layers(version(:codex, old), :worker, nil)
    assert {top.name, top.text} == {:agent, "Top\n\n"}
    assert {rest.name, rest.text} == {:agent, "\n\nAfter."}
  end

  @tag spec: "ontic.evals.layers_compared"
  test "a changed text differs in the agent's layer alone" do
    before = version(:claude, "Be brief.")
    a = Layers.side(before, context: "<ontic-context>one</ontic-context>")

    b =
      Layers.side(%{before | instructions: "Be brief, please."},
        context: "<ontic-context>one</ontic-context>"
      )

    assert names(a) == [:agent, :house_lines, :tools, :context]
    assert ^a = Layers.side(before, context: "<ontic-context>one</ontic-context>")
    assert Enum.all?(Layers.diff(a, a), &(&1.change == :same))

    assert [%{name: :agent, change: :changed, bytes: {11, 19}} | rest] = Layers.diff(a, b)
    assert Enum.all?(rest, &(&1.change == :same))

    bare = Layers.side(before)
    assert %{change: :removed} = Enum.find(Layers.diff(a, bare), &(&1.name == :context))
    assert %{change: :added} = Enum.find(Layers.diff(bare, a), &(&1.name == :context))
  end

  @tag spec: "ontic.evals.layers_compared"
  test "the tools are those a session of that kind may call" do
    version = version(:codex, "Go.", %{tools: ["bw.list", "outbox.draft"]})
    tools = fn layers -> Enum.find(layers, &(&1.name == :tools)).text end

    eval = Layers.side(version)
    worker = Layers.side(version, kind: :worker)

    assert tools.(eval) =~ "bw_list"
    refute tools.(eval) =~ "outbox_draft"
    assert tools.(worker) =~ "outbox_draft"
    assert tools.(worker) =~ "helpers_ask"
  end

  test "an estimate of tokens rounds up" do
    assert Enum.map([0, 1, 4, 5], &Layers.tokens/1) == [0, 1, 1, 2]
  end
end
