defmodule Ontic.House.Run do
  @moduledoc """
  One run of Ontic's own model (ontic.house.req.daily_cap): what it did
  (`task`), for which thread or project, on which pick, and the error in
  words when it failed. The settings card counts today's and shows the
  last one; the daily cap counts them too. Not audited: a run changes
  nothing the owner wrote.
  """
  use Ontic, :schema

  @type t :: %__MODULE__{}

  schema "house_runs" do
    field :task, :string
    field :subject_id, Ecto.UUID
    field :harness, Ecto.Enum, values: [:claude, :codex]
    field :model, :string
    field :profile, :string
    field :error, :string
    # What a run that reads a reply said (`Ontic.House.Waits`).
    field :answer, :string
    timestamps(updated_at: false)
  end
end
