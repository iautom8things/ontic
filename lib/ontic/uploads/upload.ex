defmodule Ontic.Uploads.Upload do
  @moduledoc """
  A file the owner uploaded to a project, such as a Teams transcript: where it
  lies under the project's uploads directory, its original name, its sha256
  and byte size, and the one source of kind upload that points at it.
  """
  use Ontic, :schema

  use Ontic.Ledger.Schema, system_only: [:name, :path, :sha256], topics: [:project]

  @type t :: %__MODULE__{}

  schema "uploads" do
    field :project_id, Ecto.UUID
    field :source_id, Ecto.UUID
    field :name, :string
    field :path, :string
    field :sha256, :string
    field :size, :integer
    timestamps()
  end
end
