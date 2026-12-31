defmodule Ontic.Fleet.Scheduler do
  @moduledoc """
  Which machine a start goes to (ontic.workers.scheduler,
  ontic.decision.where_work_starts). `choose/3` is one pure function: this
  machine, the linked ones and the start go in, and the machines to ask come
  out, in their order and each with its reason. This machine is always the last
  word: it stands in every list, so work that nobody takes starts here.

  Work moves by itself only when this machine is full. Heavy work, which builds
  or tests, then goes only to a machine with clearly more to give. Light work
  mostly waits for a model, so a free place and a usable login are enough. A
  start that is spread on purpose does not wait for a full machine.

  A value that is unknown never makes this machine full and never makes a linked
  one look better. The other machine still decides for itself
  (`Ontic.Workers.Admission`). Not to be mixed up with
  `Ontic.Workers.Placement`, which applies a worker's patch.
  """

  alias Ontic.Ops.Capacity
  alias Ontic.Workers.Admission

  # First guesses, to be set once real choices are on record.
  @cpu_free 0.15
  @clearly_more 2

  @typedoc """
  A machine as `choose/3` sees it. `places` is how many more workers it takes,
  or nil when unknown, as counted at `read_at`. `picks` is how many starts went to
  it in the last two minutes, which its readings may not show yet, and `held` how
  many of them `places` does not show either; `Ontic.Fleet.Scheduler.Picks` fills
  in both. `cpu_before` is the free share of
  this machine's CPU in the reading before the last. `takes?` says that a linked
  machine is online, new enough to answer a start and has a login for this one.
  """
  @type machine :: %{
          required(:name) => String.t(),
          required(:capacity) => Capacity.t(),
          required(:places) => integer() | nil,
          optional(:read_at) => integer() | nil,
          optional(:picks) => non_neg_integer(),
          optional(:held) => non_neg_integer(),
          optional(:cpu_before) => float() | nil,
          optional(:takes?) => boolean()
        }

  @typedoc """
  `how` is :auto for a start that names no machine and :spread for one sent out
  on purpose. `stays` is why a start may not leave this machine, or nil.
  """
  @type start :: %{
          required(:work) => :heavy | :light,
          required(:how) => :auto | :spread,
          optional(:stays) => String.t() | nil
        }

  @doc "The machines to ask for `start`, the first one first, as {name, why}."
  @spec choose(machine(), [machine()], start()) :: [{String.t(), String.t()}]
  def choose(here, _linked, %{stays: "" <> why}), do: [{here.name, why}]

  def choose(here, linked, %{how: :auto} = start) do
    case full(here) do
      nil ->
        [{here.name, "#{here.name} has room."}]

      full ->
        moved =
          for machine <- ranked(linked, start.work),
              better?(machine, here, start.work),
              do: {machine.name, "Started on #{machine.name}, #{full}."}

        moved ++ [{here.name, "No linked machine has clearly more room."}]
    end
  end

  def choose(here, linked, %{how: :spread} = start) do
    # This machine is one of them, and the last one asked when it has no room.
    chosen =
      for machine <- ranked([here | linked], start.work),
          place?(machine),
          do: {machine.name, "Spread on purpose."}

    if List.keymember?(chosen, here.name, 0),
      do: chosen,
      else: chosen ++ [{here.name, "No linked machine has room."}]
  end

  @doc """
  Why a start may not leave this machine, or nil: the `:stays` of `choose/3`.
  Each key left out is false.

    * `:named?` - this machine was asked for by its name
    * `:sent_here?` - another machine sent it, or the work it comes from
    * `:approved?` - it carries the number of an approval given here
    * `:refused?` - this machine refuses it, and its start here says why
    * `:board_here?` - only this machine can say which ticket is meant
    * `:worker_here?` - its worker waits or runs here
    * `:branch_here?` - its branch is in this machine's checkout with commits that
      were never pushed
    * `:base_unknown?` - it begins at a branch that is not known to be on origin
    * `:crosses?` - it crosses from one domain to the other
  """
  @spec stays(%{optional(atom()) => boolean()}) :: String.t() | nil
  def stays(start) do
    cond do
      start[:named?] -> "This machine was named."
      start[:sent_here?] -> "It came from another machine."
      start[:approved?] -> "It was approved on this machine."
      start[:refused?] -> "This machine refuses it."
      start[:board_here?] -> "Its board is on this machine."
      start[:worker_here?] -> "Its worker is on this machine."
      start[:branch_here?] -> "Its branch here has commits that were never pushed."
      start[:base_unknown?] -> "Its base branch is not known to be on origin."
      start[:crosses?] -> "It crosses between work and personal."
      true -> nil
    end
  end

  @doc "Why this machine is full, for the sentence a start answers with, or nil."
  @spec full(machine()) :: String.t() | nil
  def full(%{name: name} = here) do
    cond do
      not place?(here) -> "#{name} has no free place"
      low?(here.capacity.cpu_free) and low?(here[:cpu_before]) -> "#{name} is busy"
      true -> nil
    end
  end

  defp low?(free), do: is_number(free) and free < @cpu_free

  # The machines that may take this work, the one with the most to give first. One
  # whose capacity is unknown comes after them all.
  defp ranked(machines, work) do
    machines
    |> Enum.filter(&(Map.get(&1, :takes?, true) and suits?(&1, work)))
    |> Enum.sort_by(&{-(left(&1) || -1), &1.name})
  end

  defp suits?(_machine, :light), do: true
  defp suits?(machine, :heavy), do: Admission.short(machine.capacity) == nil

  defp better?(machine, _here, :light), do: place?(machine)

  defp better?(machine, here, :heavy) do
    theirs = left(machine)
    ours = if place?(here), do: left(here), else: 0

    place?(machine) and theirs != nil and ours != nil and theirs > 0 and
      theirs >= @clearly_more * ours
  end

  # An unknown count of places holds nobody back: the other machine says busy itself.
  defp place?(%{places: nil}), do: true

  defp place?(%{places: places} = machine),
    do: places - Map.get(machine, :held, picks(machine)) > 0

  # Each start of the last two minutes takes one core that the readings still call free.
  defp left(%{capacity: %{free_cores: nil}}), do: nil

  defp left(%{capacity: %{free_cores: free} = capacity} = machine),
    do: Capacity.effective(%{capacity | free_cores: max(free - picks(machine), 0.0)})

  defp picks(machine), do: Map.get(machine, :picks, 0)
end
