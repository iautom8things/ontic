defmodule Ontic.Settings.Head do
  @moduledoc "The current immutable revision for a settings scope."
  use Ontic, :schema
  use Ontic.Ledger.Schema, system_only: [:scope], topics: ["settings", :project]

  schema "setting_heads" do
    field :scope, :string
    field :project_id, Ecto.UUID
    field :revision_id, Ecto.UUID
    timestamps()
  end

  def current(scope) do
    Ontic.Repo.get_by(revisions(), scope: scope)
  end

  def revisions do
    import Ecto.Query
    from r in Ontic.Settings.Revision, join: h in __MODULE__, on: h.revision_id == r.id
  end
end
