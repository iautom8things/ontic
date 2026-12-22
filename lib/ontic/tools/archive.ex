defmodule Ontic.Tools.Archive do
  @moduledoc """
  The archive family, the extractor's read of a project's frozen archive:
  the old agent's conversation on a handover project, or the Claude
  sessions collected from a repo project's checkouts (ontic.backfill.archive_tools_one_archive). Both tools read
  only the calling session's project archive, through
  `Ontic.Backfill.Reader` over that archive's files, and every record comes
  back as the file stores it (ontic.decision.raw_transcripts). Nothing keeps
  an index across archives or sessions.

    * `archive.search` returns at most the search cap of records that
      mention a phrase and says how many more it left out.
    * `archive.read_chunk` pages through one chunk of the run with a
      cursor, each page within the page token budget and its records' JSON
      within the page byte cap, so no page outgrows Claude Code's cap for a
      tool result; paging to the end returns every record of the chunk
      exactly once.
  """
  @behaviour Ontic.Tools

  import Ecto.Query, only: [from: 2]
  import Ontic.Tools.Schema

  alias Ontic.{Backfill, Repo}
  alias Ontic.Archive.{ArchiveFile, Import}
  alias Ontic.Backfill.{Chunk, Reader}
  alias Ontic.Tools.Context

  @impl Ontic.Tools
  def tools do
    [
      tool(
        "archive.search",
        "Search this project's archive, the frozen conversation or Claude sessions it was built from, for a phrase in any case. Returns the records that mention it, each with its uuid, time, role, chunk and the text around the phrase, up to a cap, and how many more it left out.",
        %{"q" => str("The phrase to look for.")},
        ["q"]
      ),
      tool(
        "archive.read_chunk",
        "Read one chunk of this project's archive, one page at a time. A page holds whole records in order, each with its uuid, time, role and text (tool calls as their name and arguments, tool results cut short), and a next_cursor: call again with it until next_cursor is null to read every record once.",
        %{
          "chunk" => int("The chunk number, from 0."),
          "cursor" => str("The next_cursor of the page before. Leave it out for the first page.")
        },
        ["chunk"]
      )
    ]
  end

  @impl Ontic.Tools
  def call("archive.search", args, ctx) do
    with {:ok, q} <- required(args, "q"),
         {:ok, project} <- project(ctx),
         {:ok, archive} <- Reader.archive(project),
         {:ok, found} <- Reader.search(archive, q, Backfill.limits().search_cap) do
      chunks = chunk_numbers(project)

      {:ok,
       %{
         matches: Enum.map(found.matches, &Map.put(&1, :chunk, chunks[&1.uuid])),
         left_out: found.left_out,
         message:
           if(found.left_out > 0,
             do: "#{found.left_out} more records mention it; narrow the phrase to see them.",
             else: "Every record that mentions it is here."
           )
       }}
    end
  end

  def call("archive.read_chunk", args, ctx) do
    with {:ok, project} <- project(ctx),
         {:ok, chunk} <- chunk(project, integer(args, "chunk")),
         %Import{} = archive <- archive(chunk),
         {:ok, records} <- Reader.chunk_records(chunk, archive),
         limits = Backfill.limits(),
         {:ok, {page, next}} <-
           Reader.page(records, optional(args, "cursor"), limits.page_tokens, limits.page_bytes) do
      {:ok,
       %{
         chunk: chunk.n,
         archive: chunk.archive_id,
         records: page,
         next_cursor: next,
         message:
           if(next,
             do: "More records follow: call archive.read_chunk again with next_cursor.",
             else: "That was the chunk's last page."
           )
       }}
    end
  end

  defp project(%Context{session: %{project_id: nil}}),
    do: {:error, "This session has no project, so it has no archive."}

  defp project(ctx), do: Context.session_project(ctx)

  defp chunk(_project, nil), do: {:error, "chunk is required: the chunk number."}

  defp chunk(project, n) do
    case Backfill.run_for(project) do
      nil ->
        {:error, "#{project.name}'s backfill has not started, so its archive has no chunks yet."}

      run ->
        case Repo.one(
               from c in Chunk, where: c.run_id == ^run.id and c.source == :archive and c.n == ^n
             ) do
          nil -> {:error, "#{project.name}'s archive has no chunk #{n}."}
          chunk -> {:ok, chunk}
        end
    end
  end

  defp archive(%Chunk{archive_id: id}) do
    Repo.one(
      from a in Import,
        where: a.id == ^id,
        preload: [files: ^from(f in ArchiveFile, order_by: f.name)]
    ) ||
      {:error, "The chunk's archive is gone."}
  end

  # Each archive record's chunk number, for a search hit.
  defp chunk_numbers(project) do
    case Backfill.run_for(project) do
      nil ->
        %{}

      run ->
        Repo.all(
          from c in Chunk,
            where: c.run_id == ^run.id and c.source == :archive,
            select: {c.n, c.items}
        )
        |> Enum.flat_map(fn {n, items} -> Enum.map(items, &{&1["id"], n}) end)
        |> Map.new()
    end
  end
end
