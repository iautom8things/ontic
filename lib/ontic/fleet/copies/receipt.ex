defmodule Ontic.Fleet.Copies.Receipt do
  @moduledoc """
  What the machine `keeper` confirmed it has of a record of this temporary one: the version and
  the sha256 of the text it stored.
  """
  use Ecto.Schema

  @primary_key false
  schema "copy_receipts" do
    field :keeper, :string, primary_key: true
    field :kind, :string, primary_key: true
    field :key, :string, primary_key: true
    field :version, :string
    field :sha256, :string
    field :at, :utc_datetime_usec
  end
end
