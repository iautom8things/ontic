defmodule Ontic.Archive.ArchiveFile do
  @moduledoc """
  One frozen file of an archive: its name, where the copy lies under the
  project's archive directory, its sha256 and byte size, and its record
  count. A sha256 appears once across every archive.
  """
  use Ontic, :schema

  use Ontic.Ledger.Schema, system_only: [:name, :path, :sha256], topics: [:project]

  @type t :: %__MODULE__{}

  schema "archive_files" do
    belongs_to :archive, Ontic.Archive.Import
    field :project_id, Ecto.UUID
    field :name, :string
    field :path, :string
    field :sha256, :string
    field :size, :integer
    field :record_count, :integer, default: 0
    timestamps()
  end

  alias Ontic.Archive.Freeze

  def protection(file), do: Freeze.label(backend(file))

  # A restore may retain Darwin names on Linux or digest names on Darwin.
  def backend(file) do
    if is_binary(file.sha256) and
         (Freeze.impl() == Freeze.Verified or Path.basename(file.path) == file.sha256),
       do: Freeze.Verified,
       else: Freeze.Chflags
  end

  def open(file, fun) do
    case backend(file) do
      Freeze.Verified -> Freeze.Verified.snapshot(file, fun)
      Freeze.Chflags -> Ontic.Archive.Storage.open(file.path, fn io, _ -> fun.(io) end)
    end
  end

  def checked_stat(file) do
    case backend(file) do
      Freeze.Verified -> Freeze.Verified.verify(file.path, file.sha256)
      Freeze.Chflags -> Ontic.Archive.Storage.stat(file.path)
    end
  end

  def lines(io) do
    Stream.unfold(io, fn fd ->
      case :file.read_line(fd) do
        {:ok, line} -> {line, fd}
        :eof -> nil
        {:error, reason} -> raise File.Error, reason: reason, action: "read", path: "archive"
      end
    end)
  end
end
