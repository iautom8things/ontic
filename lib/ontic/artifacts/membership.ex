defmodule Ontic.Artifacts.Membership do
  @moduledoc "An artifact keeps every publishing session, even when a later publish replaces its props."
  use Ontic, :schema

  schema "artifact_memberships" do
    field :artifact_id, Ecto.UUID
    field :session_id, Ecto.UUID
    field :project_id, Ecto.UUID
    field :agent_id, Ecto.UUID
    field :turn, :integer
  end

  def record(artifact, session, seq) do
    Ontic.Repo.insert!(
      %__MODULE__{
        artifact_id: artifact.id,
        session_id: session.id,
        project_id: session.project_id,
        agent_id: session.agent_id,
        turn: seq
      },
      conflict_target: [:artifact_id, :session_id],
      on_conflict: {:replace, [:turn]}
    )
  end
end
