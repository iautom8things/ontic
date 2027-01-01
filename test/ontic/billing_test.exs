defmodule Ontic.BillingTest do
  use Ontic.DataCase, async: true

  @moduletag :web_platform

  alias Ontic.{Agents, Billing}
  alias Ontic.Billing.{Login, Period, Plan, Price, Reading}
  alias Ontic.Sessions.{Session, Turn}
  alias Ontic.Usage.Entry

  @march ~D[2027-03-01]
  @after_march ~U[2027-04-02 00:00:00.000000Z]

  defp plan!(attrs, prices, logins) do
    plan = Repo.insert!(struct!(%Plan{billing: :flat, domain: :work, name: "Plan"}, attrs))

    for {month, usd} <- prices,
        do: Repo.insert!(%Price{plan_id: plan.id, from_month: month, usd: usd})

    for login <- logins, do: Repo.insert!(struct!(%Login{plan_id: plan.id}, login))
    plan
  end

  defp session! do
    pm = Agents.get("triage-pm")

    Repo.insert!(%Session{
      agent_id: pm.id,
      agent_version_id: Agents.current_version(pm).id,
      kind: :chat,
      harness: :claude,
      profile: "work",
      domain: :work,
      status: :running
    })
  end

  defp used!(usd, at, attrs \\ []) do
    row = %Entry{
      id: Ecto.UUID.generate(),
      bucket_at: at,
      harness: "claude",
      profile: "work",
      account_key: "a",
      reported_usd: usd
    }

    Repo.insert!(struct!(row, attrs))
  end

  defp read!(usd, at, attrs \\ []) do
    row = %Reading{
      harness: "claude",
      profile: "work",
      account_key: "a",
      extra_usd: usd,
      read_at: at
    }

    Repo.insert!(struct!(row, attrs))
  end

  defp row(bill, plan), do: Enum.find(bill.rows, &(&1.plan.id == plan.id))

  @tag spec: "ontic.billing.cost"
  test "an entry goes to the plan of its account, or of its profile when it names none" do
    login = %{harness: "claude", account_key: "a"}
    plan = plan!(%{}, [{~D[2027-01-01], 50.0}, {~D[2027-04-01], 80.0}], [login])
    key = plan!(%{billing: :metered}, [], [%{harness: "grok", profile: "work"}])

    used = used!(200.0, ~U[2027-03-31 23:45:00.000000Z])
    other = used!(7.0, ~U[2027-03-10 10:00:00.000000Z], account_key: "b")
    grok = used!(3.0, ~U[2027-03-10 10:00:00.000000Z], harness: "grok", account_key: nil)
    used!(1000.0, ~U[2027-04-01 00:00:00.000000Z])
    read!(0.0, ~U[2027-03-31 20:00:00.000000Z])

    bill = Billing.month(~D[2027-03-20], @after_march)
    assert %{state: :over, sum: %{fee: 50.0, list: 200.0, rate: 0.25}} = row(bill, plan)
    assert %{sum: %{source: :list, cost: 3.0}} = row(bill, key)
    assert bill.no_plan == %{list: 7.0, unpriced: 0}

    assert Billing.cost(bill, used) == {:ok, 50.0}
    assert Billing.cost(bill, grok) == {:ok, 3.0}
    assert Billing.cost(bill, other) == :unknown

    tokens = used!(nil, ~U[2027-03-10 10:00:00.000000Z], model: "nobody-knows", input: 9)
    assert Billing.cost(bill, tokens) == :unknown
    assert row(Billing.month(@march, @after_march), plan).unpriced == 9
  end

  @tag spec: "ontic.billing.outside"
  test "extra use is known when every login that was used said it, and its turns tell it apart" do
    logins = for key <- ["a", "b"], do: %{harness: "claude", account_key: key}
    plan = plan!(%{}, [{@march, 10.0}], logins)
    session = session!()

    Repo.insert!(%Turn{
      session_id: session.id,
      seq: 1,
      by: :owner,
      started_at: ~U[2027-03-10 08:00:00.000000Z],
      ended_at: ~U[2027-03-10 12:00:00.000000Z]
    })

    used!(100.0, ~U[2027-03-10 12:00:00.000000Z], session_id: session.id)
    sum = fn -> row(Billing.month(@march, @after_march), plan).sum end

    # How full the week is says nothing in dollars.
    read!(nil, ~U[2027-03-10 09:00:00.000000Z], week_percent: 100.0)
    assert %{source: :unknown, cost: nil} = sum.()

    read!(4.0, ~U[2027-03-10 10:00:00.000000Z])
    read!(9.0, ~U[2027-03-20 10:00:00.000000Z])
    assert %{extra: 9.0, outside: +0.0, cost: 19.0} = sum.()

    read!(11.0, ~U[2027-03-25 10:00:00.000000Z])
    assert %{extra: 11.0, outside: 2.0, cost: 19.0} = sum.()

    used!(1.0, ~U[2027-03-12 12:00:00.000000Z], account_key: "b")
    assert %{source: :unknown} = sum.()
  end

  @tag spec: "ontic.billing.final"
  test "a closed month keeps its numbers, and an amount entered later still counts" do
    login = %{harness: "antigravity", profile: "default"}
    plan = plan!(%{}, [{@march, 20.0}], [login])
    used = &used!(&1, ~U[2027-03-05 00:00:00.000000Z], [account_key: nil] ++ Map.to_list(login))
    entry = used.(50.0)

    assert :ok = Billing.close_due(~U[2027-03-31 23:59:59Z])
    refute Repo.get_by(Period, plan_id: plan.id)
    assert :ok = Billing.close_due(@after_march)
    used.(950.0)
    assert :ok = Billing.close_due(@after_march)

    bill = Billing.month(@march, @after_march)
    assert %{state: :final, sum: %{source: :unknown, list: 50.0}} = row(bill, plan)
    assert Billing.cost(bill, entry) == :unknown

    Period
    |> Repo.get_by!(plan_id: plan.id)
    |> Ecto.Changeset.change(entered_usd: 25.0)
    |> Repo.update!()

    bill = Billing.month(@march, @after_march)
    assert %{state: :final, sum: %{source: :entered, extra: 5.0, rate: 0.5}} = row(bill, plan)
    assert Billing.cost(bill, entry) == {:ok, 25.0}
  end

  @tag spec: "ontic.billing.closing"
  test "every month that is over closes once, from the first price on" do
    plan = plan!(%{}, [{~D[2027-01-01], 20.0}], [])
    plan!(%{last_month: ~D[2027-01-01]}, [{~D[2027-01-01], 9.0}], [])
    closed = from p in Period, where: p.plan_id == ^plan.id, order_by: p.month

    assert :ok = Billing.close_due(@after_march)

    assert [~D[2027-01-01], ~D[2027-02-01], ~D[2027-03-01]] =
             Repo.all(select(closed, [p], p.month))

    assert Repo.aggregate(Period, :count) == 4

    assert :ok = Billing.close_due(~U[2027-04-09 00:00:00.000000Z])

    assert [@after_march] =
             Repo.all(closed |> exclude(:order_by) |> select([p], p.closed_at) |> distinct(true))
  end

  @tag spec: "ontic.billing.ended"
  test "a plan with a closed month ends, and one without is deleted" do
    login = %{harness: "claude", account_key: "a"}
    plan = plan!(%{}, [{@march, 20.0}], [login])
    Billing.close_due(@after_march)

    assert Billing.remove(plan, @after_march) == :ended
    assert %{state: :final} = row(Billing.month(@march, @after_march), plan)
    assert row(Billing.month(~D[2027-04-01], @after_march), plan)

    used!(5.0, ~U[2027-05-02 00:00:00.000000Z])
    may = Billing.month(~D[2027-05-01], ~U[2027-05-03 00:00:00.000000Z])
    assert %{rows: [], no_plan: %{list: 5.0}} = may

    assert Billing.remove(plan!(%{}, [], []), @after_march) == :deleted
  end

  @tag spec: "ontic.billing.readings"
  test "a reading is kept once for each account, and only when it is newer" do
    profile = fn name, key, at, detail ->
      week = %{window: "7d", limit: "default", state: :ok, used: 40, detail: ""}
      credit = %{window: "monthly", limit: "extra credits", state: :ok, used: 1, detail: detail}
      base = %{harness: :claude, error: nil, fetched_at: at, windows: [week], extra: [credit]}
      Map.merge(base, %{profile: name, key: key})
    end

    record = fn profiles ->
      :ok = Billing.record([%{harness: :claude, error: nil, profiles: profiles}])

      Repo.all(
        from r in Reading, order_by: [r.read_at, r.extra_usd], select: {r.profile, r.extra_usd}
      )
    end

    at = ~U[2027-03-05 10:00:00Z]
    first = profile.("work", "a", at, "$4.50/$50.00")
    assert record.([first, %{first | profile: "default"}]) == [{"work", 4.5}]
    assert record.([first, %{first | fetched_at: DateTime.add(at, -60)}]) == [{"work", 4.5}]

    later = profile.("work", "a", DateTime.add(at, 3600), "$6.00/$50.00")
    failed = %{later | key: "b", error: "No limits reported"}
    assert record.([later, failed]) == [{"work", 4.5}, {"work", 6.0}]
    assert [%{week_percent: 40.0}, _] = Repo.all(Reading)
  end

  @tag spec: "ontic.billing.rows"
  test "a login has one plan, and the tables leave no history" do
    login = %{harness: "claude", account_key: "a"}
    plan!(%{}, [], [login, %{harness: "claude", profile: "work"}])
    assert_raise Ecto.ConstraintError, fn -> plan!(%{}, [], [login]) end

    audited = Ontic.Ledger.Triggers.audited()

    for table <-
          ~w(billing_plans billing_plan_prices billing_plan_logins billing_periods usage_readings),
        do: refute(is_map_key(audited, table))
  end
end
