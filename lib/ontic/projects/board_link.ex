defmodule Ontic.Projects.BoardLink do
  @moduledoc """
  A bw board the owner linked to a project by hand (ontic.web.project.req.board_links).
  Unlink stamps `unlinked_at` instead of deleting the row, since the ledger
  keeps every audited row, and a later Link clears it again. A change
  announces on the project's own topic only, so linking a board never wakes
  the board index or the rail.
  """
  use Ontic, :schema

  use Ontic.Ledger.Schema,
    agent_writable: [],
    system_only: [:project_id, :board_path, :unlinked_at],
    topics: [:project]

  alias Ontic.Projects.Project

  @type t :: %__MODULE__{}

  schema "project_boards" do
    belongs_to :project, Project
    field :board_path, :string
    field :unlinked_at, :utc_datetime_usec
    timestamps()
  end

  @doc "A link row for `project` and `path`, with the path expanded."
  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(link, attrs) do
    link
    |> Ecto.Changeset.cast(attrs, [:board_path, :unlinked_at])
    |> Ecto.Changeset.update_change(:board_path, &Path.expand/1)
    |> Ecto.Changeset.validate_required([:board_path])
    |> Ecto.Changeset.unique_constraint([:project_id, :board_path])
  end
end
