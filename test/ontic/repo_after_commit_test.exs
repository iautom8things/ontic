defmodule Ontic.RepoAfterCommitTest do
  use Ontic.DataCase, async: true

  @moduletag :ops
  @moduletag spec: "ontic.platform.after_commit"

  import ExUnit.CaptureLog

  defp later(word), do: Repo.after_commit(fn -> send(self(), {word, Repo.in_transaction?()}) end)

  test "it runs at once with no transaction open" do
    assert later(:now) == :ok
    assert_received {:now, false}
  end

  test "it waits for the outermost commit, in order, and leaves nothing behind" do
    assert {:ok, :done} =
             Repo.transaction(fn ->
               later(:first)
               {:ok, _} = Repo.transact(fn -> {:ok, later(:second)} end)
               refute_received {_word, _open}
               :done
             end)

    assert {:messages, [first: false, second: false]} = Process.info(self(), :messages)

    assert {:ok, :next} = Repo.transaction(fn -> :next end)
    assert {:messages, [_, _]} = Process.info(self(), :messages)
  end

  test "a rollback or a raise drops it" do
    assert {:error, :no} =
             Repo.transaction(fn ->
               later(:lost)
               Repo.rollback(:no)
             end)

    assert_raise RuntimeError, fn ->
      Repo.transaction(fn ->
        later(:lost)
        raise "boom"
      end)
    end

    assert {:ok, _} = Repo.transaction(fn -> :next end)
    refute_received {:lost, _open}
  end

  test "one that raises is logged, and the commit and the rest stand" do
    log =
      capture_log(fn ->
        assert {:ok, :saved} =
                 Repo.transaction(fn ->
                   Repo.after_commit(fn -> raise "late boom" end)
                   later(:rest)
                   :saved
                 end)
      end)

    assert log =~ "late boom"
    assert_received {:rest, false}
  end
end
