defmodule Ontic.Look.Pairs do
  @moduledoc """
  Every color pair the look declares, each with its floor, and the check
  that reads them. `Ontic.Look` runs `check/2` on every write (set, Undo
  and Restore) and returns what it finds as warnings; a warning never stops
  a change (the owner's friction ruling, 2026-12-04). The seed keeps every
  floor in both themes (test/ontic/look/contrast_pairs_test.exs).

  Four kinds of pair:

    * `:text`, 4.5:1. Ink, ink-2 and graphite on every surface; the signal
      inks on canvas, shelf, raised and their washes over canvas and raised;
      text on the orange and bubble
      fills; ink on a reference's fill; a diff's lines and signs on its
      washes; a terminal's six colors on shelf; canvas on ink and on a graded
      segment's fill; the harness colors
      and domain tints; the colors app.css derives; the safe set.
    * `:non_text`, 3:1 (WCAG 1.4.11). `edge` on every surface; the switch;
      the focus ring; line icons and marks; kind glyph tints; running and
      stuck dots, which with turn-ink draw the presence rings; the current
      tab's pill; a graded segment's right or wrong fill on its track. The
      current and selected bars and the lit segment are ink on a surface,
      held at 4.5:1 by the text pairs.
    * `:opaque`, alpha 1. The fills of what floats over the page (menus,
      sheets, panels, toasts), so nothing reads through them.
    * `:hue_gap`, an OKLab distance. Agent hues 0.08 apart; agent hues,
      harness colors and kind tints 0.06 from each other; the two domain
      tints 0.06 apart; the four space tints 0.06 from each other and the
      domain tints; a diff's inks 0.06 from the live and stuck inks.

  A side of a pair is a token name, `{:css, name}` for a color app.css
  derives as `--color-<name>` (`derived/0` holds each expression),
  `{:mix, label, css}` for a declared mix app.css does not name, or
  `{:over, top, base}` for a translucent top composited over its base.
  The math is `Ontic.Look.Contrast`'s. A ratio reads with two decimals and
  a distance with three, both rounded down, so a pair just under its floor
  never reads as at it.

  Color tokens with no pair are decoration, listed with the reason in
  `decoration/0`. A new color token joins a pair or that list.
  """
  alias Ontic.Look.Contrast

  @type side ::
          String.t()
          | {:css, String.t()}
          | {:mix, String.t(), String.t()}
          | {:over, side(), side()}
  @type pair ::
          %{kind: :text | :non_text, fg: side(), bg: side(), floor: float()}
          | %{kind: :opaque, fill: String.t(), floor: float()}
          | %{kind: :hue_gap, a: String.t(), b: String.t(), floor: float()}
  @type warning :: map()

  @text 4.5
  @non_text 3.0
  @agent_gap 0.08
  @hue_gap 0.06

  @surfaces ~w(canvas shelf raised tray well)
  @kinds ~w(kind-person kind-decision kind-ticket kind-artifact kind-source kind-note)
  @agents for n <- 1..8, do: "agent-#{n}"
  @chart_series ~w(chart-series-1 chart-series-2 chart-series-3 chart-series-4)
  @skyline ~w(skyline-1 skyline-2 skyline-3 skyline-4)
  @harnesses ~w(harness-claude harness-codex harness-antigravity harness-grok)
  @domains ~w(domain-work domain-personal)
  @spaces ~w(space-1 space-2 space-3 space-4)

  # The colors app.css derives from tokens (`--color-<name>` in @theme),
  # each with what it draws. The pair test holds app.css to these.
  @derived %{
    "turn-press" =>
      {"color-mix(in srgb, var(--o-turn) var(--o-mix-press), var(--o-ink))",
       "a hovered orange button"},
    "ink-press" =>
      {"color-mix(in srgb, var(--o-ink) var(--o-mix-press), var(--o-canvas))",
       "a hovered ink button"},
    "glass" =>
      {"color-mix(in srgb, var(--o-canvas) var(--o-mix-glass), transparent)", "the sticky bars"},
    "person" =>
      {"color-mix(in srgb, var(--o-kind-person) var(--o-mix-person-fill), var(--o-canvas))",
       "a person's initials circle"},
    "control-on" => {"color-mix(in srgb, var(--o-ink) 20%, transparent)", "a pressed button"}
  }

  @pairs List.flatten([
           # Text, 4.5:1.
           for(fg <- ~w(ink ink-2 graphite), bg <- @surfaces, do: {:text, fg, bg}),
           for(
             fg <- ~w(turn-ink live-ink stuck-ink),
             bg <- ~w(canvas shelf raised),
             do: {:text, fg, bg}
           ),
           for(
             {fg, wash} <- [
               {"turn-ink", "turn-wash"},
               {"live-ink", "live-wash"},
               {"stuck-ink", "stuck-wash"}
             ],
             bg <- ~w(canvas raised),
             do: {:text, fg, {:over, wash, bg}}
           ),
           {:text, "ink", {:over, "turn-flash", "canvas"}},
           # A file or an id an agent names in its reply.
           {:text, "ink", {:over, "ref-fill", "canvas"}},
           {:text, "on-turn", "turn"},
           {:text, "on-bubble", "bubble"},
           for(
             fg <- ~w(syn-keyword syn-string syn-number syn-comment syn-type syn-func),
             do: {:text, fg, "well"}
           ),
           # What a program prints in color, on a terminal's ground.
           for(
             fg <- ~w(term-red term-green term-yellow term-blue term-magenta term-cyan),
             do: {:text, fg, "shelf"}
           ),
           # A diff's lines on their washes, with their line numbers and signs,
           # and the added and removed counts in the drawer's file rows.
           for(
             {wash, ink} <- [{"diff-add", "diff-add-ink"}, {"diff-del", "diff-del-ink"}],
             fg <- ["ink", "graphite", ink],
             do: {:text, fg, {:over, wash, "canvas"}}
           ),
           for(fg <- ~w(diff-add-ink diff-del-ink), bg <- ~w(canvas raised), do: {:text, fg, bg}),
           for(fg <- @harnesses, bg <- ~w(canvas shelf raised well), do: {:text, fg, bg}),
           for(fg <- @domains, bg <- ~w(canvas shelf raised well), do: {:text, fg, bg}),
           # A space's monogram in the focus strip and its tag.
           for(fg <- @spaces, bg <- ~w(canvas shelf raised well), do: {:text, fg, bg}),
           {:text, "ink", {:css, "person"}},
           {:text, "on-turn", {:css, "turn-press"}},
           {:text, "canvas", {:css, "ink-press"}},
           # A quiet button's outline sits under 3:1, so its words carry it: ink-2
           # at rest, in the surface pairs above, and ink on hover and pressed, on
           # every surface (docs/design/STYLE.md, Color).
           for(
             fill <- ["hover", {:css, "control-on"}],
             bg <- @surfaces,
             do: {:text, "ink", {:over, fill, bg}}
           ),
           {:text, "ink-2", {:over, {:css, "glass"}, "canvas"}},
           {:text, "safe-canvas", "safe-ink"},
           {:text, "safe-canvas", {:over, "safe-wash", "safe-ink"}},
           {:text, "safe-canvas", {:over, "safe-wash-hover", "safe-ink"}},
           {:text, "safe-on-turn", "safe-turn"},
           # Canvas on an ink fill: the lit segment, the current tab's pill, a
           # primary button, a lit icon button and an open toggle with its dot.
           {:text, "canvas", "ink"},
           {:text, "canvas", "focus"},
           # Canvas on a graded segment lit right or wrong (Controls.segmented/1).
           {:text, "canvas", "live-ink"},
           {:text, "canvas", "stuck-ink"},
           # Non-text, 3:1.
           {:non_text, "annotate", "canvas"},
           # An agent's loop and its few words, on their canvas halo.
           {:text, "ink-agent", "canvas"},
           {:text, "ink-agent", "raised"},
           for(bg <- @surfaces, do: {:non_text, "edge", bg}),
           for(
             fg <- ~w(switch-on switch-edge),
             bg <- ~w(canvas shelf raised),
             do: {:non_text, fg, bg}
           ),
           {:non_text, "knob", "switch-on"},
           for(bg <- @surfaces, do: {:non_text, "focus", bg}),
           for(bg <- @surfaces, do: {:non_text, "icon", bg}),
           for(bg <- ~w(canvas shelf raised), do: {:non_text, "mark", bg}),
           for(fg <- @chart_series, do: {:non_text, fg, "canvas"}),
           # A row's bars in the sidebar, the oldest at 68 percent (OnticWeb.Skyline).
           for(
             fg <- @skyline,
             bg <- ~w(canvas shelf),
             side <- [
               fg,
               {:over,
                {:mix, "the oldest bar of " <> fg,
                 "color-mix(in srgb, var(--o-#{fg}) 68%, transparent)"}, bg}
             ],
             do: {:non_text, side, bg}
           ),
           for(fg <- @kinds, bg <- ~w(canvas raised), do: {:non_text, fg, bg}),
           for(fg <- ~w(live stuck), bg <- ~w(canvas shelf raised), do: {:non_text, fg, bg}),
           # The waiting ring on an agent's mark.
           {:non_text, "turn-ink", "shelf"},
           # Current and selected (docs/design/STYLE.md, State). The current
           # tab's ink pill on the tab bar. The rail's current bar (ink on
           # shelf), a selected row's bar (ink on canvas and raised) and the lit
           # segment on its track (ink on well) read the ink text pairs above,
           # whose 4.5:1 floor holds them past 3:1.
           {:non_text, "ink", {:over, {:css, "glass"}, "canvas"}},
           # A graded segment's right or wrong fill on the well track, and a
           # used-up meter's fill. A meter's graphite and ink fills on the well
           # and its ink-2 pace tick, ringed in raised over any fill, read the
           # text pairs above.
           {:non_text, "live-ink", "well"},
           {:non_text, "stuck-ink", "well"},
           # The machine strip's load gauge: its fills on the track. Its tick
           # stands past the track, where edge holds on every surface.
           for(fg <- ~w(graphite ink stuck-ink), do: {:non_text, fg, "line-strong"}),
           # The columns of a machine: the agent that takes the most, and the bar over those in
           # which work waited. The other agents are edge, which holds on every surface. The rest
           # is quieter on purpose, with its figure in the key.
           for(fg <- ~w(chart-series-1 stuck), do: {:non_text, fg, "raised"}),
           # Floating fills, opaque.
           for(fill <- ~w(canvas shelf raised safe-ink), do: {:opaque, fill}),
           # Hue gaps.
           for(
             {a, i} <- Enum.with_index(@agents),
             {b, j} <- Enum.with_index(@agents),
             j > i,
             do: {:hue_gap, a, b, @agent_gap}
           ),
           for(a <- @agents, b <- @kinds ++ @harnesses, do: {:hue_gap, a, b, @hue_gap}),
           for(
             a <- @chart_series,
             b <- @kinds ++ ~w(turn live stuck),
             do: {:hue_gap, a, b, @hue_gap}
           ),
           # The four levels apart from each other and from the signals.
           for(
             {a, i} <- Enum.with_index(@skyline),
             b <- Enum.drop(@skyline, i + 1) ++ ~w(turn live stuck),
             do: {:hue_gap, a, b, @hue_gap}
           ),
           for(a <- @harnesses, b <- @kinds, do: {:hue_gap, a, b, @hue_gap}),
           for(
             {a, i} <- Enum.with_index(@harnesses),
             {b, j} <- Enum.with_index(@harnesses),
             j > i,
             do: {:hue_gap, a, b, @hue_gap}
           ),
           {:hue_gap, "domain-work", "domain-personal", @hue_gap},
           # The space tints apart from each other and from the domain tints,
           # so a space never reads as its wall or as another space.
           for(
             {a, i} <- Enum.with_index(@spaces ++ @domains),
             {b, j} <- Enum.with_index(@spaces ++ @domains),
             j > i,
             a in @spaces,
             do: {:hue_gap, a, b, @hue_gap}
           ),
           # A diff's added and removed lines keep their own hues, apart from
           # Working and Stuck (ontic.git_diff.look).
           for(
             a <- ~w(diff-add-ink diff-del-ink),
             b <- ~w(live-ink stuck-ink),
             do: {:hue_gap, a, b, @hue_gap}
           )
         ])
         |> Enum.map(fn
           {:text, fg, bg} -> %{kind: :text, fg: fg, bg: bg, floor: @text}
           {:non_text, fg, bg} -> %{kind: :non_text, fg: fg, bg: bg, floor: @non_text}
           {:opaque, fill} -> %{kind: :opaque, fill: fill, floor: 1.0}
           {:hue_gap, a, b, floor} -> %{kind: :hue_gap, a: a, b: b, floor: floor}
         end)

  @decoration %{
    "line" => "a hairline between rows",
    "line-strong" =>
      "control borders today, under the 3:1 floor until B2 and B4 move them to edge; also dividers and dashed empties",
    "scrim" => "dims the page behind a sheet or dialog",
    "agent-mark" => "the facet inside an agent icon, whose hue carries it",
    "agent-edge" => "the hairline that keeps light agent icons crisp"
  }

  @doc "Every declared pair, in a fixed order."
  @spec all() :: [pair()]
  def all, do: @pairs

  @doc "The colors app.css derives: name to its CSS and what it draws."
  @spec derived() :: %{String.t() => {String.t(), String.t()}}
  def derived, do: @derived

  @doc "Color tokens with no pair, each with why it needs none."
  @spec decoration() :: %{String.t() => String.t()}
  def decoration, do: @decoration

  @doc "The token names a pair reads, for matching it to a change."
  @spec tokens(pair()) :: [String.t()]
  def tokens(%{kind: :opaque, fill: fill}), do: [fill]
  def tokens(%{kind: :hue_gap, a: a, b: b}), do: [a, b]
  def tokens(%{fg: fg, bg: bg}), do: side_tokens(fg) ++ side_tokens(bg)

  @doc "A pair as it reads in a warning, such as \"edge on well\"."
  @spec label(pair()) :: String.t()
  def label(%{kind: :opaque, fill: fill}), do: fill
  def label(%{kind: :hue_gap, a: a, b: b}), do: "#{a} and #{b}"
  def label(%{fg: fg, bg: bg}), do: "#{side_label(fg)} on #{side_label(bg)}"

  @doc """
  The warnings for the look `values` (token name to `%{light:, dark:,
  value:}`): every pair that reads a token in `changed`, or every pair
  for `:all`, and falls under its floor in either theme. A pair whose
  colors `values` lacks is skipped.
  """
  @spec check(%{String.t() => map()}, [String.t()] | :all) :: [warning()]
  def check(values, changed) do
    pairs =
      case changed do
        :all ->
          @pairs

        names ->
          names = MapSet.new(names)
          Enum.filter(@pairs, fn pair -> Enum.any?(tokens(pair), &MapSet.member?(names, &1)) end)
      end

    for theme <- [:light, :dark],
        vars = vars(values, theme),
        pair <- pairs,
        warning <- measure(pair, vars, theme),
        do: warning
  end

  @doc "The values map `check/2` reads, from token rows or seed tokens."
  @spec values([map()]) :: %{String.t() => map()}
  def values(tokens) do
    Map.new(tokens, fn t -> {t.name, %{light: t.light, dark: t.dark, value: t.value}} end)
  end

  defp vars(values, theme) do
    for {name, t} <- values,
        v = Map.get(t, :value) || Map.get(t, theme),
        v != nil,
        into: %{},
        do: {name, v}
  end

  defp measure(%{kind: :opaque, fill: fill} = pair, vars, theme) do
    case resolve(fill, vars) do
      {_, alpha} when alpha < 1.0 ->
        shown = floor_to(alpha, 2)

        [
          warning(
            pair,
            theme,
            %{alpha: shown},
            "#{fill} is see-through #{when_(theme)} (alpha #{fixed(shown, 2)}), so text shows through what floats on it."
          )
        ]

      _ ->
        []
    end
  end

  defp measure(%{kind: :hue_gap, a: a, b: b, floor: floor} = pair, vars, theme) do
    with {_, _} = x <- resolve(a, vars),
         {_, _} = y <- resolve(b, vars),
         distance when distance < floor <- Contrast.distance(x, y) do
      shown = floor_to(distance, 3)

      [
        warning(
          pair,
          theme,
          %{distance: shown},
          "#{a} and #{b} sit #{fixed(shown, 3)} apart in OKLab #{when_(theme)}, closer than #{floor}."
        )
      ]
    else
      _ -> []
    end
  end

  defp measure(%{fg: fg, bg: bg, floor: floor} = pair, vars, theme) do
    with {_, _} = f <- resolve(fg, vars),
         {_, _} = b <- resolve(bg, vars),
         ratio when ratio < floor <- Contrast.ratio(f, b) do
      shown = floor_to(ratio, 2)

      [
        warning(
          pair,
          theme,
          %{ratio: shown},
          "#{label(pair)} reads #{fixed(shown, 2)}:1 #{when_(theme)}, under the #{floor_label(floor)}:1 floor."
        )
      ]
    else
      _ -> []
    end
  end

  defp warning(pair, theme, measured, message) do
    Map.merge(
      %{
        check: check_name(pair.kind),
        pair: label(pair),
        theme: theme_name(theme),
        floor: pair.floor,
        message: message
      },
      measured
    )
  end

  defp resolve(name, vars) when is_binary(name), do: Contrast.parse(vars[name], vars)
  defp resolve({:css, name}, vars), do: name |> derived_css() |> Contrast.parse(vars)
  defp resolve({:mix, _label, css}, vars), do: Contrast.parse(css, vars)

  defp resolve({:over, top, base}, vars) do
    with {_, _} = t <- resolve(top, vars),
         {_, _} = b <- resolve(base, vars),
         do: Contrast.over(t, b)
  end

  defp derived_css(name), do: @derived |> Map.fetch!(name) |> elem(0)

  defp side_tokens(name) when is_binary(name), do: [name]
  defp side_tokens({:css, name}), do: name |> derived_css() |> var_names()
  defp side_tokens({:mix, _label, css}), do: var_names(css)
  defp side_tokens({:over, top, base}), do: side_tokens(top) ++ side_tokens(base)

  defp var_names(css),
    do: ~r/var\(\s*--o-([a-z0-9_-]+)\s*\)/ |> Regex.scan(css) |> Enum.map(&Enum.at(&1, 1))

  defp side_label(name) when is_binary(name), do: name
  defp side_label({:css, name}), do: @derived |> Map.fetch!(name) |> elem(1)
  defp side_label({:mix, label, _css}), do: label
  defp side_label({:over, top, base}), do: "#{side_label(top)} over #{side_label(base)}"

  defp check_name(:text), do: "contrast"
  defp check_name(:non_text), do: "contrast"
  defp check_name(:opaque), do: "opaque"
  defp check_name(:hue_gap), do: "hue_gap"

  defp theme_name(:light), do: "day"
  defp theme_name(:dark), do: "night"

  defp when_(:light), do: "by day"
  defp when_(:dark), do: "at night"

  defp floor_label(floor) when floor == trunc(floor), do: Integer.to_string(trunc(floor))
  defp floor_label(floor), do: Float.to_string(floor)

  defp fixed(x, places), do: :erlang.float_to_binary(x, decimals: places)

  defp floor_to(x, places) do
    factor = :math.pow(10, places)
    Float.floor(x * factor) / factor
  end
end
