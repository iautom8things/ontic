defmodule Ontic.Ledger.OldLists do
  @moduledoc """
  Takes the lists of an import of past sessions out of the history, once
  (ontic.ledger.old_lists_leave).

  Until December 27, 2026 each change of a chunk copied its whole list of items into
  `change_rows`. Nothing reads those copies. The entries stay, with who changed what and when.
  Both databases refuse any other change of an entry (`Ontic.Ledger.Triggers`).

  It first makes a full backup and reads all of it. That file stays until the owner removes it.
  It then goes in small batches, so a write never waits long. One that stopped leaves every
  entry readable and goes on the next night with the backup from before.
  """
  import Ecto.Query
  import Ontic.Repo.Dialect, only: [json_drop: 2, json_text: 2]

  alias Ontic.Backfill.Chunk
  alias Ontic.Jobs.Backup
  alias Ontic.Ops.Quiet
  alias Ontic.Repo
  alias Ontic.Repo.Shrink

  require Logger

  @before ~U[2026-12-27 00:00:00.000000Z]
  @backup "before-history-lists"
  # Chunks. Each has some copies of a list of up to a few hundred KB.
  @batch 10

  @type skipped :: :done | :busy | :disk
  @type result ::
          {:ok, non_neg_integer()}
          | {:stopped, non_neg_integer()}
          | {:skipped, skipped()}
          | {:error, String.t()}

  @doc """
  Takes the lists out, unless that is done or something speaks against it now. Answers how many
  entries it changed. Options, for tests: `:quiet?`, `:room?`, `:backup` and `:stop?` are
  functions, and `:stamp` is the file that says it is done.
  """
  @spec run(keyword()) :: result()
  def run(opts \\ []) do
    stamp = Keyword.get_lazy(opts, :stamp, &stamp/0)

    cond do
      File.exists?(stamp) -> {:skipped, :done}
      not Repo.exists?(lists()) -> done({:skipped, :done}, stamp)
      not Keyword.get(opts, :quiet?, &Shrink.quiet?/0).() -> {:skipped, :busy}
      not Keyword.get(opts, :room?, &room?/0).() -> {:skipped, :disk}
      true -> with :ok <- Keyword.get(opts, :backup, &backup/0).(), do: take_out(stamp, opts)
    end
  end

  defp take_out(stamp, opts) do
    stop? = Keyword.get(opts, :stop?, &Quiet.draining?/0)

    from(c in Chunk, select: c.id)
    |> Repo.all()
    |> Enum.chunk_every(@batch)
    |> Enum.reduce_while({:ok, 0}, fn ids, {:ok, n} ->
      if stop?.(), do: {:halt, {:stopped, n}}, else: {:cont, {:ok, n + shorten(ids)}}
    end)
    |> done(stamp)
  end

  defp shorten(ids) do
    {n, _} =
      Repo.update_all(
        from(r in lists(),
          where: r.row_id in ^ids,
          update: [set: [old: json_drop(r.old, "items")]]
        ),
        []
      )

    n
  end

  defp lists do
    from r in "change_rows",
      where: r.table_name == "backfill_chunks",
      where: r.at < type(^@before, :utc_datetime_usec),
      where: not is_nil(json_text(r.old, "items"))
  end

  defp done({:stopped, _n} = result, _stamp), do: result

  defp done(result, stamp) do
    File.write!(stamp, "")
    result
  end

  # One from an earlier night is the one from before, so it is never made anew.
  defp backup do
    path = Backup.path(@backup)

    with {:ok, path} <- if(File.exists?(path), do: {:ok, path}, else: Backup.take(@backup)),
         do: Backup.check(path)
  end

  # The backup needs the size of the database at most, and the VACUUM after it twice that.
  defp room? do
    free = Shrink.disk_free([Path.dirname(Backup.path(@backup)) | folders()])
    free != nil and free >= 3 * size()
  end

  if Application.compile_env(:ontic, :db, :postgres) == :sqlite do
    defp folders, do: Shrink.folders(Repo)
    defp size, do: Shrink.size(Repo)
  else
    defp folders, do: []

    defp size do
      %{rows: [[size]]} = Repo.query!("SELECT pg_database_size(current_database())")
      size
    end
  end

  defp stamp, do: Path.join(Ontic.Paths.state_dir(), "history-lists-out")
end
