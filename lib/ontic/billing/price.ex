defmodule Ontic.Billing.Price do
  @moduledoc "The fee of a plan for a month, from the month `from_month` on (ontic.billing.rows)."
  use Ontic, :schema

  @type t :: %__MODULE__{}

  schema "billing_plan_prices" do
    belongs_to :plan, Ontic.Billing.Plan
    field :from_month, :date
    field :usd, :float
    timestamps()
  end
end
