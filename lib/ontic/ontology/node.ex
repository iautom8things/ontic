defmodule Ontic.Ontology.Node do
  @moduledoc """
  A thing the ontology knows: a person, a project, a ticket. Nodes are
  unique per kind, domain and normalized name (`normalize/1`), carry their
  domain, and keep one global UUIDv7 identity with a home instance.
  `alias_keys` holds the aliases normalized, so a name resolves through an
  alias by index. A node merged into another is retired with
  `merged_into_id` naming the survivor.

  `live` and `accounts` are read-time only and never stored
  (`Ontic.Ontology.with_live/2`): a pull request's state as Ontic last saw
  it on GitHub, and the accounts linked to a person.
  """
  use Ontic, :schema

  use Ontic.Ledger.Schema,
    agent_writable: [:name, :aliases, :props],
    system_only: [:kind_key, :name_key, :domain, :alias_keys],
    topics: [:project, "nodes:global"]

  @type t :: %__MODULE__{}

  schema "nodes" do
    field :kind_key, :string
    field :name, :string
    field :name_key, :string
    field :aliases, {:array, :string}, default: []
    field :alias_keys, {:array, :string}, default: []
    field :domain, Ecto.Enum, values: [:work, :personal]
    field :project_id, Ecto.UUID
    field :home_instance_id, Ecto.UUID
    field :props, :map, default: %{}
    field :retired_at, :utc_datetime_usec
    field :merged_into_id, Ecto.UUID
    field :live, :map, virtual: true
    field :accounts, {:array, :map}, virtual: true, default: []
    timestamps()
  end

  @doc """
  The name nodes are unique by: trimmed, lower case, every run of
  whitespace one space, in Unicode NFC.
  """
  @spec normalize(String.t()) :: String.t()
  def normalize(name) do
    name
    |> String.normalize(:nfc)
    |> String.downcase()
    |> String.split()
    |> Enum.join(" ")
  end

  @doc "The alias keys of `aliases`: each normalized, blanks and repeats left out."
  @spec alias_keys([String.t()]) :: [String.t()]
  def alias_keys(aliases) do
    aliases
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&normalize/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end
end
