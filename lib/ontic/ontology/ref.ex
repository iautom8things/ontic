defmodule Ontic.Ontology.Ref do
  @moduledoc """
  Fact refs: "f-" plus 6 characters and a check character, all from the
  32-character alphabet `0-9a-z` without i, l, o and u, so a ref reads
  aloud and never holds a look-alike pair.

  The check character is Luhn mod 32 over the 6. Luhn mod N catches every
  single-character change, so a mistyped ref fails `valid?/1` and never
  names another fact. Six characters give about a billion refs; the insert
  still checks the ref is free and draws again when it is not.
  """

  @alphabet ~c"0123456789abcdefghjkmnpqrstvwxyz"
  @n length(@alphabet)
  @index @alphabet |> Enum.with_index() |> Map.new()
  @chars List.to_tuple(@alphabet)

  @doc "A fresh random ref."
  @spec generate() :: String.t()
  def generate do
    body = for _ <- 1..6, into: "", do: <<elem(@chars, :rand.uniform(@n) - 1)>>
    "f-" <> body <> <<check(body)>>
  end

  @doc "Whether `ref` has the shape of a ref and its check character holds."
  @spec valid?(term()) :: boolean()
  def valid?("f-" <> <<body::binary-size(6), check>>) do
    String.to_charlist(body) |> Enum.all?(&Map.has_key?(@index, &1)) and
      check(body) == check
  end

  def valid?(_ref), do: false

  @doc "The alphabet refs draw from."
  def alphabet, do: @alphabet

  # Luhn mod N: from the right, double every other code point and add the
  # digits of the doubled value in base N.
  defp check(body) do
    sum =
      body
      |> String.to_charlist()
      |> Enum.reverse()
      |> Enum.with_index()
      |> Enum.reduce(0, fn {char, i}, acc ->
        code = Map.fetch!(@index, char)
        addend = if rem(i, 2) == 0, do: double(code), else: code
        acc + addend
      end)

    elem(@chars, rem(@n - rem(sum, @n), @n))
  end

  defp double(code) do
    doubled = code * 2
    div(doubled, @n) + rem(doubled, @n)
  end
end
