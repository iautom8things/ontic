defmodule Ontic.Repo.ShrinkTest do
  # Real files, since SQLite makes none smaller inside a test's transaction.
  use ExUnit.Case, async: true

  alias Ontic.Repo.Shrink

  @moduletag :ops
  @moduletag spec: "ontic.platform.sqlite_shrink"

  defmodule Repo do
    use Ontic.SqliteRepo
  end

  setup do
    path = Ontic.SqliteRepo.start!(Repo, ["CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"])
    fill(1..2000)
    stamp = Path.join(Path.dirname(path), "shrunk")
    opts = [stamp: stamp, quiet?: fn -> true end, disk_free: fn _paths -> 10 ** 12 end]
    {:ok, path: path, stamp: stamp, opts: opts}
  end

  defp fill(ids) do
    text = String.duplicate("harbor ", 300)

    for part <- Enum.chunk_every(ids, 500),
        do: Repo.insert_all("t", for(n <- part, do: %{id: n, v: text}))
  end

  defp empty!(share),
    do: Repo.query!("DELETE FROM t WHERE id % 100 < ?", [share], write: true)

  test "a file with much free space gets smaller and keeps its rows, once a week", c do
    empty!(60)
    assert {:ok, %{before: before, now: now}} = Shrink.run(Repo, c.opts)
    assert now < before / 2
    assert File.stat!(c.path).size == now
    assert File.stat!(c.path <> "-wal").size == 0
    assert %{rows: [[800]]} = Repo.query!("SELECT count(*) FROM t")
    assert %{rows: [["ok"]]} = Repo.query!("PRAGMA integrity_check")

    fill(3000..5000)
    Repo.query!("DELETE FROM t WHERE id >= 3000", [], write: true)
    assert Shrink.run(Repo, c.opts) == {:skipped, :lately}
    File.touch!(c.stamp, System.os_time(:second) - 8 * 86_400)
    assert {:ok, _sizes} = Shrink.run(Repo, c.opts)
  end

  test "it does nothing with little free space, while agents work or on a full disk", c do
    empty!(20)
    assert Shrink.run(Repo, c.opts) == {:skipped, :little_free}
    empty!(60)
    size = File.stat!(c.path).size
    busy = Keyword.put(c.opts, :quiet?, fn -> false end)
    assert Shrink.run(Repo, busy) == {:skipped, :busy}

    test = self()
    full = fn paths -> send(test, {:asked, paths}) && 2 * size - 1 end
    assert Shrink.run(Repo, Keyword.put(c.opts, :disk_free, full)) == {:skipped, :disk}
    assert_received {:asked, [folder, _temporary]}
    assert folder == Path.dirname(c.path)
    assert Shrink.run(Repo, Keyword.put(c.opts, :disk_free, fn _ -> nil end)) == {:skipped, :disk}
    refute File.exists?(c.stamp)
  end

  test "one that takes too long ends, and the file and its rows stay", c do
    # SQLite stops while it reads rows, and no more once it copies the new file over the old
    # one. Many small rows make the first long and the second short.
    many = """
    WITH RECURSIVE n(i) AS (SELECT 10000 UNION ALL SELECT i + 1 FROM n WHERE i < 2000000)
    INSERT INTO t SELECT i, 'x' FROM n
    """

    Repo.query!(many, [], write: true)
    Repo.query!("DELETE FROM t WHERE id < 1000000", [], write: true)

    ExUnit.CaptureLog.capture_log(fn ->
      assert {:error, why} = Shrink.run(Repo, Keyword.put(c.opts, :longest, 10))
      assert why =~ ~r/^\d+ MB, /
    end)

    # Not again in the same night, and again in the next one.
    assert Shrink.run(Repo, c.opts) == {:skipped, :lately}
    File.touch!(c.stamp, File.stat!(c.stamp, time: :posix).mtime - 12 * 3600)
    assert {:ok, _sizes} = Shrink.run(Repo, c.opts)
    assert {1, _} = Repo.insert_all("t", [%{id: 3_000_000, v: "after"}])
    assert %{rows: [["ok"]]} = Repo.query!("PRAGMA integrity_check")
  end
end
