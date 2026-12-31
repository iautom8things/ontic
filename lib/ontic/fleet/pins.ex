defmodule Ontic.Fleet.Pins do
  @moduledoc """
  Which projects of linked machines stand in this machine's sidebar
  (ontic.web.project.req.linked_pin): those pinned on their own machine, until the owner pins or
  unpins one here. Only such a one has a row, and nothing of it goes to the other machine.
  """
  use Ontic, :schema

  import Ecto.Query, only: [from: 2]

  alias Ontic.Fleet.Peer
  alias Ontic.Repo

  @type project :: {instance :: String.t(), slug :: String.t()}

  schema "unpinned_linked_projects" do
    field :instance, :string
    field :slug, :string
    field :pinned, :boolean, default: false
    timestamps(updated_at: false)
  end

  @doc "The projects that the owner pinned or unpinned here, each with whether it is pinned."
  @spec chosen() :: %{project() => boolean()}
  def chosen,
    do: Map.new(Repo.all(from p in __MODULE__, select: {{p.instance, p.slug}, p.pinned}))

  @doc "Whether a project stands in the sidebar here. `there?` says whether it is pinned on its machine."
  @spec pinned?(project(), boolean()) :: boolean()
  def pinned?({instance, slug}, there?) do
    here =
      Repo.one(
        from p in __MODULE__,
          where: p.instance == ^instance and p.slug == ^slug,
          select: p.pinned
      )

    if here == nil, do: there?, else: here
  end

  @doc "Pins or unpins a project here. Every open page draws its sidebar again."
  @spec pin(project(), boolean()) :: :ok
  def pin({instance, slug}, pinned?) do
    Repo.insert!(%__MODULE__{instance: instance, slug: slug, pinned: pinned?},
      on_conflict: {:replace, [:pinned]},
      conflict_target: [:instance, :slug]
    )

    Phoenix.PubSub.broadcast(Ontic.PubSub, Peer.topic(), {:fleet_changed, instance, :snapshot})
  end
end
