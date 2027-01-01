defmodule Ontic.Agents.Agent do
  @moduledoc """
  An agent: its slug, name, kind, project (or none), the number of its
  current version and, for a chat agent, its icon pick. The definition lives
  in `Ontic.Agents.Version`.

  `settled_at` and `snoozed_until` put a chat agent's canonical chat away, as
  a thread's do (`Ontic.Agents.settle/2`, `Ontic.Agents.snooze/3`), and
  `pinned_at` keeps it on top (`Ontic.Agents.pin/2`). None of them is cast.
  """
  use Ontic, :schema

  import Ecto.Query, only: [from: 2]

  alias Ontic.Agents.Icon

  use Ontic.Ledger.Schema,
    agent_writable: [:slug, :name],
    system_only: [
      :kind,
      :icon_shape,
      :icon_hue,
      :archived_at,
      :rest,
      :settled_at,
      :snoozed_until,
      :pinned_at,
      :follows_pick
    ],
    topics: ["agents"]

  @type t :: %__MODULE__{}

  schema "agents" do
    field :slug, :string
    field :name, :string
    field :kind, Ecto.Enum, values: [:chat, :worker_template, :system]
    field :project_id, Ecto.UUID
    field :version, :integer
    field :icon_shape, :string
    field :icon_hue, :string
    field :archived_at, :utc_datetime_usec
    # Set while the owner uses the chief of staff of another machine (`Ontic.Agents.Rest`).
    field :rest, :map
    field :settled_at, :utc_datetime_usec
    field :snoozed_until, :utc_datetime_usec
    field :pinned_at, :utc_datetime_usec
    # Whether its new threads and workers start on the owner's pick for them
    # (`Ontic.StartModels`). False once somebody chose what it runs on.
    field :follows_pick, :boolean, default: false
    timestamps()
  end

  @doc """
  The changeset for a new agent or a change to one. Inserting a new chat
  agent stores its icon pick as `icon_shape` and `icon_hue`, taken inside
  the insert's transaction against the chat agents there are then
  (ontic.web.shell.req.pick_stored). Nothing changes a pick after that, and
  a template or system agent gets none.
  """
  def changeset(agent, attrs) do
    agent
    |> Ecto.Changeset.cast(attrs, [:slug, :name, :kind, :project_id])
    |> Ecto.Changeset.update_change(:name, &clean_name/1)
    |> Ecto.Changeset.validate_required([:slug, :name, :kind])
    |> Ecto.Changeset.validate_change(:name, fn :name, name ->
      if Ontic.Identity.owner_name?(name), do: [name: "is reserved"], else: []
    end)
    |> Ecto.Changeset.validate_format(:slug, ~r/\A[a-z0-9][a-z0-9-]*\z/)
    |> Ecto.Changeset.unique_constraint(:slug)
    |> Ecto.Changeset.prepare_changes(&put_icon/1)
  end

  @doc "The one-line name used in a prompt's sender header."
  def clean_name(name) do
    name
    |> String.replace(~r/[\[\]]/u, "")
    |> String.replace(~r/\R/u, " ")
    |> String.trim()
    |> String.slice(0, 60)
    |> String.trim_trailing()
  end

  defp put_icon(%Ecto.Changeset{action: :insert} = changeset) do
    case Ecto.Changeset.get_field(changeset, :kind) do
      :chat ->
        agents = changeset.repo.all(from a in __MODULE__, order_by: [asc: a.inserted_at])
        pick = Icon.next(Ecto.Changeset.get_field(changeset, :slug), agents)
        Ecto.Changeset.change(changeset, Icon.to_fields(pick))

      _template_or_system ->
        changeset
    end
  end

  defp put_icon(changeset), do: changeset
end
