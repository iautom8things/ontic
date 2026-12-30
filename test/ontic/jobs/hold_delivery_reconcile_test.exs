defmodule Ontic.Jobs.HoldDeliveryReconcileTest do
  # How often Ontic asks what became of an approved message that has no receipt.
  use Ontic.DataCase, async: true
  use Oban.Testing, repo: Ontic.Repo

  import Ecto.Query, only: [from: 2]
  import Ontic.ToolsHelpers, only: [seed!: 0, session!: 2, ctx: 1]

  alias Ontic.Holds.{Delivery, Hold}
  alias Ontic.Jobs.HoldDeliveryReconcile
  alias Ontic.{Repo, Tools}

  @moduletag :holds
  @moduletag spec: "ontic.outbox.local_delivery"

  setup do
    %{ctx: ctx(session!(seed!().pm, %{}))}
  end

  defp approved!(ctx, at) do
    args = %{"kind" => "slack_message", "body" => "hello", "to" => "C123"}
    {:ok, %{hold: ref}} = Tools.call(ctx, "outbox.draft", args)
    hold = Repo.get_by!(Hold, ref: ref)

    {:ok, _} =
      Ontic.Ledger.transact(:owner, "test.approve_hold", fn _change ->
        Repo.update_all(from(h in Hold, where: h.id == ^hold.id), set: [status: :approved])
        {:ok, Repo.insert!(%Delivery{hold_id: hold.id, inserted_at: at})}
      end)
  end

  test "the pauses grow from a minute to ten, a new message starts them again, and they never end",
       %{ctx: ctx} do
    at = ~U[2026-12-01 09:00:00.000000Z]
    after_ = &HoldDeliveryReconcile.pause(DateTime.add(at, &1))

    assert after_.(0) == nil
    approved!(ctx, at)

    assert for(s <- [0, 60, 120, 1800, 7200, 30 * 86_400], do: after_.(s)) ==
             [60, 60, 120, 600, 600, 600]

    approved!(ctx, DateTime.add(at, 7000))
    assert after_.(7200) == 200
  end

  test "one pass waits, and one that is asked for soon comes sooner" do
    waits = fn ->
      assert [%{scheduled_at: at}] = all_enqueued(worker: HoldDeliveryReconcile)
      DateTime.diff(at, DateTime.utc_now())
    end

    {:ok, _} = HoldDeliveryReconcile.schedule(3600)
    assert waits.() > 3000
    {:ok, _} = HoldDeliveryReconcile.schedule(15)
    assert waits.() <= 15
    {:ok, _} = HoldDeliveryReconcile.schedule(3000)
    {:ok, _} = HoldDeliveryReconcile.schedule()
    assert waits.() <= 0
  end

  test "a pass plans the next one, and leaves one that comes sooner", %{ctx: ctx} do
    approved!(ctx, DateTime.add(DateTime.utc_now(), -2, :day))
    assert :ok = perform_job(HoldDeliveryReconcile, %{})
    assert [%{scheduled_at: at}] = all_enqueued(worker: HoldDeliveryReconcile)
    assert DateTime.diff(at, DateTime.utc_now()) in 590..600

    {:ok, _} = HoldDeliveryReconcile.schedule(15)
    assert :ok = perform_job(HoldDeliveryReconcile, %{})
    assert [%{scheduled_at: at}] = all_enqueued(worker: HoldDeliveryReconcile)
    assert DateTime.diff(at, DateTime.utc_now()) <= 15
  end
end
