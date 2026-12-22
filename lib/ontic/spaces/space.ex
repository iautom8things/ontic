defmodule Ontic.Spaces.Space do
  @moduledoc """
  A space (ontic.domains.req.spaces): a label inside Work or Personal that
  gathers projects, with a slug, a 1 or 2 character mark, one of the four
  space tints and its place in the strip. It is never a domain: its
  projects keep their own domain, which the database holds equal to the
  space's (`projects_space_wall`).
  """
  use Ontic, :schema

  use Ontic.Ledger.Schema,
    agent_writable: [:label, :mark],
    system_only: [:slug, :domain, :tint],
    topics: ["spaces"]

  import Ecto.Changeset

  @type t :: %__MODULE__{}

  @tints ~w(space-1 space-2 space-3 space-4)
  @reserved ~w(all work personal)

  schema "spaces" do
    field :slug, :string
    field :label, :string
    field :mark, :string
    field :domain, Ecto.Enum, values: [:work, :personal]
    field :tint, :string
    field :position, :integer, default: 0
    field :deleted_at, :utc_datetime_usec
    timestamps()
  end

  @doc "The four space tints, each a look token."
  @spec tints() :: [String.t()]
  def tints, do: @tints

  @doc "Slugs no space may take, since a focus already reads them."
  @spec reserved() :: [String.t()]
  def reserved, do: @reserved

  @doc false
  def changeset(space, attrs) do
    space
    |> cast(attrs, [:slug, :label, :mark, :domain, :tint, :position])
    |> update_change(:label, &String.trim/1)
    |> update_change(:mark, &String.trim/1)
    |> validate_required([:slug, :label, :mark, :domain, :tint])
    |> validate_length(:label, max: 40)
    |> validate_length(:mark, min: 1, max: 2)
    |> validate_inclusion(:tint, @tints)
    |> validate_exclusion(:slug, @reserved, message: "is a name the focus already uses")
    |> validate_format(:slug, ~r/\A[a-z0-9][a-z0-9-]{0,39}\z/)
    |> unique_constraint(:slug, name: :spaces_slug_index, message: "is taken by another space")
    |> unique_constraint(:tint, name: :spaces_tint_index, message: "is used by another space")
    |> check_constraint(:slug, name: :spaces_slug)
  end
end
