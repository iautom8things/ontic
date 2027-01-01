defmodule Ontic.Usage.LinkedMachine do
  @moduledoc """
  A machine whose use is here too (ontic.usage.linked). `id` is its install's own, `name` what it
  is called here, `domains` those it was read for, and the other two say how far. The row stays
  when the link ends, so that its use keeps a name.
  """
  use Ontic, :schema

  @type t :: %__MODULE__{}

  @primary_key {:id, Ecto.UUID, autogenerate: false}
  schema "usage_machines" do
    field :name, :string
    field :domains, {:array, Ecto.Enum}, values: [:work, :personal]
    field :entries_at, :utc_datetime_usec
    field :links_id, Ecto.UUID
    timestamps()
  end
end
