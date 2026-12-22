defmodule Ontic.Evals.Slide do
  @moduledoc """
  A recorded slide: the verdict may pass without this harness's run
  (ontic.evals.grading_verdict). Only Grok can slide; Postgres refuses any
  other harness too.
  """
  use Ontic, :schema

  use Ontic.Ledger.Schema, system_only: [:harness], topics: [:project]

  @type t :: %__MODULE__{}

  schema "eval_slides" do
    field :project_id, Ecto.UUID
    field :harness, Ecto.Enum, values: [:grok]
    field :recorded_at, :utc_datetime_usec
    timestamps()
  end
end
