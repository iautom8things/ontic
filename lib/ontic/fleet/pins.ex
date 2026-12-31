defmodule Ontic.Fleet.Pins do
  @moduledoc """
  Which projects of linked machines stand in this machine's sidebar
  (ontic.web.project.req.linked_pin). Each does until the owner unpins it here, so only those
  have a row. Nothing of it goes to the other machine.
  """
  use Ontic, :schema

  import Ecto.Query, only: [from: 2]

  alias Ontic.Fleet.Peer
  alias Ontic.Repo

  @type project :: {instance :: String.t(), slug :: String.t()}

  schema "unpinned_linked_projects" do
    field :instance, :string
    field :slug, :string
    timestamps(updated_at: false)
  end

  @doc "The projects that the owner unpinned."
  @spec unpinned() :: MapSet.t(project())
  def unpinned, do: MapSet.new(Repo.all(from p in __MODULE__, select: {p.instance, p.slug}))

  @spec pinned?(project()) :: boolean()
  def pinned?({instance, slug}),
    do: not Repo.exists?(from p in __MODULE__, where: p.instance == ^instance and p.slug == ^slug)

  @doc "Pins or unpins a project. Every open page draws its sidebar again."
  @spec pin(project(), boolean()) :: :ok
  def pin({instance, slug}, true) do
    Repo.delete_all(from p in __MODULE__, where: p.instance == ^instance and p.slug == ^slug)
    tell(instance)
  end

  def pin({instance, slug}, false) do
    Repo.insert!(%__MODULE__{instance: instance, slug: slug},
      on_conflict: :nothing,
      conflict_target: [:instance, :slug]
    )

    tell(instance)
  end

  defp tell(instance) do
    Phoenix.PubSub.broadcast(Ontic.PubSub, Peer.topic(), {:fleet_changed, instance, :snapshot})
  end
end
