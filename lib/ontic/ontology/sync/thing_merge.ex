defmodule Ontic.Ontology.Sync.ThingMerge do
  @moduledoc """
  That two things are one, or are two again, as each machine says it for a project
  (`Ontic.Ontology.Sync.Things`). Ids differ per machine, so the names say it.

  `rev` counts each merge and each take back. Odd means merged and even means apart, so two
  machines never say the opposite with one count. `stays_key` is nil for the project's own
  thing. `elsewhere` says that the one that stays is the own thing of another project, the only
  kind of thing that can get another name later.

  The rest is this machine's own: `acted` is the count it acted on, `goes_id` and `stays_id`
  the things here, `added` the other name the thing that stays got when the one that goes is
  not here, and `secret` what the secret scan said of the names, nil before it ran.
  """
  use Ontic, :schema

  @type t :: %__MODULE__{}

  @primary_key false
  schema "fact_sync_merges" do
    field :project_id, Ecto.UUID, primary_key: true
    field :kind_key, :string, primary_key: true
    field :goes_key, :string, primary_key: true
    field :domain, Ecto.Enum, values: [:work, :personal]
    field :goes_name, :string
    field :stays_key, :string
    field :stays_name, :string
    field :elsewhere, :boolean, default: false
    field :rev, :integer
    field :acted, :integer, default: 0
    field :goes_id, Ecto.UUID
    field :stays_id, Ecto.UUID
    field :added, :string
    field :secret, :boolean
  end
end
