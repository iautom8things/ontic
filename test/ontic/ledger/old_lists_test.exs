defmodule Ontic.Ledger.OldListsTest do
  use Ontic.DataCase, async: true

  import Ontic.Repo.Dialect, only: [query_error: 0]

  alias Ontic.Backfill.{Chunk, Run}
  alias Ontic.Ledger
  alias Ontic.Ledger.OldLists
  alias Ontic.ToolsHelpers

  @moduletag :ledger
  @moduletag spec: "ontic.ledger.old_lists_leave"

  @old ~U[2026-12-26 23:59:59.999999Z]
  @new ~U[2026-12-27 00:00:00.000000Z]

  defmodule Entry do
    use Ontic, :schema

    schema "change_rows" do
      field :change_id, Ecto.UUID
      field :table_name, :string
      field :row_id, :string
      field :op, :string
      field :old, :map
      field :at, :utc_datetime_usec
    end
  end

  setup do
    project = ToolsHelpers.seed!().triage
    {change, run} = write!(%Run{project_id: project.id, status: :done, started_at: @old})

    # Two batches.
    chunks =
      for n <- 1..11 do
        row = %Chunk{run_id: run.id, project_id: project.id, source: :archive, n: n}
        row |> write!() |> elem(1)
      end

    stamp = Path.join(Ontic.TestTmp.dir!("old-lists"), "done")
    yes = fn -> true end
    opts = [stamp: stamp, quiet?: yes, room?: yes, backup: fn -> :ok end, stop?: fn -> false end]
    {:ok, change: change, chunks: chunks, opts: opts}
  end

  defp write!(row) do
    {:ok, {change, row}} =
      Ledger.transact({:system, :test}, "Made up", fn _ -> Repo.insert(row) end)

    {change, row}
  end

  defp entry!(c, row_id, fields \\ []) do
    old = %{"status" => "pending", "retry_at" => nil, "items" => [%{"id" => "r1"}]}
    base = %Entry{change_id: c.change.id, table_name: "backfill_chunks", op: "UPDATE", at: @old}
    Repo.insert!(struct!(%{base | row_id: row_id, old: old}, fields))
  end

  test "the lists leave the old entries of the import, and nothing else changes", c do
    old = for chunk <- c.chunks, do: entry!(c, chunk.id)
    id = hd(c.chunks).id

    others = [
      entry!(c, id, at: @new),
      entry!(c, id, table_name: "backfill_runs"),
      entry!(c, id, old: %{"status" => "running"})
    ]

    assert OldLists.run(c.opts) == {:ok, 11}

    for entry <- old,
        do: assert(Repo.reload!(entry) == %{entry | old: Map.delete(entry.old, "items")})

    for entry <- others, do: assert(Repo.reload!(entry) == entry)
    assert OldLists.run(c.opts) == {:skipped, :done}
  end

  test "it changes nothing while agents work, on a full disk or after a failed backup", c do
    entry = entry!(c, hd(c.chunks).id)
    no = fn -> false end
    assert OldLists.run([quiet?: no] ++ c.opts) == {:skipped, :busy}
    assert OldLists.run([room?: no] ++ c.opts) == {:skipped, :disk}
    assert OldLists.run([backup: fn -> {:error, "no"} end] ++ c.opts) == {:error, "no"}
    assert Repo.reload!(entry) == entry
    refute File.exists?(c.opts[:stamp])
  end

  test "a backup that cannot be read is known" do
    path = Path.join(Ontic.TestTmp.dir!("broken-backup"), "broken")
    File.write!(path, "no backup")
    assert {:error, _why} = Ontic.Jobs.Backup.check(path)
  end

  test "one that stopped goes on the next night", c do
    for chunk <- c.chunks, do: entry!(c, chunk.id)
    asked = :counters.new(1, [])

    second = fn ->
      :counters.add(asked, 1, 1)
      :counters.get(asked, 1) == 2
    end

    assert OldLists.run([stop?: second] ++ c.opts) == {:stopped, 10}
    assert OldLists.run(c.opts) == {:ok, 1}
  end

  test "a machine without such entries makes no backup", c do
    assert OldLists.run([backup: fn -> flunk("made one") end] ++ c.opts) == {:skipped, :done}
    assert File.exists?(c.opts[:stamp])
  end

  @tag spec: "ontic.ledger.history_is_append_only"
  test "the database refuses every other change of an entry", c do
    id = hd(c.chunks).id
    old = entry!(c, id)
    without = Map.delete(old.old, "items")

    for {entry, change} <- [
          {old, [old: %{without | "status" => "done"}]},
          {old, [old: nil]},
          {old, [old: without, op: "INSERT"]},
          {old, [old: without, at: @new]},
          {entry!(c, id, at: @new), [old: without]},
          {entry!(c, id, table_name: "backfill_runs"), [old: without]}
        ] do
      assert_raise query_error(), ~r/change_rows is append-only, UPDATE refused/, fn ->
        Repo.transact(fn -> {:ok, Repo.update!(Ecto.Changeset.change(entry, change))} end)
      end
    end

    assert_raise query_error(), ~r/change_rows is append-only, DELETE refused/, fn ->
      Repo.transact(fn -> {:ok, Repo.delete!(old)} end)
    end
  end
end
