defmodule Ontic.Look.Contrast do
  @moduledoc """
  Color math for the look: the WCAG 2 contrast ratio between two CSS colors
  as the look writes them, and the OKLab distance between two hues.

  `parse/2` reads every color form `Ontic.Look.Grammar` accepts (hex with
  3, 4, 6 or 8 digits; rgb and rgba with commas or spaces, percentage
  channels and an alpha; oklch with an optional alpha), the keyword
  `transparent`, `var(--o-<name>)` looked up in a map of token values,
  and `color-mix(in srgb, A p%, B p%)` or `color-mix(in oklab, ...)` over
  any of those. A mix follows CSS Color 5: a stop's percentage may come
  before or after its color, a missing percentage takes the rest of 100,
  percentages that sum under 100 scale the alpha, a percentage outside 0 to
  100 or a sum of 0 makes the mix invalid, and the mix runs on
  premultiplied alpha, so mixing with transparent fades a color the way
  app.css draws `--color-track`. A var that leads back to itself, directly
  or through other vars, names no color.

  A parsed color is `{[r, g, b], alpha}`, gamma-encoded sRGB channels and
  alpha all in 0..1. `ratio/3` composites a translucent foreground over
  its surface before it measures and reads the surface as opaque, so a
  wash is measured as it shows on that surface. The floors WCAG sets are
  4.5:1 for text and 3:1 for the parts of a control that show its state
  (1.4.11).

      iex> ink = Ontic.Look.Seed.get("ink")
      iex> canvas = Ontic.Look.Seed.get("canvas")
      iex> Ontic.Look.Contrast.ratio(ink.light, canvas.light) |> Float.round(1)
      18.4
      iex> Ontic.Look.Contrast.ratio("transparent", canvas.dark)
      1.0
  """

  @type color :: {[float()], float()}
  @type vars :: %{String.t() => String.t()}

  @num "-?(?:\\d+(?:\\.\\d*)?|\\.\\d+)"
  @channel "(#{@num}%?)"
  @hex ~r/\A#([0-9a-f]{3,4}|[0-9a-f]{6}|[0-9a-f]{8})\z/i
  @rgb_commas Regex.compile!(
                "\\Argba?\\(\\s*#{@channel}\\s*,\\s*#{@channel}\\s*,\\s*#{@channel}\\s*(?:,\\s*#{@channel}\\s*)?\\)\\z"
              )
  @rgb_spaces Regex.compile!(
                "\\Argba?\\(\\s*#{@channel}\\s+#{@channel}\\s+#{@channel}\\s*(?:/\\s*#{@channel}\\s*)?\\)\\z"
              )
  @oklch Regex.compile!(
           "\\Aoklch\\(\\s*#{@channel}\\s+#{@channel}\\s+(#{@num})(?:deg)?\\s*(?:/\\s*#{@channel}\\s*)?\\)\\z"
         )
  @var ~r/\Avar\(\s*--o-([a-z0-9_-]+)\s*\)\z/
  @mix ~r/\Acolor-mix\(\s*in\s+(srgb|oklab)\s*,(.*)\)\z/s
  @percent Regex.compile!("\\A(#{@num})%\\z")

  @doc """
  The color `css` names, or nil when it names none. `vars` maps token
  names (no `--o-` prefix) to their values for any `var(--o-<name>)`
  in it, a color or a mix percentage.
  """
  @spec parse(String.t() | nil, vars()) :: color() | nil
  def parse(css, vars \\ %{}), do: parse(css, vars, MapSet.new())

  # `seen` holds the vars already followed on this path, so a cycle ends.
  defp parse(nil, _vars, _seen), do: nil

  defp parse(css, vars, seen) when is_binary(css) do
    css = String.trim(css)

    cond do
      css == "transparent" -> {[0.0, 0.0, 0.0], 0.0}
      m = Regex.run(@hex, css) -> hex(Enum.at(m, 1))
      m = Regex.run(@rgb_commas, css) || Regex.run(@rgb_spaces, css) -> from_rgb(m)
      m = Regex.run(@oklch, css) -> from_oklch(m)
      m = Regex.run(@var, css) -> follow(Enum.at(m, 1), vars, seen, &parse/3)
      m = Regex.run(@mix, css) -> mix(Enum.at(m, 1), Enum.at(m, 2), vars, seen)
      true -> nil
    end
  end

  defp follow(name, vars, seen, fun) do
    if MapSet.member?(seen, name),
      do: nil,
      else: fun.(Map.get(vars, name), vars, MapSet.put(seen, name))
  end

  @doc """
  The contrast ratio of `fg` on `bg`, from 1.0 to 21.0, each a CSS
  string (read with `vars`) or a parsed color. `fg` is composited over
  `bg` first; `bg` is read as opaque. Raises `ArgumentError` when
  either names no color.
  """
  @spec ratio(String.t() | color(), String.t() | color(), vars()) :: float()
  def ratio(fg, bg, vars \\ %{}) do
    bg = color!(bg, vars)
    a = luminance(over(color!(fg, vars), bg))
    b = luminance(bg)
    (max(a, b) + 0.05) / (min(a, b) + 0.05)
  end

  @doc "`fg` composited over `bg`, read as opaque: an opaque color."
  @spec over(color(), color()) :: color()
  def over({fg, alpha}, {bg, _alpha}),
    do: {Enum.zip_with(fg, bg, fn f, b -> f * alpha + b * (1 - alpha) end), 1.0}

  @doc "WCAG 2 relative luminance of an opaque color, 0.0 to 1.0."
  @spec luminance(color() | [float()]) :: float()
  def luminance({rgb, _alpha}), do: luminance(rgb)
  def luminance([r, g, b]), do: 0.2126 * lin(r) + 0.7152 * lin(g) + 0.0722 * lin(b)

  @doc "The OKLab distance between two colors, alpha ignored."
  @spec distance(color(), color()) :: float()
  def distance({x, _}, {y, _}) do
    Enum.zip_with(ok_lab(x), ok_lab(y), fn p, q -> (p - q) * (p - q) end)
    |> Enum.sum()
    |> :math.sqrt()
  end

  defp color!(css, vars) when is_binary(css),
    do: parse(css, vars) || raise(ArgumentError, "not a color: #{inspect(css)}")

  defp color!({[_, _, _], _alpha} = color, _vars), do: color

  ## Forms

  defp hex(h) when byte_size(h) in [3, 4],
    do: h |> String.graphemes() |> Enum.map_join(&(&1 <> &1)) |> hex()

  defp hex(h) do
    [r, g, b | a] = for <<pair::binary-size(2) <- h>>, do: String.to_integer(pair, 16) / 255
    {[r, g, b], List.first(a, 1.0)}
  end

  # A channel is 0 to 255, or a percentage; alpha is 0 to 1, or a
  # percentage. Both clamp to 0..1, as CSS does.
  defp from_rgb([_, r, g, b | a]),
    do: {Enum.map([r, g, b], &clamp(scaled(&1, 255))), alpha(a)}

  # Lightness is 0 to 1 or a percentage; chroma's 100% is 0.4 (CSS Color 4).
  defp from_oklch([_, l, c, h | a]) do
    l = clamp(scaled(l, 1))
    c = max(0.0, scaled(c, 1, 0.4))
    r = num(h) * :math.pi() / 180
    {oklab_to_rgb([l, c * :math.cos(r), c * :math.sin(r)]), alpha(a)}
  end

  defp alpha([x | _]) when x != "", do: clamp(scaled(x, 1))
  defp alpha(_none), do: 1.0

  # A bare number over `unit`; a percentage over 100, times `full`.
  defp scaled(s, unit, full \\ 1) do
    if String.ends_with?(s, "%"),
      do: num(String.trim_trailing(s, "%")) / 100 * full,
      else: num(s) / unit
  end

  defp clamp(x), do: x |> max(0.0) |> min(1.0)

  defp num(s) do
    {n, _} = s |> String.replace(~r/\A(-?)\./, "\\g{1}0.") |> Float.parse()
    n
  end

  ## color-mix

  defp mix(space, args, vars, seen) do
    with [a, b] <- split_top(args, ?,),
         {ca, pa} <- stop(a, vars, seen),
         {cb, pb} <- stop(b, vars, seen),
         {:ok, wa, wb, scale} <- weights(pa, pb) do
      interpolate(space, ca, cb, wa, wb, scale)
    else
      _ -> nil
    end
  end

  # One mix stop: a color and an optional percentage, in either order, each
  # possibly a var.
  defp stop(text, vars, seen) do
    case text |> split_top(?\s) |> Enum.reject(&(&1 == "")) do
      [one] ->
        with {_, _} = color <- parse(one, vars, seen), do: {color, nil}

      [x, y] ->
        case {percent(x, vars, seen), percent(y, vars, seen)} do
          {nil, p} when is_number(p) -> with {_, _} = c <- parse(x, vars, seen), do: {c, p}
          {p, nil} when is_number(p) -> with {_, _} = c <- parse(y, vars, seen), do: {c, p}
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp percent(nil, _vars, _seen), do: nil

  defp percent(text, vars, seen) do
    text = String.trim(text)

    case {Regex.run(@var, text), Regex.run(@percent, text)} do
      {[_, name], _} -> follow(name, vars, seen, &percent/3)
      {nil, [_, n]} -> num(n)
      {nil, nil} -> nil
    end
  end

  # CSS Color 5: a missing percentage is the rest of 100; a sum under 100
  # scales the result's alpha; a percentage outside 0 to 100 or a zero sum
  # makes the mix invalid.
  defp weights(nil, nil), do: {:ok, 0.5, 0.5, 1.0}
  defp weights(pa, nil) when pa >= 0 and pa <= 100, do: weights(pa, 100 - pa)
  defp weights(nil, pb) when pb >= 0 and pb <= 100, do: weights(100 - pb, pb)
  defp weights(pa, pb) when is_nil(pa) or is_nil(pb), do: :error

  defp weights(pa, pb) when pa < 0 or pb < 0 or pa > 100 or pb > 100 or pa + pb <= 0,
    do: :error

  defp weights(pa, pb) do
    sum = pa + pb
    {:ok, pa / sum, pb / sum, min(sum, 100) / 100}
  end

  defp interpolate(space, {xa, aa}, {xb, ab}, wa, wb, scale) do
    alpha = aa * wa + ab * wb

    if alpha == 0 do
      {[0.0, 0.0, 0.0], 0.0}
    else
      [pa, pb] = Enum.map([xa, xb], &to_space(space, &1))

      mixed =
        Enum.zip_with(pa, pb, fn p, q -> (p * aa * wa + q * ab * wb) / alpha end)

      {from_space(space, mixed), alpha * scale}
    end
  end

  defp to_space("srgb", rgb), do: rgb
  defp to_space("oklab", rgb), do: ok_lab(rgb)
  defp from_space("srgb", rgb), do: Enum.map(rgb, &clamp/1)
  defp from_space("oklab", lab), do: oklab_to_rgb(lab)

  # Splits on `sep` outside parentheses; ?\s splits on any whitespace.
  defp split_top(string, sep) do
    {parts, current, _depth} =
      string
      |> String.trim()
      |> String.to_charlist()
      |> Enum.reduce({[], [], 0}, fn
        ?(, {parts, cur, depth} -> {parts, [?( | cur], depth + 1}
        ?), {parts, cur, depth} -> {parts, [?) | cur], depth - 1}
        char, {parts, cur, 0} = acc -> split_char(char, sep, acc, parts, cur)
        char, {parts, cur, depth} -> {parts, [char | cur], depth}
      end)

    Enum.reverse([current | parts]) |> Enum.map(&(&1 |> Enum.reverse() |> List.to_string()))
  end

  defp split_char(char, ?\s, _acc, parts, cur) when char in [?\s, ?\t, ?\n, ?\r],
    do: {[cur | parts], [], 0}

  defp split_char(sep, sep, _acc, parts, cur), do: {[cur | parts], [], 0}
  defp split_char(char, _sep, _acc, parts, cur), do: {parts, [char | cur], 0}

  ## sRGB, linear light and OKLab

  defp lin(c) when c <= 0.04045, do: c / 12.92
  defp lin(c), do: :math.pow((c + 0.055) / 1.055, 2.4)

  defp gam(c) when c <= 0.0031308, do: 12.92 * c
  defp gam(c), do: 1.055 * :math.pow(c, 1 / 2.4) - 0.055

  defp ok_lab([r, g, b]) do
    [r, g, b] = Enum.map([r, g, b], &lin/1)
    l = cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b)
    m = cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b)
    s = cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b)

    [
      0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s,
      1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s,
      0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s
    ]
  end

  # Out-of-gamut channels clip to 0..1.
  defp oklab_to_rgb([l, a, b]) do
    l_ = l + 0.3963377774 * a + 0.2158037573 * b
    m_ = l - 0.1055613458 * a - 0.0638541728 * b
    s_ = l - 0.0894841775 * a - 1.2914855480 * b
    {l3, m3, s3} = {l_ * l_ * l_, m_ * m_ * m_, s_ * s_ * s_}

    [
      4.0767416621 * l3 - 3.3077115913 * m3 + 0.2309699292 * s3,
      -1.2684380046 * l3 + 2.6097574011 * m3 - 0.3413193965 * s3,
      -0.0041960863 * l3 - 0.7034186147 * m3 + 1.7076147010 * s3
    ]
    |> Enum.map(&gam(clamp(&1)))
  end

  defp cbrt(x) when x < 0, do: -:math.pow(-x, 1 / 3)
  defp cbrt(x), do: :math.pow(x, 1 / 3)
end
