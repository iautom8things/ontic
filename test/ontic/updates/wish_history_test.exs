defmodule Ontic.Updates.WishHistoryTest do
  use Ontic.DataCase, async: true

  import Ecto.Query, only: [from: 2]

  alias Ontic.Ledger.Change
  alias Ontic.Repo
  alias Ontic.Updates.Wish

  @moduletag :ops
  @moduletag spec: "ontic.web.shell.req.update_everywhere"

  test "history keeps each tap and none of the steps" do
    before = Repo.all(from c in Change, select: c.id)
    {:ok, wish} = Wish.put(:owner, nil, %{version: "0.2.51", machines: %{"annex" => %{}}})

    for stage <- ["next", "updating"] do
      machines = %{"annex" => %{"stage" => stage}}
      {:ok, moved} = Wish.update({:system, :updates}, wish, %{machines: machines})
      assert Wish.open().machines == moved.machines
    end

    {:ok, _wish} = Wish.update(:owner, Wish.open(), %{asked_by: nil})
    {:ok, _ended} = Wish.finish(Wish.open())
    assert Wish.open() == nil

    said =
      Repo.all(from c in Change, where: c.id not in ^before, order_by: c.at, select: c.reason)

    assert said == ["Update every machine to 0.2.51", "Go on with the update to 0.2.51"]
    refute Repo.exists?(from r in "change_rows", where: r.table_name == "update_wishes")
  end
end
