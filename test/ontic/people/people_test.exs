defmodule Ontic.PeopleTest do
  use Ontic.DataCase, async: true

  @moduletag :ontology

  alias Ontic.{Ledger, People}
  alias Ontic.People.Account

  @tag spec: "ontic.people.req.accounts_keyed"
  test "Slack accounts with no workspace are unique and record only new observation bounds" do
    assert Account.slack_system("W0ZURI0001") == :slack_user

    t1 = ~U[2026-12-01 00:00:00.000000Z]
    t2 = ~U[2026-12-02 00:00:00.000000Z]

    assert %Account{system: :slack_user, id: id, workspace: nil, is_bot: false} =
             observe!("U0ZURI0001", t2)

    assert %Account{id: ^id, first_seen: ^t1, last_seen: ^t2} = observe!("U0ZURI0001", t1)
    assert Repo.aggregate(Account, :count) == 1

    changes = account_changes()
    assert %Account{id: ^id} = observe!("U0ZURI0001", t2)
    assert observe!("zuri", t2) == nil
    assert account_changes() == changes
    assert %Account{system: :slack_bot, is_bot: true} = observe!("B0BOT00001", t2)

    assert {:ok, _} =
             Ledger.transact({:system, :test}, "Checked account uniqueness", fn _ ->
               error =
                 assert_raise Postgrex.Error, fn ->
                   Repo.insert_all(
                     Account,
                     [
                       %{
                         id: Ecto.UUID.generate(version: 7),
                         system: :slack_user,
                         external_id: "U0ZURI0001",
                         first_seen: t1,
                         last_seen: t2,
                         inserted_at: t2,
                         updated_at: t2
                       }
                     ],
                     mode: :savepoint
                   )
                 end

               assert error.postgres.code == :unique_violation
               {:ok, :checked}
             end)
  end

  defp observe!(raw, time) do
    {:ok, {_change, account}} =
      Ledger.transact({:system, :test}, "Observed a Slack author", fn _ ->
        {:ok, People.observe_slack!(raw, time)}
      end)

    account
  end

  defp account_changes do
    Repo.aggregate(from(r in "change_rows", where: r.table_name == "accounts"), :count)
  end
end
