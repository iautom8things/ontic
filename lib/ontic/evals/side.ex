defmodule Ontic.Evals.Side do
  @moduledoc """
  One of the two texts of an experiment (ontic.decision.evals), frozen in a file when the
  experiment is made.

  `launch_digest` covers all that Ontic sends on this side. `layers` keeps, under `"sent"`, the
  name, digest and bytes of each layer in the order it is sent, so a page can say which differs.
  """
  use Ontic, :schema

  @type t :: %__MODULE__{}

  schema "eval_sides" do
    field :name, Ecto.Enum, values: [:today, :changed]
    field :text_path, :string
    field :text_digest, :string
    field :launch_digest, :string
    field :layers, :map, default: %{}
    belongs_to :experiment, Ontic.Evals.Experiment
    timestamps()
  end
end
