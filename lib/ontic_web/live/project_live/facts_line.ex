defmodule OnticWeb.ProjectLive.FactsLine do
  @moduledoc """
  The one line of a project's page about its facts on the linked machines
  (ontic.web.project.req.facts_line).

  `Ontic.Fleet.FactSync` knows how the project stands with each machine. `put/2` reads that
  and `read/2` makes the words. The page draws nothing while the sync is off, while no machine
  has said anything about the project, and for a machine that does not have it.

  A run follows each change of a fact, so the line speaks of one only after a tap that asked
  for it: Set up on a machine, or a move of the PM (`await/2`).
  """
  import Phoenix.Component, only: [assign: 2]
  import Phoenix.LiveView, only: [put_flash: 3]

  alias Ontic.Fleet.FactSync
  alias Ontic.Fleet.FactSync.Match
  alias Ontic.Ontology.Sync
  alias Ontic.Stamp

  @typedoc "How the project stands with one machine, and whether to say that a run goes on."
  @type standing :: %{
          required(:machine) => String.t(),
          required(:at) => DateTime.t() | nil,
          required(:state) => :same | :held | :apart,
          required(:reason) => Match.reason() | nil,
          required(:held) => FactSync.held(),
          required(:running?) => boolean(),
          optional(atom()) => term()
        }

  @typedoc """
  `more` has one entry for each machine: its name and what there is to say, in sentences.
  `kept` are the facts that the secret scan keeps on this machine.
  """
  @type t :: %{
          says: String.t(),
          at: String.t() | nil,
          running?: boolean(),
          conflicts: non_neg_integer(),
          more: [%{machine: String.t(), says: [String.t()]}],
          kept: [%{ref: String.t(), rule: String.t()}]
        }

  @doc "Hears of each run."
  @spec subscribe() :: :ok
  def subscribe do
    if FactSync.on?(), do: Phoenix.PubSub.subscribe(Ontic.PubSub, FactSync.topic())
    :ok
  end

  @doc "Says from now on when a run with `machine` goes on, until one ends."
  def await(socket, machine), do: assign(socket, fact_awaited: machine)

  @doc "The same for the page that the form goes to when it is saved."
  def await_next(socket, nil), do: socket
  def await_next(socket, machine), do: put_flash(socket, :fact_awaited, machine)

  @doc "What `await_next/2` left for this page."
  def awaited(socket), do: Phoenix.Flash.get(socket.assigns.flash, :fact_awaited)

  @doc "Reads how the project stands with each machine."
  def put(%{assigns: %{fact_awaited: awaited}} = socket, project),
    do: assign_standing(socket, project, standing(project, awaited))

  # Most projects keep nothing here, and then nothing is read.
  defp assign_standing(socket, project, standing) do
    kept =
      if Enum.any?(standing, &is_map_key(&1.held, "secret")), do: Sync.kept(project), else: []

    assign(socket, fact_standing: standing, facts_kept: kept)
  end

  @doc "A run with `machine` started or ended."
  def heard(%{assigns: %{fact_awaited: awaited}} = socket, project, machine) do
    socket = put(socket, project)
    running? = Enum.any?(socket.assigns.fact_standing, & &1.running?)
    if machine == awaited and not running?, do: await(socket, nil), else: socket
  end

  defp standing(%{archived_at: nil} = project, awaited) do
    if FactSync.on?() do
      now = if awaited in FactSync.running(), do: awaited

      closed = for machine <- FactSync.closed(project), do: closed(machine)
      shut = Enum.map(closed, & &1.machine)

      standing =
        for one <- FactSync.standing(project.id),
            one.machine not in shut,
            do: %{one | running?: one.machine == now}

      standing = Enum.sort_by(standing ++ closed, & &1.machine)

      if now && not Enum.any?(standing, & &1.running?),
        do: standing ++ [first(now)],
        else: standing
    else
      []
    end
  end

  defp standing(_archived, _awaited), do: []

  defp closed(machine),
    do: %{
      machine: machine,
      at: nil,
      state: :apart,
      reason: :closed_here,
      held: %{},
      running?: false
    }

  # Nothing is known of a machine before its first run ends.
  defp first(machine),
    do: %{machine: machine, at: nil, state: :apart, reason: nil, held: %{}, running?: true}

  @doc """
  What to draw, or nil. `conflicts` is how many facts of the project disagree, and 0 on a
  machine that does not run its PM.
  """
  @spec read([standing()], non_neg_integer(), [map()]) :: t() | nil
  def read(standing, conflicts, kept \\ []) do
    # That a machine does not have the project is what Set up on it says.
    case Enum.reject(standing, &(&1.reason == :none and not &1.running?)) do
      [] ->
        nil

      standing ->
        running = Enum.filter(standing, & &1.running?)
        {apart, level} = Enum.split_with(standing, &(&1.state == :apart))

        %{
          says: says(running, level, apart),
          at: if(running == [], do: since(level)),
          running?: running != [],
          conflicts: conflicts,
          kept: kept,
          more: for(one <- standing, do: %{machine: one.machine, says: more(one)})
        }
    end
  end

  defp says([_ | _] = running, _level, _apart),
    do: "Bringing facts up to date with #{names(running)}"

  defp says([], [], apart), do: "Facts do not travel to #{names(apart)}"

  defp says([], level, _apart) do
    case level |> Enum.map(&total(&1.held)) |> Enum.sum() do
      0 -> "Facts up to date with #{names(level)}"
      n -> "Facts up to date with #{names(level)}, #{n} stayed home"
    end
  end

  # The machine that was asked longest ago says how old the line is.
  defp since(level) do
    with [_ | _] = times <- for(%{at: %DateTime{} = at} <- level, do: at),
         do: times |> Enum.min(DateTime) |> Stamp.stamp(),
         else: ([] -> nil)
  end

  defp more(%{state: :apart} = one) do
    last = if one.at, do: ["They were last up to date #{Stamp.at(one.at)}."], else: []
    if one.running?, do: ["A run goes on now." | last], else: why(one, last)
  end

  defp more(one) do
    at = if one.at, do: ["Last up to date #{Stamp.at(one.at)}."], else: []

    held =
      for {why, n} <- Enum.sort(one.held), n > 0, do: held(why, n, one.machine)

    at ++ held
  end

  defp why(one, last) do
    if one.reason, do: [Match.words(one.reason, one.machine) | last], else: last
  end

  defp held("domain", n, _machine),
    do: "#{facts(n, "stays", "stay")} home, about something of another domain."

  defp held("secret", n, _machine),
    do: "#{facts(n, "stays", "stay")} home and may hold a password or key."

  defp held("unscreened", n, _machine),
    do:
      "#{facts(n, "waits", "wait")}, because the check for passwords and keys did not finish. The next run tries again."

  defp held("elsewhere", n, machine),
    do: "#{facts(n, "stands", "stand")} in another project here or on #{machine}."

  defp held("unknown_kind", n, machine),
    do: "#{facts(n, "is", "are")} of a kind that this machine or #{machine} does not know yet."

  defp held(_invalid_or_failed, n, machine),
    do: "#{facts(n, "was", "were")} not saved here or on #{machine}."

  defp facts(1, one, _many), do: "1 fact #{one}"
  defp facts(n, _one, many), do: "#{n} facts #{many}"

  defp total(held), do: held |> Map.values() |> Enum.sum()

  defp names(standing) do
    case standing |> Enum.map(& &1.machine) |> Enum.split(-1) do
      {[], [last]} -> last
      {first, [last]} -> Enum.join(first, ", ") <> " and " <> last
    end
  end
end
