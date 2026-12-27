defmodule Ontic.Evals.Check do
  @moduledoc """
  What one check said about one trial (ontic.decision.evals). `passed` is nil when the check
  could not tell. A row is never changed: a corrected check judges the kept evidence again and
  adds a row with a higher `checker_version`.
  """
  use Ontic, :schema

  @type t :: %__MODULE__{}

  schema "eval_checks" do
    field :name, :string
    field :main, :boolean, default: false
    field :forbidden, :boolean, default: false
    field :passed, :boolean
    field :checked_by, Ecto.Enum, values: [:code, :judge, :owner], default: :code
    field :checker_version, :integer, default: 1
    belongs_to :trial, Ontic.Evals.Trial
    timestamps()
  end
end
