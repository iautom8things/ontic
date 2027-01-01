defmodule Ontic.Fleet.Copies.AntigravityStoresTest do
  # The clean copy of a database of Antigravity on a temporary machine.
  use Ontic.DataCase, async: true

  @moduletag :web_platform
  @moduletag spec: "ontic.platform.copy_antigravity_stores"

  import Ecto.Query, only: [from: 2]
  import Ontic.ToolsHelpers, only: [session!: 2]

  alias Ontic.{Agents, ExternalSessions, Instances, Paths, Repo, TestEnv}
  alias Ontic.Fleet.Copies.{AntigravityStores, Files, Inventory, OutsideDomain, Preparing, Room}
  alias Ontic.Harness.Antigravity
  alias Ontic.Sessions.Session

  @both [:work, :personal]

  setup do
    Ontic.ToolsHelpers.seed!()
    root = Ontic.TestTmp.dir!("stores")
    state = Path.join(root, "state")
    TestEnv.put(Paths, Keyword.put(Ontic.Env.fetch!(Paths), :state, state))
    TestEnv.put(ExternalSessions, home: root)
    TestEnv.put(Antigravity, home: Path.join(root, ".gemini"))
    TestEnv.put(Room, free: fn -> 100_000_000_000 end)
    TestEnv.put(Instances.Config, domains: @both, lifetime: :temporary)
    TestEnv.put(Ontic.Fleet.Copies.Check, name: __MODULE__.Check)
    start_supervised!({Task.Supervisor, name: __MODULE__.Tasks})

    start_supervised!(
      {Ontic.Fleet.Copies.Check,
       name: __MODULE__.Check, callers: [self()], tasks: __MODULE__.Tasks}
    )

    # Only the marker: these tests make the copies themselves, and the check has started without.
    :sys.get_state(__MODULE__.Check)
    File.mkdir_p!(state)
    File.write!(Path.join(state, "preparing-for-end"), "")
    {:ok, home: Path.join(root, ".gemini"), state: state}
  end

  defp store!(ctx, rows) do
    id = Ecto.UUID.generate()
    db = Path.join([ctx.home, "antigravity-cli", "conversations", id <> ".db"])
    File.mkdir_p!(Path.dirname(db))
    write!(db, "CREATE TABLE steps (idx INTEGER, text TEXT)")
    for n <- 1..rows, do: write!(db, "INSERT INTO steps VALUES (#{n}, 'step #{n}')")
    old!(db)
    {id, db}
  end

  defp write!(db, sql), do: {_, 0} = System.cmd("sqlite3", [db, sql])
  defp old!(db, s \\ 600), do: File.touch!(db, System.os_time(:second) - s)

  defp count(db),
    do: "sqlite3" |> System.cmd([db, "SELECT count(*) FROM steps"]) |> elem(0) |> String.trim()

  defp item(id), do: Enum.find(AntigravityStores.all(), &(&1.key == "store:" <> id))

  defp named!(id, attrs) do
    base = %{harness: :antigravity, harness_session_id: id, status: :idle, turn: 0}
    session!(Agents.get("triage-pm"), Map.merge(base, attrs))
  end

  defp ask(domains), do: Files.next("annex", domains, [], Files.kinds()).key

  test "a clean copy goes once it is made, and Antigravity's file stays as it was", ctx do
    {id, db} = store!(ctx, 3)
    named!(id, %{domain: :work})
    key = "store:" <> id
    before = {File.read!(db), File.stat!(db), File.ls!(Path.dirname(db))}

    assert ask(@both) == nil
    assert Files.find(key, @both) == {:error, :gone}
    assert {:ok, ^key, sha} = Inventory.read(item(id))
    assert {File.read!(db), File.stat!(db), File.ls!(Path.dirname(db))} == before

    assert ask([:personal]) == nil
    assert ask([:work]) == key
    assert Files.find(key, [:personal]) == {:error, :closed}
    assert {:ok, %{path: copy, domain: :work}} = Files.find(key, [:work])
    assert copy != db
    assert count(copy) == "3"
    assert {:ok, %{mode: mode}} = File.stat(copy)
    assert Bitwise.band(mode, 0o077) == 0
    # The same content again, so it need not go once more.
    assert {:ok, ^key, ^sha} = Inventory.read(item(id))

    write!(db, "INSERT INTO steps VALUES (4, 'later')")
    old!(db, 300)
    assert Files.find(key, [:work]) == {:error, :gone}
    assert {:ok, ^key, other} = Inventory.read(item(id))
    assert other != sha
    assert count(copy) == "4"

    assert :ok = Preparing.stop()
    refute File.exists?(copy)
    assert AntigravityStores.all() == []
  end

  test "what only the log beside the database has is in the copy", ctx do
    {id, db} = store!(ctx, 1)
    # As a program that was killed leaves it.
    script = Path.join(ctx.state, "log.sql")
    other = Path.join(ctx.state, "other.db")
    File.cp!(db, other)

    File.write!(script, """
    PRAGMA journal_mode=WAL;
    INSERT INTO steps VALUES (2, 'log');
    .shell cp #{other} #{db}
    .shell cp #{other}-wal #{db}-wal
    """)

    {_, 0} = System.cmd("sqlite3", [other, ".read #{script}"])
    log = db <> "-wal"
    assert File.stat!(log).size > 0
    old!(db)
    old!(log, 500)
    named!(id, %{domain: :work})
    before = {File.read!(db), File.read!(log)}
    assert {:ok, copy} = AntigravityStores.make(item(id))
    assert count(copy) == "2"
    assert {File.read!(db), File.read!(log)} == before
  end

  test "one in use is left alone until it is quiet", ctx do
    {id, db} = store!(ctx, 1)
    session = named!(id, %{domain: :work, status: :running})
    assert {:error, :busy} = Inventory.read(item(id))
    Repo.update_all(from(s in Session, where: s.id == ^session.id), set: [status: :idle])
    old!(db, 5)
    assert {:error, :busy} = Inventory.read(item(id))
    old!(db)
    assert {:ok, _key, _sha} = Inventory.read(item(id))
  end

  test "one that Antigravity deleted after it was listed stops nothing", ctx do
    {id, db} = store!(ctx, 1)
    named!(id, %{domain: :work})
    item = item(id)
    File.rm!(db)
    assert {:error, :gone} = Inventory.read(item)

    # Also while SQLite copies it.
    {id, db} = store!(ctx, 1)
    named!(id, %{domain: :work})
    sqlite = Path.join(ctx.state, "sqlite3")
    File.write!(sqlite, "#!/bin/sh\nrm '#{db}'\nexit 1\n")
    File.chmod!(sqlite, 0o755)
    TestEnv.put(Antigravity, home: ctx.home, sqlite3: sqlite)
    assert {:error, :busy} = Inventory.read(item(id))
  end

  test "one that cannot be copied says why", ctx do
    {id, db} = store!(ctx, 1)
    named!(id, %{domain: :work})
    TestEnv.put(Room, free: fn -> 900_000_000 end)
    assert {:error, "This machine has too little free disk space" <> _} = Inventory.read(item(id))
    TestEnv.put(Room, free: fn -> nil end)
    File.write!(db, "no database")
    old!(db)
    assert {:error, "SQLite could not copy its database."} = Inventory.read(item(id))
    assert ctx.state |> Path.join("antigravity-stores/*") |> Path.wildcard() == []
  end

  test "one from outside Ontic waits for the owner's pick, and is not called deleted", ctx do
    {outside, _db} = store!(ctx, 1)
    {named, _db} = store!(ctx, 1)
    named!(named, %{domain: :personal, pointer: %{"home" => ctx.home, "id" => named}})
    assert %{why: :unknown, place: "antigravity"} = item(outside)
    assert Files.find("store:" <> outside, @both) == {:error, :unknown}
    # Its transcript never was, and the database has the conversation.
    refute Enum.any?(Inventory.all(), &(&1[:why] == :gone))

    OutsideDomain.pick!("antigravity", :work)
    assert %{domain: :work} = item(outside)
    assert %{domain: :personal} = item(named)
  end
end
