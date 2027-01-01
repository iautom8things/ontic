defmodule Ontic.Usage.PricesTest do
  use ExUnit.Case, async: true

  @moduletag :web_platform

  alias Ontic.Usage.Prices

  @day ~D[2027-01-01]

  defp price(model, counts, day \\ @day) do
    with {:ok, usd} <- Prices.price(model, counts, day), do: Float.round(usd, 6)
  end

  @tag spec: "ontic.usage.prices"
  test "a price follows the tier, the prompt's length and how long a cache lasts" do
    counts = %{input: 1_000_000, cache_read: 1_000_000, output: 100_000, band: "short"}

    # gpt-6.3-astra: 8.00 in, 0.40 cached, 40.00 out. Fast costs twice as much.
    assert price("gpt-6.3-astra", Map.put(counts, :tier, "standard")) == 12.4
    assert price("gpt-6.3-astra", Map.put(counts, :tier, "default")) == 12.4
    assert price("gpt-6.3-astra", Map.put(counts, :tier, "priority")) == 24.8

    assert price("gpt-6.3-astra", %{counts | band: "long"} |> Map.put(:tier, "standard")) ==
             16.0 + 0.8 + 6.0

    writes = %{cache_write: 3_000_000, cache_write_5m: 1_000_000, cache_write_1h: 2_000_000}
    assert price("claude-opus-5-5", Map.put(writes, :tier, "standard")) == 5.0 + 16.0
  end

  @tag spec: "ontic.usage.prices"
  test "what the file does not know has no price, never a near one" do
    counts = %{input: 1_000, band: "short", tier: "standard"}
    assert price("gpt-6.3-astra", counts) == 0.008

    assert price("gpt-6.9-astra", counts) == :unknown
    assert price(nil, counts) == :unknown
    # An old turn says neither its tier nor how long its prompts were.
    assert price("gpt-6.3-astra", %{counts | tier: nil}) == :unknown
    assert price("gpt-6.3-astra", %{counts | band: nil}) == :unknown
    assert price("gpt-6.3-astra", %{counts | tier: "flex"}) == :unknown
    # A write whose part nobody named, and one before the maker had a price for it.
    assert price("claude-opus-5-5", %{cache_write: 5, tier: "standard"}) == :unknown
    assert price("gemini-4-neon", %{cache_write: 5}) == :unknown
    assert price("gemini-4-neon", %{cache_write: 1_000_000}, ~D[2027-01-12]) == 3.75
  end

  @tag spec: "ontic.usage.prices"
  test "the effort or the day behind a name changes no price" do
    assert price("gemini-4-neon-xhigh", %{input: 1_000_000}) == 3.0
    assert price("claude-haiku-4-5-20251001", %{output: 1_000_000}) == 5.0
  end

  @tag spec: "ontic.usage.prices"
  test "a prompt is long from the first token over the maker's limit" do
    assert Prices.band("gpt-6.3-astra", 272_000) == "short"
    assert Prices.band("gpt-6.3-astra", 272_001) == "long"
    assert Prices.band("grok-4.7", 200_000) == "long"
    assert Prices.band("claude-opus-5-5", 900_000) == nil
    assert Prices.band(nil, 900_000) == nil
  end

  @tag spec: "ontic.usage.prices"
  test "every maker names its page and day, and every model its maker and rates" do
    file = "priv/pricing.json" |> File.read!() |> Jason.decode!()

    for {_maker, source} <- file["makers"] do
      assert "https://" <> _ = source["page"]
      assert {:ok, _day} = Date.from_iso8601(source["checked"])
    end

    for {model, known} <- file["models"] do
      assert is_map_key(file["makers"], known["maker"]), model
      assert %{"standard" => %{"short" => _}} = known["tiers"]

      for {_tier, bands} <- known["tiers"],
          {_band, rates} <- bands,
          {_kind, usd} <- rates,
          do: assert(is_number(usd) and usd > 0, model)
    end
  end
end
