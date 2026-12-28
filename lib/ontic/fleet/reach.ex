defmodule Ontic.Fleet.Reach do
  @moduledoc """
  Why a linked machine is out of reach, in plain words
  (ontic.platform.fleet_reason). The store keeps the last line ssh gave, and
  `Ontic.Fleet.SshWords` says it.
  """
  alias Ontic.Fleet.{SshWords, Store}

  @doc "Why `peer` is offline, or nil while it is not or nothing failed yet."
  @spec why(map() | nil) :: String.t() | nil
  def why(%{enabled: false}), do: nil

  def why(%{status: :offline, error: line, name: name}) when is_binary(line),
    do: SshWords.words(line, name)

  def why(_peer), do: nil

  @doc "Why the machine called `name` is offline, or `otherwise` when nothing is known."
  @spec why(String.t(), String.t()) :: String.t()
  def why(name, otherwise), do: why(Store.get(name)) || otherwise
end
