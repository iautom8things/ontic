defmodule Ontic.Repo.FlushTest do
  # What was committed is on the disk before another machine hears that it is kept.
  use ExUnit.Case, async: true

  @moduletag :ledger
  @moduletag spec: "ontic.platform.copy_receipts"

  alias Ontic.Repo.Dialect

  defmodule Files do
    def config, do: [database: Process.get(:database)]
  end

  @tag :tmp_dir
  test "a log that is gone is fine, and a database that is not there is not", %{tmp_dir: dir} do
    Process.put(:database, Path.join(dir, "ontic.db"))
    assert_raise MatchError, fn -> Dialect.flush!(Files, :sqlite) end

    File.write!(Path.join(dir, "ontic.db"), "")
    assert Dialect.flush!(Files, :sqlite) == :ok
    File.write!(Path.join(dir, "ontic.db-wal"), "a commit")
    assert Dialect.flush!(Files, :sqlite) == :ok
    assert Dialect.flush!(Files, :postgres) == :ok
  end

  @tag skip: Ontic.DataCase.only(:sqlite)
  test "the log of the database in use is where it looks" do
    assert File.regular?(Keyword.fetch!(Ontic.Repo.config(), :database) <> "-wal")
  end
end
