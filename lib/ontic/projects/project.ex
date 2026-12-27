defmodule Ontic.Projects.Project do
  @moduledoc """
  A project: its domain (work or personal), the space inside that domain
  it sits in, if any (`Ontic.Spaces`), its node in the ontology, its
  home instance, the agent that leads it and, for triage, the old fleet
  agent it takes over from (`handover_from`).

  `description` is one or two sentences on what the project is for, and
  `description_source` says who wrote it (ontic.house.req.sources):
  The owner, an agent or Ontic's own model, which never rewrites the other
  two's.

  `folder` is the name of the project's folders on disk, once it is not the
  slug: a project whose slug changes keeps the folders it has (`folder/1`).

  `lead_thread_id` is the thread that leads the project, once the owner made one its lead
  (`Ontic.Projects.Lead.chat/2`). Another lead agent clears it.

  `lead_pin` says which machine leads the project, once the owner made one its lead on more than
  one machine (`Ontic.Projects.LeadPin`, the only writer).
  """
  use Ontic, :schema

  use Ontic.Ledger.Schema,
    agent_writable: [:slug, :name, :workdir, :description],
    system_only: [
      :description_source,
      :kind,
      :domain,
      :handover_from,
      :refresh_marks,
      :repo_key,
      :repo_node_id,
      :rail_pinned,
      :autonomy,
      :archived_at,
      :folder,
      :lead_thread_id,
      :lead_pin
    ],
    topics: [:project, "projects"]

  @type t :: %__MODULE__{}

  schema "projects" do
    field :slug, :string
    field :name, :string
    field :kind, Ecto.Enum, values: [:unit, :initiative, :program], default: :unit
    field :domain, Ecto.Enum, values: [:work, :personal]
    belongs_to :parent, __MODULE__
    belongs_to :spun_out_of, __MODULE__
    belongs_to :space, Ontic.Spaces.Space
    field :home_instance_id, Ecto.UUID
    field :lead_agent_id, Ecto.UUID
    field :lead_thread_id, Ecto.UUID
    field :lead_pin, :map
    field :node_id, Ecto.UUID
    field :workdir, :string
    field :repo_key, :string
    field :repo_node_id, Ecto.UUID
    field :rail_pinned, :boolean, default: true
    field :handover_from, :string
    field :refresh_marks, :map, default: %{}
    field :autonomy, :map, default: %{}
    field :description, :string
    field :description_source, Ecto.Enum, values: [:manual, :agent, :ontic]
    field :described_at, :utc_datetime_usec
    field :archived_at, :utc_datetime_usec
    field :folder, :string
    timestamps()
  end

  @description_max 280

  @fields [
    :slug,
    :name,
    :description,
    :kind,
    :domain,
    :parent_id,
    :spun_out_of_id,
    :workdir,
    :handover_from,
    :repo_key,
    :repo_node_id,
    :rail_pinned
  ]

  @doc "The longest description a project keeps."
  def description_max, do: @description_max

  @doc "The name of the project's folders below the state, archive and uploads roots, as `Ontic.Paths` takes it."
  @spec folder(%{required(:slug) => String.t(), optional(atom()) => any()}) :: String.t()
  def folder(%{folder: folder}) when is_binary(folder), do: folder
  def folder(%{slug: slug}), do: slug

  @doc "A slug from a project name: lower case, runs of other characters as one dash."
  @spec slugify(String.t() | nil) :: String.t() | nil
  def slugify(nil), do: nil

  def slugify(name) do
    name |> String.downcase() |> String.replace(~r/[^a-z0-9]+/, "-") |> String.trim("-")
  end

  @doc false
  def changeset(project, attrs) do
    project
    |> Ecto.Changeset.cast(attrs, @fields ++ [:lead_agent_id, :lead_thread_id])
    |> new_lead()
    |> Ecto.Changeset.update_change(:workdir, &expand_workdir/1)
    |> Ecto.Changeset.update_change(:description, &trim/1)
    |> Ecto.Changeset.validate_required([:slug, :name, :domain])
    |> Ecto.Changeset.validate_length(:description, max: @description_max)
    |> Ecto.Changeset.check_constraint(:description, name: :projects_description_length)
    |> Ecto.Changeset.validate_format(:slug, ~r/\A[a-z0-9][a-z0-9-]*\z/)
    |> Ecto.Changeset.unique_constraint(:slug)
    |> Ecto.Changeset.unique_constraint(:repo_key)
    |> Ecto.Changeset.foreign_key_constraint(:repo_node_id)
    |> Ecto.Changeset.foreign_key_constraint(:space_id, name: :projects_space_wall)
  end

  @doc """
  A project that changes domain leaves its space, since a space sits on one
  side of the wall (`Ontic.Spaces`).
  """
  @spec leave_space(Ecto.Changeset.t()) :: Ecto.Changeset.t()
  def leave_space(changeset) do
    if Ecto.Changeset.get_change(changeset, :domain) && changeset.data.space_id,
      do: Ecto.Changeset.put_change(changeset, :space_id, nil),
      else: changeset
  end

  defp new_lead(%{changes: %{lead_agent_id: _agent}} = changeset)
       when not is_map_key(changeset.changes, :lead_thread_id),
       do: Ecto.Changeset.put_change(changeset, :lead_thread_id, nil)

  defp new_lead(changeset), do: changeset

  defp trim(nil), do: nil

  defp trim(text) do
    case String.trim(text) do
      "" -> nil
      text -> text
    end
  end

  defp expand_workdir(<<prefix, _::binary>> = path) when prefix in [?/, ?~],
    do: Path.expand(path)

  defp expand_workdir(path), do: path
end
