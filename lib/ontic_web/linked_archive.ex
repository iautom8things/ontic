defmodule OnticWeb.LinkedArchive do
  @moduledoc """
  The imported archive of a project on a linked machine, for its reader
  (ontic.web.project.req.linked_sources). `OnticWeb.Peer.ProjectController` answers with `answer/3`, a
  page of records at a time, and `OnticWeb.ArchiveLive` asks for them. Nothing is kept here, and no
  path of that machine crosses the link.
  """
  alias Ontic.Archive
  alias Ontic.Archive.ArchiveFile
  alias OnticWeb.{ArchiveReader, LinkedProjects}

  @what "archive"
  @kinds [:text, :thinking, :tool, :result, :raw]

  ## The machine that answers

  @doc """
  The archive of project `slug` here: the records from `from` on, those around `uuid`, or with
  `open` that record alone with those of its blocks whole.
  """
  @spec answer(String.t(), map(), LinkedProjects.domains()) ::
          {:ok, map()} | {:error, String.t()} | :none
  def answer(slug, params, domains) do
    with {:ok, project} <- LinkedProjects.shared(slug, domains) do
      case Archive.for_project(project) do
        nil -> {:ok, %{"archive" => nil}}
        archive -> read(archive, project, params)
      end
    end
  end

  defp read(archive, project, params) do
    with [] <- ArchiveReader.missing(archive),
         {:ok, index} <- ArchiveReader.open(archive),
         {:ok, found} <- records(index, archive, params) do
      {:ok,
       Map.merge(found, %{
         "total" => index.count,
         "title" => Ontic.Backfill.archive_label(project),
         "archive" => archive_json(archive)
       })}
    else
      :error ->
        {:ok, %{"archive" => archive_json(archive), "records" => nil}}

      {:error, reason} ->
        {:error, ArchiveReader.why(reason)}

      names ->
        {:error,
         "#{Enum.join(names, ", ")} is missing from the project's archive folder, so the conversation cannot be shown."}
    end
  end

  defp records(index, archive, %{"uuid" => uuid, "open" => open}) when is_binary(open) do
    open =
      for part <- String.split(open, ","),
          {i, ""} <- [Integer.parse(part)],
          into: MapSet.new(),
          do: i

    with {:ok, i} <- ArchiveReader.position(index, archive, uuid),
         {:ok, record} <- ArchiveReader.record(index, archive, i, open),
         do: {:ok, %{"records" => [record_json(record)]}}
  end

  defp records(index, archive, %{"uuid" => uuid}) when is_binary(uuid) do
    with {:ok, i} <- ArchiveReader.position(index, archive, uuid),
         do: page(index, archive, max(i - 10, 0), ArchiveReader.page())
  end

  defp records(index, archive, params),
    do:
      page(
        index,
        archive,
        number(params["from"], 0),
        number(params["count"], ArchiveReader.page())
      )

  defp page(index, archive, from, count) do
    from = min(from, index.count)
    last = min(from + min(count, ArchiveReader.page()), index.count)

    with {:ok, records} <- ArchiveReader.slice(index, archive, from, last),
         do:
           {:ok,
            %{"first" => from, "last" => last, "records" => Enum.map(records, &record_json/1)}}
  end

  defp number(text, default) do
    case Integer.parse(to_string(text)) do
      {n, ""} when n >= 0 -> n
      _none -> default
    end
  end

  defp archive_json(archive) do
    %{
      "first_at" => archive.first_at,
      "last_at" => archive.last_at,
      "imported_at" => archive.inserted_at,
      "files" =>
        for(
          f <- archive.files,
          do: %{"name" => f.name, "size" => f.size, "protection" => ArchiveFile.protection(f)}
        )
    }
  end

  defp record_json(record),
    do: %{record | blocks: Enum.map(record.blocks, &Map.take(&1, block_fields()))}

  defp block_fields, do: [:kind, :title, :text, :count, :index, :folded?, :open?]

  ## The machine that asks

  @type page :: %{
          archive: map() | nil,
          title: String.t(),
          total: non_neg_integer(),
          first: non_neg_integer(),
          last: non_neg_integer(),
          records: [map()]
        }

  @doc "The archive of project `slug` of the machine `name` with its first records."
  @spec open(String.t(), String.t()) :: {:ok, page() | %{archive: nil}} | {:error, String.t()}
  def open(name, slug), do: ask(name, slug, [])

  @doc "Its records from `from` up to `last`."
  @spec slice(String.t(), String.t(), non_neg_integer(), non_neg_integer()) ::
          {:ok, [map()]} | {:error, String.t()}
  def slice(name, slug, from, last) do
    with {:ok, %{records: records}} <- some(ask(name, slug, from: from, count: last - from)),
         do: {:ok, records}
  end

  @doc "The page of records around `uuid`, or `:none` when the archive does not have it."
  @spec around(String.t(), String.t(), String.t()) :: {:ok, page()} | :none | {:error, String.t()}
  def around(name, slug, uuid), do: some(ask(name, slug, uuid: uuid))

  @doc "The record `uuid` with the blocks in `open` whole."
  @spec record(String.t(), String.t(), String.t(), MapSet.t()) ::
          {:ok, map()} | {:error, String.t()}
  def record(name, slug, uuid, open) do
    case some(ask(name, slug, uuid: uuid, open: Enum.join(open, ","))) do
      {:ok, %{records: [record]}} -> {:ok, record}
      {:error, why} -> {:error, why}
      _none -> {:error, "That message is not there any more."}
    end
  end

  defp some({:ok, %{archive: nil}}), do: {:error, "The archive is not there any more."}
  defp some({:ok, %{records: nil}}), do: :none
  defp some(answer), do: answer

  # The first question makes the index there, which takes a while for a long archive.
  defp ask(name, slug, params) do
    case LinkedProjects.ask(name, slug, "archive", @what, params, wait: :long) do
      {:ok, %{"archive" => %{} = archive} = json} -> {:ok, page(json, archive)}
      {:ok, _none} -> {:ok, %{archive: nil}}
      {_gone, why} -> {:error, why}
    end
  end

  defp page(json, archive) do
    %{
      archive: %{
        first_at: at(archive["first_at"]),
        last_at: at(archive["last_at"]),
        inserted_at: at(archive["imported_at"]),
        files:
          for(
            %{"name" => "" <> _ = name, "size" => size} = f when is_integer(size) <-
              list(archive["files"]),
            do: %{name: name, size: size, protection: text(f["protection"])}
          )
      },
      title: text(json["title"]) || "Archive",
      total: whole(json["total"]),
      first: whole(json["first"]),
      last: whole(json["last"]),
      records: if(is_list(json["records"]), do: records(json["records"]))
    }
  end

  defp records(rows) do
    for %{"uuid" => "" <> _ = uuid, "n" => n} = row when is_integer(n) <- rows do
      %{
        uuid: uuid,
        n: n,
        at: at(row["at"]),
        who: text(row["who"]) || "Record",
        blocks: for(%{"text" => "" <> _ = words} = b <- list(row["blocks"]), do: block(b, words))
      }
    end
  end

  defp block(b, words) do
    %{
      kind: Enum.find(@kinds, :raw, &(to_string(&1) == b["kind"])),
      title: text(b["title"]),
      text: words,
      count: whole(b["count"]),
      index: whole(b["index"]),
      folded?: b["folded?"] == true,
      open?: b["open?"] == true
    }
  end

  defp at(value) do
    with true <- is_binary(value), {:ok, at, _offset} <- DateTime.from_iso8601(value) do
      at
    else
      _none -> nil
    end
  end

  defp whole(n), do: if(is_integer(n) and n >= 0, do: n, else: 0)
  defp list(value), do: if(is_list(value), do: value, else: [])
  defp text(value), do: if(is_binary(value), do: value)
end
