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

  alias Ontic.Fleet.{Line, Store}

  # {number, name, what came with it}
  @steps [
    {1, :one_number, "The number itself, and all that a capability told before it."},
    {2, :card_files, "A file that a card names without a copy is copied when it is opened."},
    {3, :tickets_event, "Its event stream says when a ticket or a board there changed."},
    {4, :setup_pages, "Its setup pages open in a frame on a machine that manages it."},
    {5, :machine_names, "Its snapshot says which machine each of its names stands for."},
    {6, :card_source, "It gives what an answer about a card is read from to a login elsewhere."},
    {7, :project_clone, "It clones the repository of a project that is set up there."},
    {8, :answered_cards, "It lists what was answered in a thread, a page at a time."},
    {9, :card_move,
     "It fetches a thread of another machine when its owner taps a card of it here."},
    {10, :card_update,
     "It says which machines its Update covers, and does it for a card of another machine."},
    {11, :restarting, "It takes from a machine that connects to it that this one restarts."},
    {12, :copies, "A temporary machine gives its records to the one that keeps its copies."},
    {13, :copy_transcripts, "It gives that one its transcripts too, a piece at a time."},
    {14, :terminals, "It shows the terminals of its threads to a link that the owner allows it."},
    {15, :copy_next, "It says which transcript waits to be copied."},
    {16, :thread_usage, "It says what a thread, and each worker and helper there, used."},
    {17, :usage_entries, "It gives what its sessions used, for sums over several machines."},
    {18, :pull_usage, "It says what the work on a pull request used there."},
    {19, :copy_check, "It checks what another machine has of it, and hears what was not copied."},
    {20, :terminal_code, "It puts the code of a message beside a terminal of the thread."},
    {21, :terminal_run,
     "It runs that code at once where it may, and a thread's stream says how it ended."},
    {22, :teardown, "It says whether it can be torn down, and prepares for it."},
    {23, :folders, "It shows its folders to the owner who picks one there, and makes a new one."},
    {24, :project_folder,
     "It sets a project up in a folder that is no shared repo, or without a PM."},
    {25, :terminal_list, "It lists all its terminals for a link that the owner allows them."},
    {26, :address, "Its snapshot says at which address its own pages open in a browser."},
    {27, :ask_first,
     "What an agent starts there over the link asks first when the start says so with ask."}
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
  it: it sends no number. This is the one check for such a machine. One whose snapshot has not come
  yet is not among them.
  """
  @spec too_old?(map() | nil) :: boolean()
  def too_old?(%{snapshot: %{} = snapshot}), do: not is_integer(snapshot["protocol_version"])
  def too_old?(_unknown), do: false

  @doc """
  Whether a page here may offer what changes something on `peer`. One that is only read takes no
  act, however new it is. `Ontic.Fleet.Reach.no_acts/2` says why not.
  """
  @spec takes_acts?(map() | nil) :: boolean()
  def takes_acts?(peer), do: not Store.reads_only?(peer) and not too_old?(peer)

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

  @doc """
  Whether the linked machine `name` has the step `step`, for a start that must not go to one
  without it. A machine that only connects here sends no snapshot, so its open stream says its
  number. Nil while this machine has not heard from it.
  """
  @spec has?(String.t(), atom()) :: boolean() | nil
  def has?(name, step) do
    case {Line.protocol(name), Store.get(name)} do
      {nil, %{snapshot: %{}} = peer} -> knows?(peer, step)
      {nil, _not_heard} -> nil
      {number, _peer} -> number >= Map.fetch!(@numbers, step)
    end
  end
end
