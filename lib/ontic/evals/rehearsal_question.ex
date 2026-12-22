defmodule Ontic.Evals.RehearsalQuestion do
  @moduledoc """
  One of a project's 3 rehearsal questions (ontic.evals.rehearsal_kept_apart):
  agent-written, drawn from a ticket on a configured bw board, and stored
  apart from the owner's questions so a rehearsal never spends their set. It
  carries its own accepted sources, which only a rehearsal answer's mark
  writes.
  """
  use Ontic, :schema

  use Ontic.Ledger.Schema,
    agent_writable: [:text],
    system_only: [:board, :ticket],
    topics: [:project]

  @type t :: %__MODULE__{}

  schema "eval_rehearsal_questions" do
    field :project_id, Ecto.UUID
    field :n, :integer
    field :text, :string
    field :board, :string
    field :ticket, :string
    field :accepted_source_ids, {:array, Ecto.UUID}, default: []
    field :accepted_answer_id, Ecto.UUID
    timestamps()
  end
end
