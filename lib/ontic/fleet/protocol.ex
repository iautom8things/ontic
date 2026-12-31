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

  alias Ontic.Fleet.Store

  # {number, name, what came with it}
  @steps [
    {1, :one_number, "The number itself, and all that a capability told before it."},
    {2, :card_files, "A file that a card names without a copy is copied when it is opened."},
    {3, :tickets_event, "Its event stream says when a ticket or a board there changed."},
    {4, :setup_pages, "Its setup pages open in a frame on a machine that manages it."},
    {5, :machine_names, "Its snapshot says which machine each of its names stands for."}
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
  Whether `peer`, one of `Ontic.Fleet.Store`'s, has to be updated before this Ontic can work with
  it: it sends no number, and not the last capability that was needed before there was one. This is
  the one check for such a machine. One whose snapshot has not come yet is not among them, and
  neither is one that is only read: its snapshot is kept without `start_host`, as without all that
  stands for an act.
  """
  @spec too_old?(map() | nil) :: boolean()
  def too_old?(%{snapshot: %{} = snapshot} = peer) do
    not is_integer(snapshot["protocol_version"]) and not capable?(snapshot, "start_host") and
      not Store.reads_only?(peer)
  end

  def too_old?(_unknown), do: false

  @doc """
  Whether a page here may offer what changes something on `peer`. One that is only read takes no
  act, however new it is. `Ontic.Fleet.Reach.no_acts/2` says why not.
  """
  @spec takes_acts?(map() | nil) :: boolean()
  def takes_acts?(peer), do: not Store.reads_only?(peer) and not too_old?(peer)

  @doc """
  Whether `peer` has what `capability` said, for the two that came between those that every
  machine has and the number: `project_autonomy` and `repos`. It goes when all send the number.
  """
  @spec had?(map() | nil, String.t()) :: boolean()
  def had?(%{snapshot: %{} = snapshot} = peer, capability)
      when capability in ~w(project_autonomy repos),
      do: knows?(peer, :one_number) or capable?(snapshot, capability)

  def had?(_unknown, _capability), do: false

  defp capable?(snapshot, capability),
    do: get_in(snapshot, ["capabilities", capability]) == true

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
