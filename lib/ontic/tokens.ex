defmodule Ontic.Tokens do
  @moduledoc """
  How a token count reads where room is short: "950", "4.5k", "142k",
  "1.2M". The rail's token size, Session info and /usage read counts
  through `short/1`, so the same session reads the same everywhere.
  """

  @doc """
  A token count in a few characters: the count itself under a thousand,
  thousands with one decimal under ten thousand, whole thousands under a
  million, and millions and billions with one decimal. A trailing ".0" drops.

      iex> Ontic.Tokens.short(950)
      "950"
      iex> Ontic.Tokens.short(4_520)
      "4.5k"
      iex> Ontic.Tokens.short(142_300)
      "142k"
      iex> Ontic.Tokens.short(1_240_000)
      "1.2M"
      iex> Ontic.Tokens.short(1_317_200_000)
      "1.3B"
  """
  @spec short(number()) :: String.t()
  def short(n) when is_number(n) and n < 0, do: "-" <> short(-n)
  def short(n) when is_number(n) and n >= 999_950_000, do: decimal(n / 1_000_000_000) <> "B"
  def short(n) when is_number(n) and n >= 999_500, do: decimal(n / 1_000_000) <> "M"
  def short(n) when is_number(n) and n >= 9_950, do: "#{round(n / 1_000)}k"
  def short(n) when is_number(n) and n >= 1_000, do: decimal(n / 1_000) <> "k"
  def short(n) when is_number(n), do: Integer.to_string(round(n))

  defp decimal(x) do
    case Float.round(x * 1.0, 1) do
      whole when whole == trunc(whole) -> Integer.to_string(trunc(whole))
      fraction -> Float.to_string(fraction)
    end
  end

  @doc """
  The tokens a session's usage map counts: uncached input, cache read,
  cache write and output, as /usage adds them. Missing or non-numeric keys
  count as zero.
  """
  @spec total(map() | nil) :: non_neg_integer() | float()
  def total(usage) when is_map(usage) do
    for key <- ~w(input cache_read cache_write output), reduce: 0 do
      sum -> sum + num(usage[key])
    end
  end

  def total(_usage), do: 0

  defp num(n) when is_number(n), do: n
  defp num(_other), do: 0
end
