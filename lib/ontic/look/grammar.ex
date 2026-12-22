defmodule Ontic.Look.Grammar do
  @moduledoc """
  The grammar each token type's values must match. Token values land in a
  style element, so this is the injection guard, not polish.

    * color: hex (3, 4, 6 or 8 digits), the rgb, rgba and oklch functions
    * dimension: a number with px, rem, em, ch or %, a bare 0, or the closed
      form `calc(var(--o-spacing) * N)`
    * number: a plain number or a percentage
    * duration: a number with ms or s
    * cubic_bezier: the cubic-bezier function with four numbers
    * font_family: a comma list of families, each letters, digits, spaces and
      hyphens, bare or in matching quotes
    * shadow: none, or a comma list of shadows, each an optional inset, two to
      four lengths and an optional color

  Whatever the type, a value holding a semicolon, a brace, <, >, @, a
  backslash, `url(` or `/*` is refused.
  """

  @num "-?(?:\\d+(?:\\.\\d*)?|\\.\\d+)"
  @refused ~r"[;{}<>@\\]|url\(|/\*"i

  @hex ~r/\A#(?:[0-9a-fA-F]{3,4}|[0-9a-fA-F]{6}|[0-9a-fA-F]{8})\z/
  @rgb_commas Regex.compile!(
                "\\Argba?\\(\\s*#{@num}%?\\s*,\\s*#{@num}%?\\s*,\\s*#{@num}%?\\s*(?:,\\s*#{@num}%?\\s*)?\\)\\z"
              )
  @rgb_spaces Regex.compile!(
                "\\Argba?\\(\\s*#{@num}%?\\s+#{@num}%?\\s+#{@num}%?\\s*(?:/\\s*#{@num}%?\\s*)?\\)\\z"
              )
  @oklch Regex.compile!(
           "\\Aoklch\\(\\s*#{@num}%?\\s+#{@num}%?\\s+#{@num}(?:deg)?\\s*(?:/\\s*#{@num}%?\\s*)?\\)\\z"
         )
  @dimension Regex.compile!(
               "\\A(?:#{@num}(?:px|rem|em|ch|%)|0|calc\\(var\\(--o-spacing\\)\\s*\\*\\s*#{@num}\\))\\z"
             )
  @number Regex.compile!("\\A#{@num}%?\\z")
  @duration Regex.compile!("\\A#{@num}(?:ms|s)\\z")
  @cubic_bezier Regex.compile!(
                  "\\Acubic-bezier\\(\\s*#{@num}\\s*,\\s*#{@num}\\s*,\\s*#{@num}\\s*,\\s*#{@num}\\s*\\)\\z"
                )
  @family ~r/\A(?:[A-Za-z0-9 -]+|"[A-Za-z0-9 -]+"|'[A-Za-z0-9 -]+')\z/
  @length Regex.compile!("\\A(?:#{@num}(?:px|rem|em)|0)\\z")

  @doc """
  `:ok` when `value` is a valid value of `type`. Otherwise
  `{:error, :refused}` when it holds a refused character or sequence,
  `{:error, :not_text}` for a non-string, or `{:error, :mismatch}`.
  """
  @spec check(atom(), term()) :: :ok | {:error, :refused | :not_text | :mismatch}
  def check(type, value) when is_binary(value) do
    cond do
      refused?(value) -> {:error, :refused}
      valid?(type, value) -> :ok
      true -> {:error, :mismatch}
    end
  end

  def check(_type, _value), do: {:error, :not_text}

  @doc "How a type reads in a refusal."
  @spec label(atom()) :: String.t()
  def label(:cubic_bezier), do: "cubic-bezier easing"
  def label(:font_family), do: "font stack"
  def label(type), do: to_string(type)

  @doc "Whether `value` holds a character or sequence no token may hold."
  @spec refused?(String.t()) :: boolean()
  def refused?(value), do: Regex.match?(@refused, value)

  defp valid?(:color, v), do: color?(v)
  defp valid?(:dimension, v), do: Regex.match?(@dimension, v)
  defp valid?(:number, v), do: Regex.match?(@number, v)
  defp valid?(:duration, v), do: Regex.match?(@duration, v)
  defp valid?(:cubic_bezier, v), do: Regex.match?(@cubic_bezier, v)

  defp valid?(:font_family, v),
    do: v |> split_top(?,) |> Enum.all?(&Regex.match?(@family, String.trim(&1)))

  defp valid?(:shadow, "none"), do: true
  defp valid?(:shadow, v), do: v |> split_top(?,) |> Enum.all?(&shadow?/1)
  defp valid?(_type, _v), do: false

  defp color?(v) do
    Regex.match?(@hex, v) or Regex.match?(@rgb_commas, v) or Regex.match?(@rgb_spaces, v) or
      Regex.match?(@oklch, v)
  end

  # One shadow: an optional inset first or last, two to four lengths, and an
  # optional color first or last.
  defp shadow?(shadow) do
    parts = shadow |> String.trim() |> split_top(?\s) |> Enum.reject(&(&1 == ""))
    parts = drop_edge(parts, &(&1 == "inset"))
    parts = drop_edge(parts, &color?/1)
    length(parts) in 2..4 and Enum.all?(parts, &Regex.match?(@length, &1))
  end

  defp drop_edge([first | rest] = parts, pred) do
    cond do
      pred.(first) -> rest
      pred.(List.last(parts)) -> Enum.drop(parts, -1)
      true -> parts
    end
  end

  defp drop_edge([], _pred), do: []

  # Splits on `sep` outside parentheses, so a color function's commas stay
  # inside its shadow.
  defp split_top(string, sep) do
    {parts, current, _depth} =
      string
      |> String.to_charlist()
      |> Enum.reduce({[], [], 0}, fn
        ?(, {parts, cur, depth} -> {parts, [?( | cur], depth + 1}
        ?), {parts, cur, depth} -> {parts, [?) | cur], depth - 1}
        ^sep, {parts, cur, 0} -> {[cur | parts], [], 0}
        char, {parts, cur, depth} -> {parts, [char | cur], depth}
      end)

    Enum.reverse([current | parts]) |> Enum.map(&(&1 |> Enum.reverse() |> List.to_string()))
  end
end
