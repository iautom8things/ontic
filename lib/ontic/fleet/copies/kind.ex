defmodule Ontic.Fleet.Copies.Kind do
  @moduledoc """
  One kind of record that a temporary machine has copied to the machine that keeps its copies
  (ontic.platform.copy_receipts), such as the use of each session. A kind says what there is and
  what stands in it. `Ontic.Fleet.Copies.Receipts` finds what has no receipt yet.

  The kinds are `config :ontic, Ontic.Fleet.Copies, kinds: [...]`. Both machines need the kind
  for it to be copied. Most are rows of a table (`Ontic.Fleet.Copies.Row`).
  """

  @doc "The name that goes over the link. It never changes."
  @callback name() :: String.t()

  @doc """
  All records of `domain`, as a query that selects `key` and `version`, both text. The key names
  a record for good. The version changes with each change of it, so a changed record is copied
  again.
  """
  @callback rows(domain :: :work | :personal) :: Ecto.Query.t()

  @doc "What stands in the records `keys`, by key, as maps that go into JSON. One that is gone is left out."
  @callback bodies(keys :: [String.t()]) :: %{String.t() => map()}
end
