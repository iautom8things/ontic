defmodule Ontic.Look.Rhythm do
  @moduledoc """
  The rules a look keeps so a thread reads calm (docs/design/STYLE.md,
  Threads and prose). `Ontic.Look` runs `check/2` on every write, next to
  the pair floors; a set that breaks a rule commits and comes back with a
  warning, as a pair under its floor does (the owner's friction ruling,
  2026-12-04).

    * Gaps grow item < paragraph < block < turn, on the desk (gap-item,
      gap-para, gap-block, gap-turn) and on the phone (the -phone ones),
      and a turn is at least 2.5 paragraphs.
    * A heading sits at least twice as far from the text above it
      (gap-head) as from its own text (gap-head-after).
    * Prose leading is at least 1.5 times fs-prose on both widths, and
      fs-prose is 16 px or more.
    * The measure is in em and holds 100 characters or fewer, at 0.444 em
      per average character (SF Pro, measured at 16 px).
  """
  alias Ontic.Look.Bounds

  @em_per_char 0.444
  @max_chars 100
  @turn_ratio 2.5
  @head_ratio 2
  @leading 1.5
  @min_prose 16

  @widths [
    {"the desk", ~w(gap-item gap-para gap-block gap-turn)},
    {"the phone", ~w(gap-item gap-para-phone gap-block-phone gap-turn-phone)}
  ]

  @words %{
    "gap-item" => "a list step",
    "gap-para" => "a paragraph break",
    "gap-para-phone" => "a paragraph break",
    "gap-block" => "the break before work or an object",
    "gap-block-phone" => "the break before work or an object",
    "gap-turn" => "a new turn",
    "gap-turn-phone" => "a new turn"
  }

  @type warning :: %{
          check: String.t(),
          rule: atom(),
          token: String.t(),
          tokens: [String.t()],
          message: String.t()
        }

  @doc """
  Every rule as `%{id, tokens}`, the tokens it reads. A rule is checked
  when a write changed one of its tokens.
  """
  @spec rules() :: [%{id: atom(), tokens: [String.t()]}]
  def rules do
    order =
      for {_where, gaps} <- @widths, [a, b] <- Enum.chunk_every(gaps, 2, 1, :discard) do
        %{id: :gap_order, tokens: [a, b]}
      end

    turns =
      for {_where, [_item, para, _block, turn]} <- @widths,
          do: %{id: :turn_ratio, tokens: [para, turn]}

    order ++
      turns ++
      [
        %{id: :heading, tokens: ["gap-head", "gap-head-after"]},
        %{id: :leading, tokens: ["fs-prose", "lh-prose"]},
        %{id: :leading, tokens: ["fs-prose", "lh-prose-phone"]},
        %{id: :prose_size, tokens: ["fs-prose"]},
        %{id: :measure, tokens: ["measure"]}
      ]
  end

  @doc """
  The warnings for the look `values` (token name to `%{value:}`, as
  `Ontic.Look.Pairs.values/1` gives them): every rule that reads a token in
  `changed`, or every rule for `:all`, and fails. A rule whose tokens
  `values` lacks, or whose values are not lengths, is skipped.
  """
  @spec check(%{String.t() => map()}, [String.t()] | :all) :: [warning()]
  def check(values, changed) do
    spacing = get_in(values, ["spacing", :value])
    px = fn name -> px(get_in(values, [name, :value]), spacing) end

    for rule <- rules(),
        changed == :all or Enum.any?(rule.tokens, &(&1 in changed)),
        message = failing(rule, px, values),
        message != nil do
      %{
        check: "rhythm",
        rule: rule.id,
        token: List.last(rule.tokens),
        tokens: rule.tokens,
        message: message
      }
    end
  end

  defp failing(%{id: :gap_order, tokens: [a, b]}, px, _values) do
    with {x, y} when is_number(x) and is_number(y) and y <= x <- {px.(a), px.(b)} do
      "#{b} is #{fmt(y)}px, no wider than #{a} at #{fmt(x)}px, so #{@words[b]} reads like #{@words[a]}."
    else
      _ -> nil
    end
  end

  defp failing(%{id: :turn_ratio, tokens: [para, turn]}, px, _values) do
    with {p, t} when is_number(p) and is_number(t) and t < p * @turn_ratio <-
           {px.(para), px.(turn)} do
      "#{turn} is #{fmt(t)}px, under 2.5 times #{para} (#{fmt(p)}px), so a new turn reads like a paragraph break."
    else
      _ -> nil
    end
  end

  defp failing(%{id: :heading, tokens: [above, below]}, px, _values) do
    with {a, b} when is_number(a) and is_number(b) and a < b * @head_ratio <-
           {px.(above), px.(below)} do
      "#{above} is #{fmt(a)}px, under twice #{below} (#{fmt(b)}px), so a heading sits as close to the text above it as to its own."
    else
      _ -> nil
    end
  end

  defp failing(%{id: :leading, tokens: [size, leading]}, px, _values) do
    with {s, l} when is_number(s) and is_number(l) and s > 0 and l < s * @leading <-
           {px.(size), px.(leading)} do
      "#{leading} is #{fmt(l)}px, under 1.5 times #{size} (#{fmt(s)}px), so the lines crowd."
    else
      _ -> nil
    end
  end

  defp failing(%{id: :prose_size, tokens: [size]}, px, _values) do
    with s when is_number(s) and s < @min_prose <- px.(size) do
      "#{size} is #{fmt(s)}px, under 16px."
    else
      _ -> nil
    end
  end

  defp failing(%{id: :measure, tokens: [name]}, _px, values) do
    value = get_in(values, [name, :value])

    case value && Regex.run(~r/\A(\d+(?:\.\d+)?|\.\d+)em\z/, value) do
      [_, em] ->
        chars = round(to_float(em) / @em_per_char)

        if chars > @max_chars,
          do: "#{name} is #{value}, about #{chars} characters a line, over #{@max_chars}.",
          else: nil

      nil when is_binary(value) ->
        "#{name} is #{value}. Give it in em, so a line keeps its length in characters at any text size."

      nil ->
        nil
    end
  end

  defp px(nil, _spacing), do: nil

  defp px(value, spacing) do
    spacing_px = with {:px, n} <- Bounds.measure(spacing, nil), do: n, else: (_ -> nil)

    case Bounds.measure(value, spacing_px) do
      {:px, n} -> n
      {:zero, 0} -> 0
      _other -> nil
    end
  end

  defp to_float("." <> _ = n), do: to_float("0" <> n)
  defp to_float(n), do: n |> Float.parse() |> elem(0)

  defp fmt(n) when n == trunc(n), do: Integer.to_string(trunc(n))
  defp fmt(n), do: :erlang.float_to_binary(n * 1.0, decimals: 1)
end
