defmodule Ontic.Repo.SqliteJson do
  @moduledoc """
  The JSON library `ecto_sqlite3` stores maps and lists with. It writes nil as
  NULL, where Jason gives the text `null`, which `IS NULL`, `coalesce` and a
  partial index all miss. Every map and list column goes through here.
  """

  def encode!(nil), do: nil
  def encode!(value), do: Jason.encode!(value)

  # The adapter writes a migration's map default with this one.
  defdelegate encode_to_iodata!(value), to: Jason
  defdelegate decode(text), to: Jason
end
