defmodule OnticWeb.BuildLinks do
  @moduledoc """
  The builds of Ontic that agent prose names by their number, such as 0.2.1238
  (ontic.web.threads.req.build_links). Many programs have such numbers, so one is a build only
  when this machine has read what it changed (`Ontic.Updates.Nightlies.known/0`).
  """
  alias Ontic.Updates.Nightlies

  # With the edges of a ticket id, so a part of an address or of a longer number is none.
  @bare ~r"(?<![\w./@:&#-])v?(\d{1,4}\.\d{1,4}\.\d{1,6})(?![\w/-]|\.\w)"

  @type key :: String.t()

  @doc "The words of a text that may name a build, as {start, length, key}."
  @spec scan(String.t()) :: [{non_neg_integer(), pos_integer(), key()}]
  def scan(text) do
    for [{at, size}, {key_at, key_size}] <- Regex.scan(@bare, text, return: :index),
        do: {at, size, binary_part(text, key_at, key_size)}
  end

  @doc "Every number that `text` may name a build by."
  @spec keys(String.t()) :: [key()]
  def keys(text), do: Enum.uniq(for {_at, _size, key} <- scan(text), do: key)

  @doc "The page of each build in `keys`, nil for a number that is none."
  @spec find([key()]) :: %{key() => map() | nil}
  def find([]), do: %{}

  def find(keys) do
    known = MapSet.new(Nightlies.known(), & &1.version)
    Map.new(keys, &{&1, if(&1 in known, do: page(&1))})
  end

  defp page(version),
    do: %{kind: :page, name: version, href: "/updates?build=" <> version, scope: nil}
end
