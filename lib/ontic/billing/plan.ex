defmodule Ontic.Billing.Plan do
  @moduledoc """
  One thing the owner pays for (ontic.billing.rows): a subscription with a fee for each month
  (`flat`), or a key whose use is billed by the token (`metered`). `domain` says whose money it is.
  """
  use Ontic, :schema

  @type t :: %__MODULE__{}

  schema "billing_plans" do
    field :name, :string
    field :billing, Ecto.Enum, values: [:flat, :metered]
    field :domain, Ecto.Enum, values: [:work, :personal]
    has_many :prices, Ontic.Billing.Price
    has_many :logins, Ontic.Billing.Login
    timestamps()
  end
end
