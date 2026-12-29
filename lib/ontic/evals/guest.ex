defmodule Ontic.Evals.Guest do
  @moduledoc """
  A trial that runs here for a linked machine (`Ontic.Evals.Guests`). Its id is the trial's id
  there, so one that is asked for twice runs once.

  `:stopped` is one that was stopped before it began, also before it was asked for, and `:taken`
  one whose result the other machine has. The row holds marks and numbers. Texts lie in a folder.
  """
  use Ontic, :schema

  @type t :: %__MODULE__{}

  schema "eval_guests" do
    field :peer, :string
    field :domain, Ecto.Enum, values: [:work, :personal]
    field :experiment_id, Ecto.UUID

    field :state, Ecto.Enum,
      values: [:accepted, :running, :ended, :taken, :stopped],
      default: :accepted

    field :session_id, Ecto.UUID
    field :result, :map
    timestamps()
  end
end
