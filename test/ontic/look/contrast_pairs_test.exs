defmodule Ontic.Look.ContrastPairsTest do
  # The look floors (ontic.look.req.pair_floors): every color pair the look
  # declares keeps its floor in the seed, day and night, and the registry
  # measures the colors app.css actually draws.
  use ExUnit.Case, async: true

  @moduletag :look

  alias Ontic.Look.{Pairs, Seed}

  @css "assets/css/app.css"

  @tag spec: [
         "ontic.look.req.pair_floors",
         "ontic.git_diff.look",
         "ontic.web.shell.req.current_state"
       ]
  test "every declared pair keeps its floor in the seed, day and night" do
    failing = Seed.tokens() |> Pairs.values() |> Pairs.check(:all) |> Enum.map(& &1.message)
    assert failing == []
  end

  @tag spec: "ontic.look.req.pair_floors"
  test "every color token is paired or decoration, and app.css derives every registered color" do
    colors = for t <- Seed.tokens(), t.type == :color, do: t.name
    paired = Pairs.all() |> Enum.flat_map(&Pairs.tokens/1) |> MapSet.new()

    assert Enum.reject(colors, &(&1 in paired or Map.has_key?(Pairs.decoration(), &1))) == []
    assert Enum.reject(paired, &Seed.get/1) == []
    assert Enum.reject(Map.keys(Pairs.decoration()), &Seed.get/1) == []

    css = File.read!(@css)

    for {name, {expr, _draws}} <- Pairs.derived() do
      assert css =~ "--color-#{name}: #{expr};"
    end
  end

  @tag spec: "ontic.look.req.pair_floors"
  test "a pair under its floor names itself, the theme, what it measured and the floor" do
    values =
      Seed.tokens()
      |> Pairs.values()
      |> Map.put("edge", %{light: "#E0E0E0", dark: "#827D77", value: nil})
      |> Map.put("raised", %{light: "#FFFFFF", dark: "rgba(40, 37, 34, .8)", value: nil})
      |> Map.put("harness-codex", %{
        light: "oklch(0.47 0.082 212)",
        dark: "oklch(0.9 0.075 180)",
        value: nil
      })

    warnings = Pairs.check(values, ["edge", "raised", "harness-codex"])
    by_pair = Map.new(warnings, &{{&1.pair, &1.theme}, &1})

    assert %{check: "contrast", ratio: ratio, floor: 3.0, message: edge} =
             by_pair[{"edge on canvas", "day"}]

    assert_in_delta ratio, 1.3, 0.05
    assert edge =~ ~r/^edge on canvas reads 1\.\d\d:1 by day, under the 3:1 floor\.$/

    assert %{check: "opaque", alpha: 0.8, message: opaque} = by_pair[{"raised", "night"}]
    assert opaque =~ "raised is see-through at night (alpha 0.80)"

    assert %{check: "hue_gap", distance: +0.0, floor: 0.06} =
             by_pair[{"agent-2 and harness-codex", "day"}]

    refute Map.has_key?(by_pair, {"edge on canvas", "night"})
  end

  @tag spec: "ontic.look.req.edge_and_harness_tokens"
  test "edge and the four harness colors are look tokens that app.css reads as they are" do
    css = File.read!(@css)

    for name <- ~w(edge harness-claude harness-codex harness-antigravity harness-grok) do
      assert %{type: :color, light: light, dark: dark} = Seed.get(name)
      assert light && dark
      assert css =~ "--color-#{name}: var(--o-#{name});"
    end

    refute css =~ "--harness-mix"
  end

  @tag spec: "ontic.look.req.pair_floors"
  test "signal inks on shelf and over washes on raised are registered at the 4.5:1 text floor" do
    all = Pairs.all()

    for {fg, wash} <- [
          {"live-ink", "live-wash"},
          {"turn-ink", "turn-wash"},
          {"stuck-ink", "stuck-wash"}
        ] do
      assert %{kind: :text, fg: fg, bg: "shelf", floor: 4.5} in all
      assert %{kind: :text, fg: fg, bg: {:over, wash, "raised"}, floor: 4.5} in all
    end
  end
end
