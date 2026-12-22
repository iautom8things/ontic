defmodule Ontic.Look.PresetsTest do
  use Ontic.DataCase, async: true

  @moduletag :look

  alias Ontic.Look
  alias Ontic.Look.{Pairs, Presets, Seed}

  @keys ~w(ontic catppuccin tokyo_night solarized_dark cyber_blue synth_purple phosphor_green)

  defp overlay(preset) do
    for t <- Seed.tokens() do
      case preset.dark[t.name] do
        nil -> t
        dark -> %{t | dark: dark}
      end
    end
  end

  @tag spec: "ontic.look.req.presets"
  test "seven presets keep every contrast floor and share the same non-safe dark token set" do
    assert Presets.keys() == @keys
    tokens = Presets.tokens()
    assert length(tokens) == 45

    for preset <- Presets.all() do
      assert Enum.sort(Map.keys(preset.dark)) == Enum.sort(tokens)

      assert {preset.key, preset |> overlay() |> Pairs.values() |> Pairs.check(:all)} ==
               {preset.key, []}
    end

    assert Presets.active(Seed.tokens()) == "ontic"
  end

  @tag spec: ["ontic.look.req.presets", "ontic.look.req.ledgered_versions"]
  test "applying presets writes ledgered dark-only versions that share browsing history and Undo restores" do
    before = Map.new(Look.tokens(), &{&1.name, {&1.light, &1.dark}})

    assert {:ok, %{version: first, warnings: []}} = Look.apply_preset("tokyo_night", 1)
    assert first.n == 2
    assert first.via == "preset"
    assert Presets.active(Look.tokens()) == "tokyo_night"

    for t <- Look.tokens() do
      {light, _dark} = before[t.name]
      assert t.light == light
    end

    assert {:error, :no_change} = Look.apply_preset("tokyo_night", 2)
    assert {:error, {:stale, 2}} = Look.apply_preset("catppuccin", 1)
    assert {:error, :unknown_preset} = Look.apply_preset("neon", 2)

    assert {:ok, %{version: final}} = Look.apply_preset("catppuccin", first.n)
    assert final.revision == 1
    assert Presets.active(Look.tokens()) == "catppuccin"

    assert {:ok, _} = Look.undo(2, 2)
    assert Presets.active(Look.tokens()) == "ontic"
  end
end
