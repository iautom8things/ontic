defmodule Ontic.Settings.SessionRef do
  @moduledoc "Pins the settings revisions in force when a session started."
  use Ontic, :schema
  use Ontic.Ledger.Schema, topics: [:project]

  schema "session_setting_refs" do
    field :session_id, Ecto.UUID
    field :project_id, Ecto.UUID
    field :revision_id, Ecto.UUID
    timestamps(updated_at: false)
  end

  def for_session(id) do
    import Ecto.Query

    Ontic.Repo.all(
      from ref in __MODULE__, where: ref.session_id == ^id, order_by: ref.inserted_at
    )
  end
end
