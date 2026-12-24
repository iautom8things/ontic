defmodule Ontic.Ops.SlowTransactionTest do
  # async: false -- puts Logger's level for Ontic.Repo, which every test shares.
  use Ontic.DataCase, async: false

  @moduletag :ops

  import ExUnit.CaptureLog

  alias Ontic.Ledger

  @moduletag spec: "ontic.platform.slow_transactions"

  setup do
    Logger.put_module_level(Repo, :info)
    on_exit(fn -> Logger.delete_module_level(Repo) end)
    # Every transaction counts as slow, so no test has to wait.
    Ontic.TestEnv.put(:slow_transaction_ms, 0)
  end

  defp tail_call, do: Repo.transaction(fn -> :done end)
  defp takes_repo, do: Repo.transact(fn repo -> {:ok, repo} end)
  defp ledger_call, do: Ledger.transact({:system, "test"}, "test", fn _change -> {:ok, :done} end)
  defp rolls_back, do: Repo.transaction(fn -> Repo.rollback(:no) end)
  defp raises, do: Repo.transaction(fn -> raise "boom" end)

  defp nested do
    Repo.transaction(fn ->
      tail_call()
      :outer
    end)
  end

  # Not a tail call, so this function stays on the stack.
  defp caller do
    result = tail_call()
    {:called, result}
  end

  defp lines(fun) do
    capture_log(fun) |> String.split("\n") |> Enum.filter(&(&1 =~ "slow transaction: "))
  end

  test "a transaction opened as a function's last call names that function" do
    assert [line] = lines(fn -> assert tail_call() == {:ok, :done} end)
    assert line =~ ~r/slow transaction: \d+ ms in anonymous fn\/0 in .*\.tail_call\/0/

    assert [line] = lines(fn -> assert takes_repo() == {:ok, Repo} end)
    assert line =~ "takes_repo/0"

    assert [line] = lines(fn -> assert {:ok, {_change, :done}} = ledger_call() end)
    assert line =~ "ledger_call/0"
  end

  test "the callers follow, without the Repo's own frames" do
    assert [line] = lines(fn -> assert caller() == {:called, {:ok, :done}} end)
    assert [_, callers] = String.split(line, ", called from ")
    assert callers =~ "caller/0"
    refute callers =~ "Ontic.Repo."
  end

  test "a rollback and a raise are timed and keep their result" do
    assert [line] = lines(fn -> assert rolls_back() == {:error, :no} end)
    assert line =~ "rolls_back/0"

    assert [line] = lines(fn -> assert_raise RuntimeError, "boom", &raises/0 end)
    assert line =~ "raises/0"
  end

  test "a nested transaction logs only the outer one" do
    assert [line] = lines(fn -> assert nested() == {:ok, :outer} end)
    assert line =~ "nested/0"
  end

  test "a transaction under the limit logs nothing" do
    Ontic.TestEnv.put(:slow_transaction_ms, 60_000)
    assert lines(fn -> assert tail_call() == {:ok, :done} end) == []
  end

  test "an Ecto.Multi still runs" do
    multi = Ecto.Multi.run(Ecto.Multi.new(), :step, fn _repo, _ -> {:ok, 1} end)
    assert Repo.transact(multi) == {:ok, %{step: 1}}
  end
end
