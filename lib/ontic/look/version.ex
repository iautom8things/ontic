defmodule Ontic.Look.Version do
  @moduledoc """
  One immutable row of `look_versions`: version `n` and its revision, the change that wrote it, who
  made it, what it did, the ask and the route it came by, and its diff, a list
  of `%{"token" => name, "light" => [from, to], "dark" => [from, to]}` or
  `%{"token" => name, "value" => [from, to]}`. Each from is the value the
  token held at commit. Postgres refuses UPDATE and DELETE on the table.
  """
  use Ontic, :schema

  @type t :: %__MODULE__{}

  use Ontic.Ledger.Schema,
    agent_writable: [:ask, :what],
    system_only: [:who, :via, :diff],
    topics: ["look"]

  schema "look_versions" do
    field :n, :integer
    field :revision, :integer, default: 0
    belongs_to :change, Ontic.Ledger.Change
    field :who, Ontic.Compat.LegacyOwner, current: "owner"
    field :what, :string
    field :ask, :string
    field :via, :string
    field :diff, {:array, :map}, default: []
    field :undoes, :integer
    field :restores, :integer

    timestamps(updated_at: false)
  end

  @doc "The names of the tokens a version changed."
  @spec tokens(t()) :: [String.t()]
  def tokens(%__MODULE__{diff: diff}), do: Enum.map(diff, & &1["token"])
end
