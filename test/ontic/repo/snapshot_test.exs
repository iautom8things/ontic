defmodule Ontic.Repo.SnapshotTest do
  # Copies of a SQLite file while it is written, and a copy put back. A Postgres
  # build runs these too, on files of their own.
  use ExUnit.Case, async: true

  @moduletag :ledger

  import Bitwise

  alias Ontic.Repo.Snapshot
  alias Ontic.SqliteRepo

  defmodule Sqlite do
    use Ontic.SqliteRepo
  end

  setup_all do
    new = Path.join(Ontic.TestTmp.dir!("sqlite"), "new.db")
    SqliteRepo.migrate!(Sqlite, new)
    %{new: new}
  end

  setup %{new: new} do
    dir = Ontic.TestTmp.dir!("sqlite")
    path = Path.join(dir, "test.db")
    :ok = Snapshot.take(new, path)
    SqliteRepo.open!(Sqlite, path)
    %{path: path, dir: dir}
  end

  defp add!(name) do
    now = "2026-12-25T00:00:00.000000Z"
    group = %{id: Ecto.UUID.generate(), name: name, inserted_at: now, updated_at: now}
    Sqlite.insert_all("thread_groups", [group])
  end

  # The groups in the file at `path`, which no process has open.
  defp names(path) do
    SqliteRepo.open!(Sqlite, path)
    names = Sqlite.query!("SELECT name FROM thread_groups ORDER BY name").rows
    stop_supervised!(Sqlite)
    List.flatten(names)
  end

  # A copy of the database as a crash leaves it: the last writes only in -wal.
  defp crashed!(path) do
    copy = Path.join(Ontic.TestTmp.dir!("crashed"), "ontic.db")
    for part <- ["", "-wal"], do: File.cp!(path <> part, copy <> part)
    copy
  end

  @tag spec: "ontic.platform.sqlite_snapshot"
  test "a snapshot holds what is committed, waits for no writer and is private", %{
    path: path,
    dir: dir
  } do
    add!("kept")
    copy = Path.join(dir, "copy.db")

    # The writer stays taken until the snapshot is done.
    {:ok, true} =
      Sqlite.transaction(fn ->
        add!("open")
        assert Task.await(Task.async(fn -> Snapshot.take(path, copy) end), 30_000) == :ok
      end)

    add!("later")
    assert (File.stat!(copy).mode &&& 0o777) == 0o600
    assert Enum.filter(File.ls!(dir), &String.starts_with?(&1, "copy")) == ["copy.db"]

    # A second one replaces the first.
    again = Path.join(dir, "again.db")
    File.cp!(copy, again)
    assert Snapshot.take(path, again) == :ok

    stop_supervised!(Sqlite)
    assert names(copy) == ["kept"]
    assert names(again) == ["kept", "later", "open"]
  end

  @tag spec: "ontic.platform.sqlite_snapshot"
  test "a failed snapshot leaves what was there and no partial file", %{path: path, dir: dir} do
    copy = Path.join(dir, "copy.db")
    File.write!(copy, "yesterday")
    # The test's own database may still be opening, with a journal beside it.
    copies = fn -> Enum.filter(File.ls!(dir), &String.starts_with?(&1, "copy")) end

    text = Path.join(Ontic.TestTmp.dir!("text"), "ontic.db")
    File.write!(text, String.duplicate("not a database", 100))

    for {from, why} <- [{text, "not a database"}, {text <> ".gone", "cannot open"}] do
      assert {:error, message} = Snapshot.take(from, copy)
      assert message =~ why
      assert copies.() == ["copy.db"]
      assert File.read!(copy) == "yesterday"
    end

    # A row that points at a missing one, which SQLite lets a repo without
    # foreign keys write.
    stop_supervised!(Sqlite)

    start_supervised!(
      {Sqlite, database: path, pool: Ontic.Repo.Pool, foreign_keys: :off, log: false}
    )

    Sqlite.insert_all("thread_group_members", [
      %{
        id: "m",
        group_id: "gone",
        peer: "p",
        peer_key: "k",
        inserted_at: "2026-12-25",
        updated_at: "2026-12-25"
      }
    ])

    assert {:error, message} = Snapshot.take(path, copy)
    assert message =~ "thread_group_members"
    assert File.read!(copy) == "yesterday"
    assert copies.() == ["copy.db"]

    assert {:error, message} = Snapshot.take(path, Path.join(dir, "no/folder.db"))
    assert message =~ "no such file"
  end

  @tag spec: "ontic.platform.sqlite_snapshot"
  test "a snapshot refuses the path of its own database and of one in use", %{
    path: path,
    dir: dir
  } do
    add!("kept")
    linked = Path.join(dir, "linked.db")
    File.ln_s!(path, linked)

    for itself <- [path, linked] do
      assert {:error, message} = Snapshot.take(path, itself)
      assert message =~ "that is the database itself"
    end

    other = crashed!(path)
    assert {:error, message} = Snapshot.take(path, other)
    assert message =~ "that is a database in use"

    add!("later")
    stop_supervised!(Sqlite)
    assert names(path) == ["kept", "later"]
    assert names(other) == ["kept"]
  end

  @tag spec: "ontic.platform.sqlite_snapshot"
  test "copies to one path at once leave each other's files alone", %{path: path, dir: dir} do
    add!("kept")
    copy = Path.join(dir, "copy.db")

    # One still being written, and what a killed one left the day before.
    writing = copy <> ".0a1b2c3d.partial"
    killed = for part <- ["", "-journal"], do: copy <> ".4e5f6a7b.partial" <> part
    for file <- [writing | killed], do: File.write!(file, "half")
    for file <- killed, do: File.touch!(file, System.os_time(:second) - 2 * 86_400)

    results =
      1..6
      |> Enum.map(fn _ -> Task.async(fn -> Snapshot.take(path, copy) end) end)
      |> Task.await_many(30_000)

    assert Enum.uniq(results) == [:ok]
    assert Snapshot.check(copy) == :ok

    assert dir |> File.ls!() |> Enum.filter(&String.starts_with?(&1, "copy")) |> Enum.sort() ==
             ["copy.db", Path.basename(writing)]
  end

  @tag spec: "ontic.platform.sqlite_restore"
  test "a restore keeps the old database whole, with the writes a crash left beside it", %{
    path: path,
    dir: dir
  } do
    add!("old")
    copy = Path.join(dir, "copy.db")
    assert Snapshot.take(path, copy) == :ok
    add!("new")
    database = crashed!(path)
    stop_supervised!(Sqlite)

    # What an earlier restore left when it was killed half way.
    for part <- ["", "-journal"] do
      left = database <> ".0a1b2c3d.partial" <> part
      File.write!(left, "half")
      File.touch!(left, System.os_time(:second) - 2 * 86_400)
    end

    assert {:ok, kept} = Snapshot.restore(copy, database)
    assert Enum.sort(File.ls!(Path.dirname(database))) == ["ontic.db", Path.basename(kept)]
    assert (File.stat!(database).mode &&& 0o777) == 0o600
    assert names(database) == ["old"]
    assert names(kept) == ["new", "old"]
    assert names(copy) == ["old"]
  end

  @tag spec: "ontic.platform.sqlite_restore"
  test "a restore through a link replaces the file it names and keeps the link", %{
    path: path,
    dir: dir
  } do
    add!("old")
    copy = Path.join(dir, "copy.db")
    assert Snapshot.take(path, copy) == :ok
    add!("new")
    stop_supervised!(Sqlite)
    link = Path.join(Ontic.TestTmp.dir!("link"), "ontic.db")
    File.ln_s!(path, link)

    assert {:ok, kept} = Snapshot.restore(copy, link)
    assert File.read_link!(link) == path
    assert Path.dirname(kept) == dir
    assert names(link) == ["old"]
    assert names(kept) == ["new", "old"]
  end

  @tag spec: "ontic.platform.sqlite_restore"
  test "a restore refuses a database in use, and a file that is no sound Ontic database", %{
    path: path,
    dir: dir
  } do
    add!("old")
    copy = Path.join(dir, "copy.db")
    assert Snapshot.take(path, copy) == :ok
    add!("new")
    before = File.ls!(dir)

    assert {:error, message} = Snapshot.restore(copy, path)
    assert message =~ "in use. Stop Ontic first"
    assert File.ls!(dir) == before
    add!("newer")
    stop_supervised!(Sqlite)

    bad = Path.join(Ontic.TestTmp.dir!("bad"), "bad.db")
    whole = File.read!(copy)
    half = binary_part(whole, 0, div(byte_size(whole), 2))

    for bytes <- ["", "text", half] do
      File.write!(bad, bytes)
      assert {:error, message} = Snapshot.restore(bad, path)
      assert message =~ "is not a sound Ontic database"
    end

    # An old database SQLite cannot read stays too, for a person to move.
    unreadable = Path.join(Path.dirname(bad), "ontic.db")
    File.write!(unreadable, String.duplicate("x", 5_000))
    assert {:error, message} = Snapshot.restore(copy, unreadable)
    assert message =~ "Move it"
    assert File.ls!(Path.dirname(bad)) |> Enum.sort() == ["bad.db", "ontic.db"]

    assert names(path) == ["new", "newer", "old"]
  end

  @tag spec: "ontic.platform.sqlite_restore"
  test "a restore with no database there sets a stray -wal aside", %{path: path, dir: dir} do
    add!("old")
    copy = Path.join(dir, "copy.db")
    assert Snapshot.take(path, copy) == :ok
    add!("new")
    database = crashed!(path)
    stop_supervised!(Sqlite)
    File.rm!(database)

    assert {:ok, nil} = Snapshot.restore(copy, database)
    assert [wal, "ontic.db"] = database |> Path.dirname() |> File.ls!() |> Enum.sort(:desc)
    assert wal =~ ~r/\Aontic\.db\.replaced-\d{8}T\d{6}-wal\z/
    assert names(database) == ["old"]
  end
end
