defmodule Ontic.Ontology.RuntimeBinding do
  @moduledoc "Latest rule evaluation for one managed operation. Never stores decision text."
  use Ontic, :schema

  schema "runtime_bindings" do
    field :operation, :string
    field :operation_id, :string
    field :project_id, Ecto.UUID
    field :harness, :string
    field :profile, :string
    field :model, :string
    field :revisions, :map
    field :blocked, :boolean
    timestamps()
  end

  def get!(operation, id) do
    Ontic.Repo.get_by!(__MODULE__, operation: to_string(operation), operation_id: id)
  end

  def save(operation, id, project_id, pick, revisions, blocked) do
    now = DateTime.utc_now()

    row = %{
      id: Ecto.UUID.generate(version: 7),
      operation: to_string(operation),
      operation_id: id,
      project_id: project_id,
      harness: pick.harness && to_string(pick.harness),
      profile: pick.profile,
      model: pick.model,
      revisions: revisions,
      blocked: blocked,
      inserted_at: now,
      updated_at: now
    }

    Ontic.Repo.insert_all(__MODULE__, [row],
      conflict_target: [:operation, :operation_id],
      on_conflict: {:replace_all_except, [:id, :operation, :operation_id, :inserted_at]}
    )
  end
end
