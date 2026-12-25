defmodule Ontic.Ledger.AfterCommitTest do
  use Ontic.DataCase, async: true

  @moduletag :ledger

  import ExUnit.CaptureLog

  alias Ontic.Ledger
  alias Ontic.Ledger.Listener

  setup do
    Ontic.TestEnv.put(:change_listener, self())
  end

  defp change!(opts \\ []) do
    {:ok, {change, _}} =
      Ledger.transact({:system, :fixture}, "fixture", fn _ -> {:ok, nil} end, opts)

    change.id
  end

  @tag spec: "ontic.ledger.broadcast_only_after_commit"
  test "a committed change is sent once, joined writes included" do
    {:ok, {change, _}} =
      Ledger.transact({:system, :fixture}, "outer", fn change ->
        change!(within: change)
        refute_received {:change, _}
        {:ok, nil}
      end)

    id = change.id
    assert_received {:change, ^id}
    refute_received {:change, _}
  end

  @tag spec: "ontic.ledger.broadcast_only_after_commit"
  test "a nested commit waits for the outer one, and messages keep their order" do
    {:ok, ids} =
      Repo.transaction(fn ->
        ids = [change!(), change!()]
        refute_received {:change, _}
        ids
      end)

    assert {:messages, for(id <- ids, do: {:change, id})} == Process.info(self(), :messages)
  end

  @tag spec: "ontic.ledger.broadcast_only_after_commit"
  test "a rollback or a raise sends nothing, then or with the next commit" do
    assert {:error, :no} =
             Repo.transaction(fn ->
               change!()
               Repo.rollback(:no)
             end)

    assert_raise RuntimeError, "boom", fn ->
      Repo.transaction(fn ->
        change!()
        raise "boom"
      end)
    end

    id = change!()
    assert {:messages, [{:change, id}]} == Process.info(self(), :messages)
  end

  test "a message outside a transaction goes at once" do
    assert :ok = Repo.after_commit(:now)
    assert_received :now
  end

  @tag spec: "ontic.ledger.notice_failure_contained"
  test "a failed send is logged, the caller keeps its result and the next commit still sends" do
    Ontic.TestEnv.put(:change_listener, :no_such_listener)
    assert capture_log(fn -> change!() end) =~ "after commit: could not send"

    Ontic.TestEnv.put(:change_listener, self())
    id = change!()
    assert_received {:change, ^id}
  end

  @tag spec: "ontic.ledger.notice_failure_contained"
  test "a message that raises in the listener is logged and tried again, not fatal" do
    message = {:change, "not a uuid"}

    assert capture_log(fn -> assert {:noreply, %{}} = Listener.handle_info(message, %{}) end) =~
             "trying {:change, \"not a uuid\"} again"

    assert_receive {:retry, ^message}
    assert_raise Ecto.Query.CastError, fn -> Listener.handle_info({:retry, message}, %{}) end
  end
end
