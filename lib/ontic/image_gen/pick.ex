defmodule Ontic.ImageGen.Pick do
  @moduledoc """
  The owner's image generation setting, one row per host
  (ontic.tools.image_gen_setting): Auto, Off, or one profile to run on.
  The key can only be true, so the table holds at most one row, and the
  row is audited, so each change is one ledger change by the owner. With no
  row the setting reads Auto.
  """
  use Ontic, :schema

  use Ontic.Ledger.Schema,
    system_only: [:mode, :harness, :profile, :model],
    topics: ["house"]

  @type t :: %__MODULE__{}

  @primary_key {:id, :boolean, autogenerate: false}
  schema "image_gen" do
    field :mode, Ecto.Enum, values: [:auto, :custom, :off]
    field :harness, Ecto.Enum, values: [:codex, :grok, :antigravity]
    field :profile, :string
    field :model, :string
    timestamps()
  end

  @doc "`row` set to `mode` on `harness` and `profile`, both nil unless custom."
  @spec change(t(), :auto | :custom | :off, atom() | nil, String.t() | nil) :: Ecto.Changeset.t()
  def change(row, mode, harness, profile) do
    row
    |> Ecto.Changeset.change(mode: mode, harness: harness, profile: profile, model: nil)
    |> Ecto.Changeset.check_constraint(:profile, name: :image_gen_custom_names_profile)
  end
end
