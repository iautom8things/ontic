defmodule Ontic.Fleet.Copies.CheckpointRecord do
  @moduledoc """
  The summary Ontic kept of a session as it ended or went to rest: what it was about, what was
  open, and what its watches found. Antigravity and Grok go on from it when their conversation
  cannot be resumed. Its words were checked for secrets before they were saved.
  """
  @behaviour Ontic.Fleet.Copies.Kind

  import Ecto.Query

  alias Ontic.Context.Checkpoint
  alias Ontic.Fleet.Copies.Row
  alias Ontic.Projects.Project
  alias Ontic.Repo
  alias Ontic.Sessions.Session

  @here ~w(__struct__ __meta__)a

  @impl true
  def name, do: "checkpoint"

  @impl true
  def rows(domain) do
    personal =
      dynamic(
        [c, s, p],
        c.domain == :personal or s.domain == :personal or p.domain == :personal
      )

    from(c in Checkpoint,
      left_join: s in Session,
      on: s.id == c.session_id,
      left_join: p in Project,
      on: p.id == c.project_id
    )
    |> Row.rows(personal, domain)
  end

  @impl true
  def bodies(keys) do
    for one <- Repo.all(from c in Checkpoint, where: c.id in ^keys),
        into: %{},
        do: {one.id, Map.drop(one, @here)}
  end
end
