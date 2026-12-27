defmodule Ontic.Evals.Sweeps.Sweep do
  @moduledoc """
  A sweep the owner set up over an agent's text (ontic.evals_sweeps): the suite
  whose tasks test it, the routine that starts it, and in `parts` the digests
  of the parts it may try without. A part that is not named is never left out.
  """
  use Ontic, :schema

  @type t :: %__MODULE__{}

  schema "eval_sweeps" do
    field :agent_id, Ecto.UUID
    field :schedule_id, Ecto.UUID
    field :parts, {:array, :string}, default: []
    belongs_to :suite, Ontic.Evals.Suite
    timestamps()
  end
end
