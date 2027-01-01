defmodule Ontic.Usage.Spend do
  @moduledoc """
  What a conversation used at API prices, with the helpers and workers it started
  (ontic.usage.spend), added up from `Ontic.Usage.Entries`.
  """
  import Ecto.Query
  import Ontic.Repo.Dialect, only: [one_of: 2]

  alias Ontic.{Repo, Stamp, Tokens}
  alias Ontic.Threads.Lineage
  alias Ontic.Usage.{Entries, Entry}

  # A conversation older than this many days shows its month, not all it ever used.
  @long 30

  @typedoc """
  `usd` is the price of the tokens that have one, and `unpriced` counts the others. `with` says
  whose use is in it beside its own, `away` how many on other machines are not, and `month?`
  that it starts with this month.
  """
  @type t :: %{
          usd: float(),
          unpriced: non_neg_integer(),
          with: :workers | :helpers | nil,
          away: %{workers: non_neg_integer(), helpers: non_neg_integer()},
          month?: boolean()
        }

  @doc """
  What the conversation `key` used, which began at `began`, or nil before its first turn with a
  price. `opts` are those of `Ontic.Threads.Lineage.family/2`.
  """
  @spec conversation(String.t(), DateTime.t() | nil, keyword()) :: t() | nil
  def conversation(key, began, opts \\ []) do
    month? = began != nil and DateTime.diff(DateTime.utc_now(), began, :day) > @long
    family = Lineage.family(key, opts)
    ids = family.own ++ family.helpers ++ family.workers

    with %{usd: usd} = sum when usd > 0 <- sum(ids, if(month?, do: month_start())) do
      away = Enum.frequencies_by(family.away, & &1.kind)
      away = %{workers: away[:worker] || 0, helpers: away[:helper] || 0}
      Map.merge(sum, %{with: started(family), away: away, month?: month?})
    else
      _nothing_priced -> nil
    end
  end

  defp started(%{workers: [_ | _]}), do: :workers
  defp started(%{helpers: [_ | _]}), do: :helpers
  defp started(_alone), do: nil

  # Midnight on their clock. The clocks can have changed since, so the offset is that day's.
  defp month_start do
    midnight = DateTime.new!(Date.beginning_of_month(Stamp.today()), ~T[00:00:00])
    there = Stamp.local(midnight)
    DateTime.add(midnight, -(there.utc_offset + there.std_offset))
  end

  @doc "The price of what `sessions` used since `since`, or ever with nil."
  @spec sum([Ecto.UUID.t()], DateTime.t() | nil) :: %{usd: float(), unpriced: non_neg_integer()}
  def sum(sessions, since \\ nil) do
    entries = from e in Entry, where: one_of(e.session_id, ^sessions)
    entries = if since, do: where(entries, [e], e.bucket_at >= ^since), else: entries

    for entry <- Repo.all(entries), reduce: %{usd: 0.0, unpriced: 0} do
      sum ->
        case Entries.price(entry) do
          {:ok, usd} -> %{sum | usd: sum.usd + usd}
          :unknown -> %{sum | unpriced: sum.unpriced + tokens(entry)}
        end
    end
  end

  defp tokens(entry), do: entry.input + entry.cache_read + entry.cache_write + entry.output

  @doc """
  Dollars as a page shows them: cents below $10 and whole dollars from there.

      iex> Enum.map([0.001, 1.239, 9.996, 1284.4], &Ontic.Usage.Spend.dollars/1)
      ["Under $0.01", "$1.24", "$10", "$1,284"]
  """
  @spec dollars(number()) :: String.t()
  def dollars(usd) when usd > 0 and usd < 0.005, do: "Under $0.01"
  def dollars(usd) when usd < 9.995, do: "$" <> :erlang.float_to_binary(usd / 1, decimals: 2)

  def dollars(usd),
    do: "$" <> (usd |> round() |> Integer.to_string() |> String.replace(~r/\B(?=(\d{3})+$)/, ","))

  @doc "What a sum leaves out, in small words, or nil when it has all of it."
  @spec left_out(t()) :: String.t() | nil
  def left_out(%{unpriced: unpriced, away: away}) do
    tokens = if unpriced > 0, do: "#{Tokens.short(unpriced)} tokens have no known price."

    case Enum.join([tokens | elsewhere(away)], " ") |> String.trim() do
      "" -> nil
      words -> words
    end
  end

  defp elsewhere(%{workers: workers, helpers: helpers}) do
    names = for {n, one} <- [{helpers, "helper"}, {workers, "worker"}], n > 0, do: count(n, one)
    place = if workers + helpers == 1, do: "another machine", else: "other machines"
    if names == [], do: [], else: ["Without #{Enum.join(names, " and ")} on #{place}."]
  end

  defp count(1, one), do: "1 " <> one
  defp count(n, one), do: "#{n} #{one}s"
end
