defmodule Ontic.House.Pick do
  @moduledoc """
  The owner's pick of Ontic's own model, one row per host
  (ontic.house.req.pick): the harness, the model and the profile it runs
  on. The key can only be true, so the table holds at most one row, and
  the row is audited, so each pick is one ledger change by the owner. With
  no row Ontic runs its default (`Ontic.House.default_pick/0`).
  """
  use Ontic, :schema

  use Ontic.Ledger.Schema,
    system_only: [:harness, :model, :profile],
    topics: ["house"]

  @type t :: %__MODULE__{}

  @primary_key {:id, :boolean, autogenerate: false}
  schema "house_model" do
    field :harness, Ecto.Enum, values: [:claude, :codex]
    field :model, :string
    field :profile, :string
    timestamps()
  end
end
