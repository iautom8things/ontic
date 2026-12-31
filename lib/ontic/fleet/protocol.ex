defmodule Ontic.Fleet.Protocol do
  @moduledoc """
  How new an Ontic is, in one number (ontic.access.req.peer_protocol_version).

  The snapshot sends it as `protocol_version`. A machine that wants something of another one asks
  `knows?/2` by the name of the step that brought it, and never compares numbers.

  A change that another machine has to know about, such as a new route or a new field, adds the
  next step at the end of `@steps`, and its lines with that number to
  test/support/peer_protocol.txt. Steps are never changed, taken out or given a new number. What a
  link may do and how a machine is set up are no steps. They stay capabilities of the snapshot.
  """

  # {number, name, what came with it}
  @steps [
    {1, :one_number, "The number itself, and all that a capability told before it."},
    {2, :card_files, "A file that a card names without a copy is copied when it is opened."}
  ]

  @version @steps |> List.last() |> elem(0)
  @numbers Map.new(@steps, fn {number, name, _what} -> {name, number} end)

  @doc "The number of this Ontic."
  @spec version() :: pos_integer()
  def version, do: @version

  @doc "Every step as its number, its name and what came with it, the oldest first."
  @spec steps() :: [{pos_integer(), atom(), String.t()}]
  def steps, do: @steps

  @doc """
  Whether `peer`, one of `Ontic.Fleet.Store`'s, has the step `name`. One that sends no number is
  older than all of them. A name that is no step raises.
  """
  @spec knows?(map() | nil, atom()) :: boolean()
  def knows?(peer, name) do
    needed = Map.fetch!(@numbers, name)

    case peer do
      %{snapshot: %{"protocol_version" => number}} when is_integer(number) -> number >= needed
      _older_or_unknown -> false
    end
  end
end
