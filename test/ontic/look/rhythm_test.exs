defmodule Ontic.Look.RhythmTest do
  use Ontic.DataCase, async: true

  @moduletag :look

  alias Ontic.Look
  alias Ontic.Look.{Pairs, Rhythm, Seed}

  defp seed, do: Pairs.values(Seed.tokens())
  defp set_value(values, name, value), do: put_in(values, [name, :value], value)

  @tag spec: "ontic.look.req.prose_rhythm"
  test "seed keeps prose rhythm, broken rules warn, and Look.set surfaces rhythm warnings" do
    assert Rhythm.check(seed(), :all) == []

    for {name, value, rule} <- [
          {"gap-para", "8px", :gap_order},
          {"gap-turn-phone", "24px", :turn_ratio},
          {"gap-head", "12px", :heading},
          {"lh-prose", "24px", :leading},
          {"fs-prose", "15px", :prose_size},
          {"measure", "48em", :measure}
        ] do
      warnings = Rhythm.check(set_value(seed(), name, value), [name])
      assert Enum.any?(warnings, &(&1.rule == rule and name in &1.tokens)), "#{name} #{value}"
    end

    assert Rhythm.check(set_value(seed(), "gap-para", "8px"), ["canvas"]) == []

    v1 = Look.version()

    assert {:ok, %{version: version, warnings: warnings}} =
             Look.set(:owner, [%{token: "gap-turn", value: "20px"}], "Tighter turns", v1)

    assert version.n == v1 + 1

    assert warnings |> Enum.filter(&(&1[:check] == "rhythm")) |> Enum.map(& &1.rule) ==
             [:gap_order, :turn_ratio]
  end
end
