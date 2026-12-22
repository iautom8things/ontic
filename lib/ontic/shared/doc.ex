defmodule Ontic.Shared.Doc do
  @moduledoc "The latest recorded writer of a file in a project's shared folder."
  use Ontic, :schema

  use Ontic.Ledger.Schema, system_only: [:name, :sha256]

  alias Ontic.Repo

  schema "shared_docs" do
    field :project_id, Ecto.UUID
    field :name, :string
    field :sha256, :string
    field :bytes, :integer
    field :agent_id, Ecto.UUID
    field :session_id, Ecto.UUID
    field :turn_seq, :integer
    field :written_at, :utc_datetime_usec

    timestamps()
  end

  @doc "The most recent writer record for a file, or nil."
  @spec get(Ecto.UUID.t(), String.t()) :: %__MODULE__{} | nil
  def get(project_id, name), do: Repo.get_by(__MODULE__, project_id: project_id, name: name)
end
