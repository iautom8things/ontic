defmodule Ontic.Billing.Login do
  @moduledoc """
  A login whose use a plan pays for (ontic.billing.rows). It is an account, by its key, or a
  profile, for the use that names no account: Antigravity's, and turns from before Ontic kept it.
  """
  use Ontic, :schema

  @type t :: %__MODULE__{}

  schema "billing_plan_logins" do
    belongs_to :plan, Ontic.Billing.Plan
    field :harness, :string
    field :account_key, :string
    field :profile, :string
    timestamps()
  end
end
