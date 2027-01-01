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

    assert {:error, :open} = Billing.close(@march, ~U[2027-03-31 23:59:59Z])
    assert :ok = Billing.close(@march, @after_march)
    used.(950.0)
    assert :ok = Billing.close(@march, @after_march)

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
