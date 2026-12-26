defmodule Ontic.Domains.AccountMark do
  @moduledoc """
  The Work or Personal mark of one account, by the digest that names it on every
  machine (`Ontic.HostCatalog.Accounts`). `by_owner` says the owner chose it, here or on
  a linked machine, and `marked_at` when.
  """
  use Ecto.Schema

  use Ontic.Ledger.Schema, audited: false, system_only: [:key, :domain]

  @type t :: %__MODULE__{}

  @primary_key {:key, :string, autogenerate: false}
  schema "account_marks" do
    field :domain, Ecto.Enum, values: [:work, :personal]
    field :by_owner, :boolean
    field :marked_at, :utc_datetime_usec
  end
end
