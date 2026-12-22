defmodule Ontic.Archive.Import do
  @moduledoc """
  One import of triage-chief's conversation for a project: the files it
  holds (`Ontic.Archive.ArchiveFile`), how many records they hold and the
  range of their timestamps.
  """
  use Ontic, :schema

  use Ontic.Ledger.Schema, system_only: [:handover_from], topics: [:project]

  @type t :: %__MODULE__{}

  schema "archives" do
    field :project_id, Ecto.UUID
    field :handover_from, :string
    field :record_count, :integer, default: 0
    field :first_at, :utc_datetime_usec
    field :last_at, :utc_datetime_usec
    has_many :files, Ontic.Archive.ArchiveFile, foreign_key: :archive_id
    timestamps()
  end
end
