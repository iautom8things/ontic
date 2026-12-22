defmodule Ontic.Sessions.Turn do
  @moduledoc """
  The record of one turn: its seq, who started it (for an agent on another
  machine, that machine and the agent's name too), when it started and
  ended, why it stopped and the usage the harness reported, and, from
  `Ontic.Turns`, the fact refs its answer cited and whether it was served
  refs and cited none (uncited). No text.
  """
  use Ontic, :schema

  @type t :: %__MODULE__{}

  schema "turns" do
    field :session_id, Ecto.UUID
    field :sender_session_id, Ecto.UUID
    field :sender_instance, :string
    field :sender_name, :string
    field :watch_id, Ecto.UUID
    field :watch_run, :integer
    field :via, :string
    field :project_id, Ecto.UUID
    field :seq, :integer
    field :by, Ontic.Compat.LegacyOwner, values: [:owner, :agent, :system, :peer]
    field :started_at, :utc_datetime_usec
    field :ended_at, :utc_datetime_usec
    field :stop_reason, Ontic.Compat.LegacyOwner, current: "ended_by_owner"
    field :usage, :map, default: %{}
    field :cited_refs, {:array, :string}, default: []
    field :uncited, :boolean, default: false
    timestamps()
  end
end
