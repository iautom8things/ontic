defmodule Ontic.Sentry.Link do
  @moduledoc """
  One Sentry project in one environment that a project of Ontic watches (ontic.sentry.rows).

  `home_machine` alone writes its rows, and `home_gen` is the number of that ownership.
  `wish_gen`, `last_obs` and the baseline are its `Ontic.Sentry.Place`. `claims_remote` is the
  repository of the claims board, the same on every machine. `settings` holds only
  what differs from `Ontic.Sentry.State.defaults/0`. An ended link keeps its row, and linking the
  same Sentry project again opens that row.
  """
  use Ontic, :schema

  @type t :: %__MODULE__{}

  schema "sentry_project_links" do
    belongs_to :project, Ontic.Projects.Project
    field :home_machine, :string
    field :home_gen, :integer
    belongs_to :source, Ontic.Events.Source
    field :tenant, :string
    field :sentry_project_id, :string
    field :sentry_project_slug, :string
    field :environment, :string
    field :status, Ecto.Enum, values: [:seeding, :shadow, :active, :paused, :ended]
    field :board, :string
    field :claims_board, :string
    field :claims_remote, :string
    field :claim_ticket_id, :string
    field :claim_checked_at, :utc_datetime_usec
    field :wish_gen, :integer, default: 1
    field :last_obs, :integer, default: 0
    field :baseline_at, :utc_datetime_usec
    field :baseline_ids, {:array, :string}, default: []
    field :baseline_obs, :integer
    field :settings, :map, default: %{}
    field :noise, {:array, :map}, default: []
    field :follows, {:array, :map}, default: []
    field :changes, {:array, :map}, default: []
    field :place, :map, default: %{}
    field :facts, :map, default: %{}
    field :facts_at, :utc_datetime_usec
    field :last_n, :integer, default: 0
    field :last_state_at, :utc_datetime_usec
    field :gap_since, :utc_datetime_usec
    field :next_ask_at, :utc_datetime_usec
    field :urgent_ask_at, :utc_datetime_usec
    field :days, :map, default: %{}
    field :shadow_at, :utc_datetime_usec
    field :active_at, :utc_datetime_usec
    field :away_since, :utc_datetime_usec
    field :ended_at, :utc_datetime_usec
    field :end_reason, :string
    timestamps()
  end
end
