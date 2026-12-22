defmodule Ontic.Look.ContrastTest do
  use ExUnit.Case, async: true

  @moduletag :look

  alias Ontic.Look.{Contrast, Seed}

  doctest Contrast

  @surfaces ~w(canvas raised shelf)

  defp close?({rgb, alpha}, {want, want_alpha}, within \\ 0.002) do
    Enum.zip_with(rgb, want, &(abs(&1 - &2) < within)) |> Enum.all?() and
      abs(alpha - want_alpha) < within
  end

  @tag spec: "ontic.web.shell.req.switch_contrast"
  test "parses color forms, rejects var cycles, and holds seed switches to >= 3:1 on all surfaces" do
    assert Contrast.parse("#FFF") == {[1.0, 1.0, 1.0], 1.0}
    assert Contrast.parse("rgba(255, 0, 0, .5)") == {[1.0, 0.0, 0.0], 0.5}
    assert Contrast.parse("oklch(1 0 0)") |> close?({[1.0, 1.0, 1.0], 1.0})
    assert Contrast.parse("transparent") == {[0.0, 0.0, 0.0], 0.0}

    vars = %{"ink" => "#000000", "paper" => "#FFFFFF", "mix-track" => "6%"}
    track = "color-mix(in srgb, var(--o-ink) var(--o-mix-track), transparent)"
    assert Contrast.parse(track, vars) |> close?({[0.0, 0.0, 0.0], 0.06})
    assert Contrast.ratio("#000", "#FFF") == 21.0
    assert_in_delta Contrast.ratio(track, "#FFF", vars), 1.14, 0.01

    cycle = %{"a" => "var(--o-b)", "b" => "var(--o-a)"}
    assert Contrast.parse("var(--o-a)", cycle) == nil
    assert Contrast.parse("blue") == nil
    assert_raise ArgumentError, ~r/not a color/, fn -> Contrast.ratio("blue", "#FFF") end

    failing =
      for theme <- [:light, :dark],
          surface <- @surfaces,
          {part, fg, bg} <- [
            {"on track", "switch-on", surface},
            {"off outline and knob", "switch-edge", surface},
            {"knob on the on track", "knob", "switch-on"}
          ],
          ratio = Contrast.ratio(value(fg, theme), value(bg, theme)),
          ratio < 3.0,
          do: {theme, part, surface, Float.round(ratio, 2)}

    assert failing == []
  end

  defp value(name, theme), do: Map.fetch!(Seed.get(name), theme)
end
