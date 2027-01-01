defmodule Ontic.Billing.Period do
  @moduledoc """
  A month of a plan (ontic.billing.rows). `entered_usd` is what the owner entered for the whole
  month. Once `closed_at` is set, the other numbers are what `Ontic.Billing.Month` sums for good.
  `extra_usd` is nil when the login did not say it, and `outside_usd` is the part of it from times
  Ontic counted nothing in.
  """
  use Ontic, :schema

  @type t :: %__MODULE__{}

  schema "billing_periods" do
    belongs_to :plan, Ontic.Billing.Plan
    field :month, :date
    field :entered_usd, :float
    field :closed_at, :utc_datetime_usec
    field :fee_usd, :float
    field :extra_usd, :float
    field :outside_usd, :float
    field :list_usd, :float
    timestamps()
  end
end
