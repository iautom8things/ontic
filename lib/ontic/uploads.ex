defmodule Ontic.Uploads do
  @moduledoc """
  Files the owner uploads to a project, such as Teams meeting transcripts
  (ontic.web.project.req.uploads). The project page accepts .vtt, .txt and
  .docx files of any size; `store/5` moves each into the project's
  uploads directory under `Ontic.Paths` as <uuid>-<name> and, in one
  ledger change by the owner, records its sha256 and size in `uploads` with
  exactly one source of kind upload that points at it.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Ledger, Paths, Repo}
  alias Ontic.Ontology.Source
  alias Ontic.Ops.Disk
  alias Ontic.Projects.Project
  alias Ontic.Uploads.Upload

  @accept ~w(.vtt .txt .docx)
  @orphan_age_seconds 7 * 24 * 60 * 60

  @doc "The file types an upload takes."
  @spec accept() :: [String.t()]
  def accept, do: @accept

  @doc "Whether a file name has a type an upload takes."
  @spec accepted?(String.t()) :: boolean()
  def accepted?(name), do: String.downcase(Path.extname(name)) in @accept

  @doc """
  Stores the file at `tmp_path`, picked as `client_name`, for `project`
  as `actor`: `{:ok, %{upload: upload, source: source}}`. The file moves. A
  refused type, and a move or a write that fails, leaves no file and no row.
  `:sha256` in `opts` is the file's hash when `OnticWeb.UploadWriter` took it
  already. Otherwise the file is read once more.
  """
  @spec store(Ledger.actor(), Project.t(), Path.t(), String.t(), keyword()) ::
          {:ok, %{upload: Upload.t(), source: Source.t()}} | {:error, term()}
  def store(actor, %Project{} = project, tmp_path, client_name, opts \\ []) do
    name = safe_name(client_name)

    if accepted?(name) do
      id = Ecto.UUID.generate(version: 7)
      dir = Paths.uploads_dir(project.slug)
      path = Path.join(dir, "#{id}-#{name}")

      with :ok <- File.mkdir_p(dir),
           :ok <- Disk.move(tmp_path, path),
           {:ok, %File.Stat{size: size}} <- File.stat(path),
           sha256 = opts[:sha256] || path |> File.stream!(64 * 1024) |> sha256(),
           {:error, _reason} = error <- record(actor, project, id, name, path, sha256, size) do
        File.rm(path)
        error
      end
    else
      {:error, :not_accepted}
    end
  end

  defp record(actor, project, id, name, path, sha256, size) do
    now = DateTime.utc_now()
    locator = %{"upload_id" => id}

    actor
    |> Ledger.transact("Uploaded #{name} to #{project.name}", fn _change ->
      source =
        Repo.insert!(%Source{
          kind: :upload,
          locator: locator,
          locator_key: Source.locator_key(locator),
          title: name,
          observed_at: now,
          project_id: project.id
        })

      upload =
        Repo.insert!(%Upload{
          id: id,
          project_id: project.id,
          source_id: source.id,
          name: name,
          path: path,
          sha256: sha256,
          size: size
        })

      {:ok, %{upload: upload, source: source}}
    end)
    |> case do
      {:ok, {_change, result}} -> {:ok, result}
      error -> error
    end
  end

  defp sha256(stream) do
    stream
    |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
  end

  # The base name only, with path separators and control characters gone.
  defp safe_name(name) do
    name
    |> Path.basename()
    |> String.replace(~r/[\x00-\x1f\/\\]/, "")
    |> case do
      "" -> "upload"
      name -> name
    end
  end

  @doc """
  The upload a source of kind upload points at through its locator's
  upload_id, or nil. A citation at an offset is its own source with the
  same upload_id.
  """
  @spec for_source(Source.t()) :: Upload.t() | nil
  def for_source(%Source{kind: :upload, locator: %{"upload_id" => id}}) when is_binary(id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> Repo.get(Upload, id)
      :error -> nil
    end
  end

  def for_source(_source), do: nil

  @doc "The project's uploads, newest first."
  @spec list(Project.t()) :: [Upload.t()]
  def list(%Project{id: id}),
    do: Repo.all(from u in Upload, where: u.project_id == ^id, order_by: [desc: u.inserted_at])

  @doc "Removes unreferenced files older than seven days from project upload directories."
  @spec prune_orphans() :: :ok
  def prune_orphans do
    root = Paths.roots().uploads
    cutoff = System.os_time(:second) - @orphan_age_seconds

    root
    |> entries()
    |> Stream.flat_map(&entries/1)
    |> Stream.filter(&old_file?(&1, cutoff))
    |> Stream.map(&{&1, upload_id(&1)})
    |> Stream.chunk_every(500)
    |> Enum.each(fn files ->
      ids = for {_, id} <- files, id != nil, do: id

      referenced =
        from(u in Upload, where: u.id in ^ids, select: u.id)
        |> Repo.all()
        |> MapSet.new()

      for {path, id} <- files, not MapSet.member?(referenced, id) do
        remove_orphan(path, cutoff)
      end
    end)
  end

  # Directory listings can normalize the filename. The ASCII UUID stays the same.
  defp upload_id(path) do
    with <<uuid::binary-size(36), "-", _name::binary>> <- Path.basename(path),
         {:ok, id} <- Ecto.UUID.cast(uuid) do
      id
    else
      _ -> nil
    end
  end

  defp entries(dir) do
    with {:ok, %{type: :directory}} <- Disk.lstat(dir),
         {:ok, names} <- Disk.ls(dir) do
      Enum.map(names, &Path.join(dir, &1))
    else
      _ -> []
    end
  end

  defp old_file?(path, cutoff) do
    case Disk.lstat(path) do
      {:ok, %{type: :regular, mtime: mtime}} -> mtime < cutoff
      _ -> false
    end
  end

  defp remove_orphan(path, cutoff) do
    dir = Path.dirname(path)

    with {:ok, %{type: :directory}} <- Disk.lstat(Path.dirname(dir)),
         {:ok, %{type: :directory}} <- Disk.lstat(dir),
         true <- old_file?(path, cutoff) do
      case File.rm(path) do
        :ok -> :ok
        {:error, :enoent} -> :ok
        {:error, reason} -> raise File.Error, reason: reason, action: "remove", path: path
      end
    end
  end
end
