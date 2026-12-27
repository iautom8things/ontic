defmodule Ontic.Evals.Sweeps.Change do
  @moduledoc """
  One part of an agent's text that a sweep tried to do without (ontic.evals_sweeps).

  `part` and `text_digest` name the part and the whole text it was tried in,
  `model` the model it was tried on. `:waiting` waits on the owner's card.
  `saved_version` is the version their yes made, for Undo.
  """
  use Ontic, :schema

  @type t :: %__MODULE__{}

  schema "eval_sweep_changes" do
    field :agent_id, Ecto.UUID
    field :part, :string
    field :text_digest, :string
    field :model, :string

    field :status, Ecto.Enum,
      values: [:testing, :waiting, :saved, :skipped, :dropped],
      default: :testing

    field :saved_version, :integer
    belongs_to :sweep, Ontic.Evals.Sweeps.Sweep

    many_to_many :experiments, Ontic.Evals.Experiment,
      join_through: "eval_sweep_experiments",
      join_keys: [change_id: :id, experiment_id: :id]

    timestamps()
  end
end
