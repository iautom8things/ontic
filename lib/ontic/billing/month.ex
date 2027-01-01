defmodule Ontic.Billing.Month do
  @moduledoc """
  What one plan costs the owner in one calendar month, and how much of it falls on the use
  Ontic counted (ontic.billing.month). It reads nothing: `Ontic.Billing` hands it the numbers.

  A plan with a fee is a pool, the fee and the extra use. The use Ontic counted takes from the
  pool what it is worth at API prices and never more, so no piece of work costs more than its API
  price. What is left of the pool is `unused`. Extra use that Ontic did not see is `outside`. So

      fee_so_far + extra == cost + unused + outside

  Use that is billed by the token has no such limit: it costs its API price, or what the owner
  entered for the month.

  What is not known stays nil. A percentage of a limit never becomes dollars.
  """

  # A turn's extra use can show on the account this much later.
  @late 15 * 60

  @enforce_keys [:source, :list]
  defstruct [
    :source,
    :list,
    :fee,
    :fee_so_far,
    :extra,
    :rate,
    :cost,
    :unused,
    :outside,
    :total
  ]

  @typedoc """
  `measured`: the login said its extra use. `entered`: the owner entered what the month cost.
  `list`: billed by the token, at API prices. `unknown`: the fee or the extra use is not known.
  """
  @type source :: :measured | :entered | :list | :unknown

  @typedoc """
  `list` is the counted use at API prices, and `cost` what it cost the owner: `rate` times as
  much. `total` is the whole month.
  """
  @type t :: %__MODULE__{
          source: source(),
          list: float(),
          fee: float() | nil,
          fee_so_far: float() | nil,
          extra: float() | nil,
          rate: float() | nil,
          cost: float() | nil,
          unused: float() | nil,
          outside: float() | nil,
          total: float() | nil
        }

  @typedoc "Extra use in dollars, and the part of it from times Ontic counted nothing in."
  @type extra :: %{usd: float(), outside: float()}

  @doc """
  The month of a plan. `facts` are `billing` (`:flat` or `:metered`), `fee` for a whole month,
  `extra` (`t:extra/0`) and `entered`, what the owner entered for the whole month, each nil when
  not known, `list`, and `elapsed`, how much of the month is over, from 0 to 1.
  """
  @spec sum(map()) :: t()
  def sum(%{billing: :metered, entered: nil, list: list}),
    do: %__MODULE__{source: :list, list: list, rate: 1.0, cost: list, outside: 0.0, total: list}

  def sum(%{billing: :metered, entered: entered, list: list}) when list > 0 do
    %__MODULE__{
      source: :entered,
      list: list,
      rate: entered / list,
      cost: entered,
      outside: 0.0,
      total: entered
    }
  end

  def sum(%{billing: :metered, entered: entered, list: list}),
    do: %__MODULE__{source: :entered, list: list, cost: 0.0, outside: entered, total: entered}

  # An entered amount is the whole bill, so the fee in it is not split by the day. Without a
  # known fee all of it counts as one.
  def sum(%{billing: :flat, entered: entered} = facts) when is_number(entered) do
    fee = min(facts.fee || entered, entered)
    outside = if facts.extra, do: facts.extra.outside, else: 0.0
    pool(:entered, facts, fee, %{usd: entered - fee, outside: outside})
  end

  def sum(%{billing: :flat, fee: fee, extra: %{} = extra} = facts) when is_number(fee),
    do: pool(:measured, facts, fee * facts.elapsed, extra)

  def sum(%{billing: :flat, fee: fee, extra: extra} = facts) do
    %__MODULE__{
      source: :unknown,
      list: facts.list,
      fee: fee,
      fee_so_far: fee && fee * facts.elapsed,
      extra: extra && extra.usd
    }
  end

  defp pool(source, %{list: list} = facts, fee, extra) do
    seen = extra.usd |> Kernel.-(extra.outside) |> max(0.0) |> min(list)
    pool = fee + seen
    cost = min(pool, list)

    %__MODULE__{
      source: source,
      list: list,
      fee: facts.fee,
      fee_so_far: fee,
      extra: extra.usd,
      rate: if(list > 0, do: cost / list),
      cost: cost,
      unused: pool - cost,
      outside: extra.usd - seen,
      total: fee + extra.usd
    }
  end

  @doc """
  The extra use of one login from its `readings`, `{at, usd}`, each the dollars since the month
  began at `start`, or nil without one. A rise between two readings is outside Ontic when no span
  of `worked`, `{from, to}`, touches the time between them.
  """
  @spec extra([{DateTime.t(), float()}], [{DateTime.t(), DateTime.t()}], DateTime.t()) ::
          extra() | nil
  def extra([], _worked, _start), do: nil

  def extra(readings, worked, start) do
    readings = Enum.sort_by(readings, &elem(&1, 0), DateTime)
    {_at, usd} = List.last(readings)

    outside =
      [{start, 0.0} | readings]
      |> Enum.zip(readings)
      |> Enum.filter(fn {{from, was}, {to, is}} -> is > was and not worked?(worked, from, to) end)
      |> Enum.reduce(0.0, fn {{_from, was}, {_to, is}}, sum -> sum + is - was end)

    %{usd: usd, outside: min(outside, usd)}
  end

  defp worked?(worked, from, to) do
    Enum.any?(worked, fn {began, ended} ->
      DateTime.before?(began, to) and DateTime.after?(DateTime.add(ended, @late), from)
    end)
  end
end
