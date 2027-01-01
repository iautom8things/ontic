defmodule Ontic.Fleet.Copies.Kept do
  @moduledoc """
  A record of the temporary machine `machine` that this one keeps: `body` is the JSON text as it
  came, and `sha256` is of that text. Nothing deletes one by itself.
  """
  use Ecto.Schema

  @primary_key false
  schema "kept_copies" do
    field :machine, :string, primary_key: true
    field :kind, :string, primary_key: true
    field :key, :string, primary_key: true
    field :domain, Ecto.Enum, values: [:work, :personal]
    field :version, :string
    field :sha256, :string
    field :body, :string
    field :at, :utc_datetime_usec
  end
end
