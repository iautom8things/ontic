defmodule Ontic.Usage.Prices do
  @moduledoc """
  What tokens cost at the makers' public list prices (ontic.usage.prices), from
  priv/pricing.json, which names the page and the day of each maker's prices.

  A price is exact or it is none: a model, tier or kind of token that the file does
  not have gives `:unknown`, never the price of a model like it. A name can carry
  the effort Ontic put behind it or the day of the model's release, since both cost
  the same as the bare name.
  """

  @path Path.expand("../../../priv/pricing.json", __DIR__)
  @external_resource @path
  @models @path |> File.read!() |> Jason.decode!() |> Map.fetch!("models")

  @changes for {_name, model} <- @models,
               {day, _rates} <- model["from"] || %{},
               uniq: true,
               do: Date.from_iso8601!(day)

  @suffix ~r/-(?:minimal|low|medium|high|xhigh|max|\d{8})\z/

  # What each program calls a tier. Codex's `priority` is OpenAI's Fast, and its `default` is
  # standard speed.
  @tiers %{
    "priority" => "fast",
    "fast" => "fast",
    "standard" => "standard",
    "default" => "standard"
  }

  @type tokens :: %{
          optional(:tier) => String.t() | nil,
          optional(:band) => String.t() | nil,
          optional(atom()) => term()
        }

  @doc """
  The dollars `counts` cost on `model` on the day `at`, or `:unknown`.

  `input` is the uncached input, and `cache_write` the whole of what was written, with
  `cache_write_5m` and `cache_write_1h` as its parts. Without a `tier` only a model with one
  tier has a price, and without a `band` only one whose price does not rise for long
  prompts.
  """
  @spec price(String.t() | nil, tokens(), Date.t()) :: {:ok, float()} | :unknown
  def price(model, counts, at) do
    with %{} = known <- find(model),
         %{} = rates <- rates(known, counts[:tier], counts[:band]) do
      rates = Map.merge(rates, later(known, at))
      add_up(rates, counts)
    else
      _none -> :unknown
    end
  end

  @doc "The days on which a price changes, so that use on both sides of one is never added up first."
  @spec changes() :: [Date.t()]
  def changes, do: Enum.sort(@changes, Date)

  @doc """
  `"long"` or `"short"` for one request with `prompt` tokens, cached ones included,
  and nil for a model that costs the same for both or has no known price.
  """
  @spec band(String.t() | nil, number()) :: String.t() | nil
  def band(model, prompt) do
    case find(model) do
      %{"long_over" => limit} -> if prompt > limit, do: "long", else: "short"
      _one_price -> nil
    end
  end

  defp find(model) when is_binary(model) do
    @models[model] || @models[Regex.replace(@suffix, model, "")]
  end

  defp find(_none), do: nil

  defp rates(%{"tiers" => tiers} = known, tier, band) do
    tier = if is_nil(tier) and map_size(tiers) == 1, do: "standard", else: @tiers[tier]
    band = band || if(known["long_over"], do: nil, else: "short")
    get_in(tiers, [tier || "", band || ""])
  end

  defp later(known, at) do
    for {day, rates} <- Enum.sort(known["from"] || %{}),
        Date.compare(at, Date.from_iso8601!(day)) != :lt,
        reduce: %{},
        do: (all -> Map.merge(all, rates))
  end

  defp add_up(rates, counts) do
    amounts = [
      {counts[:input], rates["input"]},
      {counts[:cache_read], rates["cache_read"]},
      {counts[:output], rates["output"]} | writes(rates, counts)
    ]

    Enum.reduce_while(amounts, {:ok, 0.0}, fn
      {n, _rate}, sum when n in [nil, 0] -> {:cont, sum}
      {_n, nil}, _sum -> {:halt, :unknown}
      {n, rate}, {:ok, sum} -> {:cont, {:ok, sum + n * rate / 1_000_000}}
    end)
  end

  # Claude prices a write by how long the cache lasts, the others have one price.
  defp writes(%{"cache_write_5m" => short, "cache_write_1h" => long}, counts) do
    {five, hour} = {counts[:cache_write_5m] || 0, counts[:cache_write_1h] || 0}
    [{five, short}, {hour, long}, {max((counts[:cache_write] || 0) - five - hour, 0), nil}]
  end

  defp writes(rates, counts), do: [{counts[:cache_write], rates["cache_write"]}]
end
