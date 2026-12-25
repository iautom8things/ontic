defmodule Ontic.Repo.SqliteBaselineTest do
  # async: false -- runs every Postgres migration again, which loads its modules again
  use ExUnit.Case, async: false

  @moduletag :ledger
  @moduletag spec: "ontic.platform.sqlite_baseline"

  import ExUnit.CaptureIO

  alias Mix.Tasks.Ontic.Sqlite.Baseline
  alias Ontic.Compat.LegacyOwner
  alias Ontic.SqliteRepo
  alias Ontic.SqliteSchema

  defmodule Sqlite do
    use Ontic.SqliteRepo
  end

  @oban ["oban_jobs", "sqlite_sequence"]

  @tag skip: Ontic.DataCase.only(:postgres)
  test "the file is what the Postgres migrations make, and an upgraded database ends the same" do
    test = self()
    # Each migration's module is loaded already, and Elixir says so.
    capture_io(:stderr, fn -> send(test, {:generated, Baseline.generate()}) end)
    assert_received {:generated, generated}
    assert Baseline.check(generated) == :ok

    SqliteRepo.start_migrated!(Sqlite)
    upgraded = SqliteSchema.read(Sqlite)
    stop_supervised!(Sqlite)

    # The same once a later pair of migrations is there and the file stays as it is.
    SqliteRepo.start!(Sqlite, Baseline.statements(generated))

    ours = %{
      tables: Map.drop(upgraded.tables, @oban),
      indexes: Map.reject(upgraded.indexes, fn {name, _} -> name =~ "oban_" end)
    }

    assert SqliteSchema.diff(ours, SqliteSchema.read(Sqlite)) == []
  end

  test "the file has a placeholder for the owner's old tag, and the loaded checks have the tag" do
    file = File.read!("priv/sqlite/baseline.sql")

    for current <- ["owner", "ended_by_owner"] do
      refute file =~ LegacyOwner.old(current)
      assert Enum.join(Baseline.statements(file)) =~ "'#{LegacyOwner.old(current)}'"
    end

    SqliteRepo.start_migrated!(Sqlite)
    %{rows: rows} = Sqlite.query!("SELECT sql FROM sqlite_schema WHERE sql IS NOT NULL")
    assert Enum.any?(rows, fn [sql] -> sql =~ "'#{LegacyOwner.old("owner")}'" end)
    refute Enum.any?(rows, fn [sql] -> sql =~ "{old:" end)
  end

  test "after the freeze, a migration in one form only is named" do
    assert Baseline.twins([1, 2, 3], [2, 3], [1, 2]) == :ok
    assert {:error, message} = Baseline.twins([1, 2, 3, 5], [2, 3, 4], [1, 2])
    assert message =~ "priv/sqlite/migrations/5, priv/repo/migrations/4"
  end

  test "after the freeze, a migration older than the baseline that it does not cover is named" do
    covered = Baseline.covered("-- frozen\n-- Written by a task.\n-- Covers: 1 3\nCREATE TABLE t")
    assert covered == [1, 3]
    assert Baseline.twins([1, 3], [3], covered) == :ok
    assert {:error, message} = Baseline.twins([1, 2, 3], [3], covered)
    assert message =~ "version after 3"
    assert message =~ "priv/repo/migrations/2"
    refute message =~ "priv/repo/migrations/3"
  end
end
