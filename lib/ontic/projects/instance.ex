defmodule Ontic.Projects.Instance do
  @moduledoc """
  An Ontic instance. Every project and node names its home instance; this
  host's own row has `self` true (`Ontic.Instances`).
  """
  use Ontic, :schema

  @type t :: %__MODULE__{}

  schema "instances" do
    field :name, :string
    field :host, :string
    field :self, :boolean, default: false
    field :domains, {:array, Ecto.Enum}, values: [:work, :personal], default: []
    field :last_seen_at, :utc_datetime_usec
    # Only on the machine that keeps its copies (`Ontic.Fleet.Copies.Retire`).
    field :retired_at, :utc_datetime_usec
    timestamps()
  end

  @doc "This host's row as its config describes it (`Ontic.Instances.Config`)."
  @spec local() :: t()
  def local do
    config = Ontic.Instances.Config.current()

    %__MODULE__{
      id: config.id,
      name: config.name,
      host: config.name,
      self: true,
      domains: config.domains
    }
  end
end
