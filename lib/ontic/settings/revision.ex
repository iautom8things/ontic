defmodule Ontic.Settings.Revision do
  @moduledoc "Immutable settings for one workspace or project version."
  use Ontic, :schema
  use Ontic.Ledger.Schema, system_only: [:scope, :values], topics: ["settings", :project]

  schema "setting_revisions" do
    field :scope, :string
    field :project_id, Ecto.UUID
    field :version, :integer
    field :values, :map, redact: true
    field :change_id, Ecto.UUID
    timestamps(updated_at: false)
  end

  def public_values(%__MODULE__{values: values}) do
    Map.take(Ontic.Settings.Schema.decode(values), Map.keys(Ontic.Settings.Schema.defaults()))
  end
end
