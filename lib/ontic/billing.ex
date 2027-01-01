defmodule Ontic.Billing do
  @moduledoc """
  What a month cost the owner, plan by plan, and what one piece of it cost (ontic.billing).

  A month is a calendar month in UTC, so that it is the same one for every reader. Each entry of
  `Ontic.Usage.Entries` belongs to the plan of its login, and `Ontic.Billing.Month` sums the
  plan. `cost/2` is the one way from API prices to the owner's dollars.
  """
  import Ecto.Query
  import Ontic.Repo.Dialect, only: [one_of: 2]

  alias Ontic.Billing.{Month, Period, Plan, Reading}
  alias Ontic.Repo
  alias Ontic.Sessions.Turn
  alias Ontic.Usage.{Entries, Entry}

  @typedoc """
  The month of one plan. `state` is `:open` while the month runs, `:over` until its numbers are
  kept and `:final` from then on. `unpriced` counts the tokens with no known price.
  """
  @type row :: %{
          plan: Plan.t(),
          state: :open | :over | :final,
          facts: map(),
          sum: Month.t(),
          unpriced: non_neg_integer()
        }

  @typedoc "A month, with the use that no known plan pays for in `no_plan`."
  @type bill :: %{
          month: Date.t(),
          rows: [row()],
          no_plan: %{list: float(), unpriced: non_neg_integer()},
          logins: map()
        }

  @doc "The month that `date` is in."
  @spec month(Date.t(), DateTime.t()) :: bill()
  def month(date, now \\ DateTime.utc_now()) do
    month = Date.beginning_of_month(date)
    {from, to} = span = span(month)
    plans = Repo.all(from p in Plan, order_by: [p.name, p.id], preload: [:prices, :logins])
    periods = Map.new(Repo.all(from p in Period, where: p.month == ^month), &{&1.plan_id, &1})
    logins = for plan <- plans, login <- plan.logins, into: %{}, do: {who(login), plan.id}

    used = from |> Entries.sums_between(to) |> Enum.group_by(&logins[who(&1)])
    read = span |> readings() |> Enum.group_by(&logins[who(&1)])

    rows =
      for plan <- plans do
        entries = Map.get(used, plan.id, [])
        row(plan, periods[plan.id], entries, Map.get(read, plan.id, []), span, now)
      end

    %{month: month, rows: rows, no_plan: list(Map.get(used, nil, [])), logins: logins}
  end

  @doc "What `entry`, of the month of `bill`, cost the owner."
  @spec cost(bill(), Entry.t()) :: {:ok, float()} | :unknown
  def cost(bill, entry) do
    with id when is_binary(id) <- bill.logins[who(entry)],
         %{sum: %{rate: rate}} when is_number(rate) <- Enum.find(bill.rows, &(&1.plan.id == id)),
         {:ok, usd} <- Entries.price(entry) do
      {:ok, usd * rate}
    else
      _not_known -> :unknown
    end
  end

  @doc """
  Keeps the numbers of the month that `date` is in, for good, for each plan that has none kept
  yet. Later use and readings no longer change them, but an amount the owner enters still counts.
  """
  @spec close(Date.t(), DateTime.t()) :: :ok | {:error, :open}
  def close(date, now \\ DateTime.utc_now()) do
    bill = month(date, now)
    {_from, to} = span(bill.month)

    if DateTime.before?(now, to) do
      {:error, :open}
    else
      for %{state: :over, plan: plan, facts: facts} <- bill.rows do
        kept = [
          closed_at: now,
          fee_usd: facts.fee,
          extra_usd: facts.extra && facts.extra.usd,
          outside_usd: facts.extra && facts.extra.outside,
          list_usd: facts.list
        ]

        Repo.insert!(struct!(Period, [plan_id: plan.id, month: bill.month] ++ kept),
          conflict_target: [:plan_id, :month],
          on_conflict: [set: kept]
        )
      end

      :ok
    end
  end

  defp row(plan, %Period{closed_at: %DateTime{}} = kept, entries, _read, _span, _now) do
    extra = kept.extra_usd && %{usd: kept.extra_usd, outside: kept.outside_usd}

    row(plan, :final, list(entries).unpriced, %{
      billing: plan.billing,
      fee: kept.fee_usd,
      extra: extra,
      entered: kept.entered_usd,
      list: kept.list_usd,
      elapsed: 1.0
    })
  end

  defp row(plan, period, entries, read, {from, to} = span, now) do
    %{list: list, unpriced: unpriced} = list(entries)
    elapsed = DateTime.diff(now, from) / DateTime.diff(to, from)

    row(plan, if(DateTime.before?(now, to), do: :open, else: :over), unpriced, %{
      billing: plan.billing,
      fee: fee(plan, DateTime.to_date(from)),
      extra: extra(read, entries, span),
      entered: period && period.entered_usd,
      list: list,
      elapsed: elapsed |> max(0.0) |> min(1.0)
    })
  end

  defp row(plan, state, unpriced, facts),
    do: %{plan: plan, state: state, facts: facts, sum: Month.sum(facts), unpriced: unpriced}

  defp fee(plan, month) do
    plan.prices
    |> Enum.reject(&Date.after?(&1.from_month, month))
    |> Enum.max_by(& &1.from_month, Date, fn -> nil end)
    |> then(&(&1 && &1.usd))
  end

  defp list(entries) do
    Enum.reduce(entries, %{list: 0.0, unpriced: 0}, fn entry, sum ->
      case Entries.price(entry) do
        {:ok, usd} -> %{sum | list: sum.list + usd}
        :unknown -> %{sum | unpriced: sum.unpriced + Entries.tokens(entry)}
      end
    end)
  end

  # Nil when one login of the plan was used and did not say its extra use: a part is no sum.
  defp extra(read, entries, {from, _to} = span) do
    said = Enum.group_by(read, &who/1)
    all? = Enum.all?(entries, fn entry -> Enum.any?(read, &same?(entry, &1)) end)

    if said != %{} and all? do
      said
      |> Enum.map(fn {_who, [one | _] = readings} ->
        sessions = for entry <- entries, same?(entry, one), entry.session_id, do: entry.session_id

        readings
        |> Enum.map(&{&1.read_at, &1.extra_usd})
        |> Month.extra(turns(sessions, span), from)
      end)
      |> Enum.reduce(&Map.merge(&1, &2, fn _key, a, b -> a + b end))
    end
  end

  defp readings({from, to}) do
    Repo.all(
      from r in Reading,
        where: r.read_at >= ^from and r.read_at < ^to and not is_nil(r.extra_usd)
    )
  end

  defp turns(sessions, {from, to}) do
    sessions = Enum.uniq(sessions)

    Repo.all(
      from t in Turn,
        where: one_of(t.session_id, ^sessions),
        where: t.started_at < ^to and t.ended_at >= ^from,
        select: {t.started_at, t.ended_at}
    )
  end

  defp who(%{account_key: nil} = one), do: {to_string(one.harness), :profile, one.profile}
  defp who(one), do: {to_string(one.harness), :account, one.account_key}

  # Use from before Ontic kept the account names the profile alone.
  defp same?(%{account_key: nil} = entry, reading),
    do: {entry.harness, entry.profile} == {reading.harness, reading.profile}

  defp same?(entry, reading), do: who(entry) == who(reading)

  defp span(month) do
    {DateTime.new!(month, ~T[00:00:00.000000]),
     DateTime.new!(Date.shift(month, month: 1), ~T[00:00:00.000000])}
  end
end
