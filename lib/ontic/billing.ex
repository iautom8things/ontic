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
  alias Ontic.Usage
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
    plans = Enum.filter(plans, &counts?(&1, month))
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
  Keeps what each login of `measured` (`Ontic.Logins.windows/1`) said, each account once and only
  when it is newer than what is kept.
  """
  @spec record([map()]) :: :ok
  def record(measured) do
    for(
      %{profiles: profiles} <- measured,
      %{error: nil} = profile <- profiles,
      do: reading(profile)
    )
    |> Enum.filter(&(&1.read_at && (&1.extra_usd || &1.week_percent)))
    |> Enum.uniq_by(&who/1)
    |> Enum.reject(&kept?/1)
    |> Enum.each(&Repo.insert!/1)
  end

  defp reading(profile) do
    %Reading{
      harness: to_string(profile.harness),
      account_key: profile[:key],
      profile: profile.profile,
      read_at: profile.fetched_at && DateTime.add(profile.fetched_at, 0, :microsecond),
      extra_usd: Usage.extra_usd(profile),
      week_percent:
        Enum.find_value(profile.windows, &(&1.window == "7d" && &1.used && &1.used / 1))
    }
  end

  defp kept?(%Reading{account_key: key} = new) do
    same = from r in Reading, where: r.harness == ^new.harness and r.read_at >= ^new.read_at

    Repo.exists?(
      if key,
        do: where(same, [r], r.account_key == ^key),
        else: where(same, [r], is_nil(r.account_key) and r.profile == ^new.profile)
    )
  end

  @doc """
  Keeps the numbers of every month that is over, for good, for each plan that has none kept yet.
  Later use and readings no longer change them, but an amount the owner enters still counts.
  """
  @spec close_due(DateTime.t()) :: :ok
  def close_due(now \\ DateTime.utc_now()) do
    running = now |> DateTime.to_date() |> Date.beginning_of_month()
    closed = from p in Period, where: not is_nil(p.closed_at), select: {p.plan_id, p.month}
    closed = MapSet.new(Repo.all(closed))

    due =
      for plan <- Repo.all(from p in Plan, preload: :prices),
          month <- months(first_month(plan), running),
          Date.before?(month, running) and counts?(plan, month),
          {plan.id, month} not in closed,
          do: {month, plan.id}

    for {month, ids} <- Enum.group_by(due, &elem(&1, 0), &elem(&1, 1)),
        row <- month(month, now).rows,
        row.plan.id in ids,
        do: close!(row, month, now)

    :ok
  end

  defp first_month(%{prices: []} = plan),
    do: plan.inserted_at |> DateTime.to_date() |> Date.beginning_of_month()

  defp first_month(plan), do: plan.prices |> Enum.map(& &1.from_month) |> Enum.min(Date)

  defp months(from, to) do
    from
    |> Stream.iterate(&Date.shift(&1, month: 1))
    |> Enum.take_while(&(not Date.after?(&1, to)))
  end

  defp close!(%{plan: plan, facts: facts}, month, now) do
    kept = [
      closed_at: now,
      fee_usd: facts.fee,
      extra_usd: facts.extra && facts.extra.usd,
      outside_usd: facts.extra && facts.extra.outside,
      list_usd: facts.list,
      updated_at: now
    ]

    Repo.insert!(struct!(Period, [plan_id: plan.id, month: month] ++ kept),
      conflict_target: [:plan_id, :month],
      on_conflict: [set: kept]
    )
  end

  @doc """
  Takes `plan` away. One with a month that is closed or has an entered amount ends with the
  month of `now` instead, so its months stay.
  """
  @spec remove(Plan.t(), DateTime.t()) :: :ended | :deleted
  def remove(%Plan{} = plan, now \\ DateTime.utc_now()) do
    {:ok, done} =
      Repo.transaction(fn ->
        if Repo.exists?(from p in Period, where: p.plan_id == ^plan.id) do
          month = now |> DateTime.to_date() |> Date.beginning_of_month()
          plan |> Ecto.Changeset.change(last_month: month) |> Repo.update!()
          :ended
        else
          Repo.delete!(plan)
          :deleted
        end
      end)

    done
  end

  defp counts?(%{last_month: nil}, _month), do: true
  defp counts?(%{last_month: last}, month), do: not Date.after?(month, last)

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
