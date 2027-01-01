defmodule Ontic.Billing.Reading do
  @moduledoc """
  What a login said at `read_at` (ontic.billing.rows): its extra use in dollars since the month
  began, nil when it does not say it in dollars, and how full its week is.
  """
  use Ontic, :schema

  @type t :: %__MODULE__{}

  schema "usage_readings" do
    field :harness, :string
    field :account_key, :string
    field :profile, :string
    field :read_at, :utc_datetime_usec
    field :extra_usd, :float
    field :week_percent, :float
    timestamps()
  end
end
