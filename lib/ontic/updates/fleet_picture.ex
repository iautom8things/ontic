defmodule Ontic.Updates.FleetPicture do
  @moduledoc """
  What the page draws of `Ontic.Updates.Everywhere`, worked out from what each machine's updater
  said last and the wish under way. It reads and writes nothing.
  """
  alias Ontic.Updates.{Everywhere, Updater, Wish}

  @typedoc """
  One machine with an updater. `takes` says how it takes an update from here: `:whole` with one
  request, `:steps` one action at a time, as this machine and one on an older Ontic do, or
  `:no`. `here` is what a linked one says of the update itself.
  """
  @type machine :: %{
          name: String.t(),
          peer: String.t() | nil,
          status: Updater.status(),
          online?: boolean(),
          takes: :whole | :steps | :no,
          here: map() | nil
        }

  # A machine out of reach this long after its last step restarts. Then it is off. In seconds.
  @restarts 10 * 60
  # How long the page says that all is done, or names the machines that are off.
  @says 60

  @doc "The newest build that a machine runs or can take, or nil."
  @spec newest([machine()]) :: String.t() | nil
  def newest(machines) do
    machines
    |> Enum.flat_map(&[&1.status.runs.version, next(&1.status)])
    |> Enum.filter(&(is_binary(&1) and match?({:ok, _}, Version.parse(&1))))
    |> Enum.max(Version, fn -> nil end)
  end

  @doc "The newest build that the machine's own updater knows of."
  @spec knows(Updater.status()) :: String.t() | nil
  def knows(status), do: newest([%{status: status}])

  # The build the owner left with Go back is not one to take. One that failed is, by Retry.
  defp next(%{waiting: %{why: why, version: version}}) when why in [:approval, :quiet, :ready],
    do: version

  defp next(%{waiting: %{why: :skipped, version: version}, last: %{ok: false}}), do: version

  defp next(_status), do: nil

  @doc "The page's state. `settled` is for how many seconds nothing of the wish was on its way."
  @spec draw([machine()], Wish.t() | nil, DateTime.t(), non_neg_integer(), [String.t()]) ::
          Everywhere.t()
  def draw(machines, wish, now, settled, news) do
    newest = newest(machines)
    lines = Enum.map(machines, &line(&1, newest, wish, settled, now))
    stages = Enum.map(lines, & &1.stage)
    asked = for line <- lines, wish && wish.machines[line.name], do: line.stage
    moves? = Enum.any?(lines, &(wish && wish.machines[&1.name] && moves?(&1)))
    show = show(stages, asked, moves?, settled)
    going? = show in [:going, :done]
    behind = Enum.count(stages, &(&1 == :behind))

    %{
      show: show,
      version: if(going?, do: wish.version, else: newest),
      done: Enum.count(asked, &(&1 == :done)),
      total:
        if(show in [:going, :stopped, :done] and asked != [], do: length(asked), else: behind),
      machines: lines,
      changes: changes(machines),
      news: news
    }
  end

  defp show(stages, asked, moves?, settled) do
    cond do
      moves? -> :going
      :behind in stages -> :offer
      :failed in stages -> :stopped
      Enum.any?(asked, &(&1 in [:asks, :by_hand])) -> :stopped
      :updating in asked -> :going
      :offline in asked and settled < @says -> :stopped
      asked != [] and Enum.all?(asked, &(&1 == :done)) and settled < @says -> :done
      true -> nil
    end
  end

  @doc "Whether something goes on there now. One that waits for its own build says so in `why`."
  @spec moves?(Everywhere.machine()) :: boolean()
  def moves?(%{stage: stage, why: why, quiet?: quiet?}),
    do: stage == :next or quiet? or (stage == :updating and why == nil)

  @doc "Whether a machine that was asked waits for its agents, until they pause or the owner taps Now."
  @spec quiet?(Updater.status(), Wish.entry()) :: boolean()
  def quiet?(%{waiting: %{why: :quiet}, work: work}, %{"stage" => "updating"} = entry),
    do: work != :installing and entry["now"] != true

  def quiet?(_status, _entry), do: false

  defp quiet_words(agents) do
    whom =
      case agents do
        nil -> "its agents to pause"
        0 -> "a background job"
        1 -> "1 agent to pause"
        agents -> "#{agents} agents to pause"
      end

    "Waits for #{whom}, at most 30 minutes from the tap."
  end

  defp line(machine, newest, wish, settled, now) do
    entry = wish && wish.machines[machine.name]
    {stage, why} = stand(machine, newest, wish, entry, settled, now)
    quiet? = stage == :updating and why == nil and quiet?(machine.status, entry || %{})

    %{
      name: machine.name,
      peer: machine.peer,
      runs: Updater.name(machine.status.runs),
      stage: stage,
      asked?: stage == :offline and is_map(wish && wish.machines[machine.name]),
      quiet?: quiet?,
      why: if(quiet?, do: quiet_words(machine.status.agents), else: why)
    }
  end

  defp stand(machine, newest, wish, %{} = entry, settled, now) do
    cond do
      # A build that came in between is a new offer, once the page said that all is done.
      Wish.reached?(machine.status, wish.version) ->
        if Wish.newer?(newest, machine.status.runs.version) and settled >= @says,
          do: stand(machine, newest, nil, nil, settled, now),
          else: {:done, nil}

      not machine.online? ->
        if restarts?(entry, now), do: {:updating, nil}, else: {:offline, nil}

      entry["theirs"] ->
        {if(machine.status.work, do: :updating, else: :next), nil}

      entry["stage"] in ["failed", "asks"] and Wish.newer?(newest, wish.version) ->
        stand(machine, newest, nil, nil, settled, now)

      true ->
        {word(entry["stage"]), entry["why"]}
    end
  end

  defp stand(machine, newest, _wish, nil, _settled, _now) do
    cond do
      not Wish.newer?(newest, machine.status.runs.version) -> {:current, nil}
      not machine.online? -> {:offline, nil}
      machine.takes == :no -> {:by_hand, by_hand(machine.name)}
      why = failed(machine.status, newest) -> {:failed, why}
      true -> {:behind, nil}
    end
  end

  # An update that failed without a tap. A newer build is worth a new try.
  defp failed(%{last: %{ok: false} = last, waiting: %{why: :skipped, version: version}}, newest),
    do: if(not Wish.newer?(newest, version), do: last.text || "The old build runs again.")

  defp failed(_status, _newest), do: nil

  defp word("updating"), do: :updating
  defp word("done"), do: :done
  defp word("failed"), do: :failed
  defp word("asks"), do: :asks
  defp word("by_hand"), do: :by_hand
  defp word(_none), do: :next

  @doc "Whether a machine out of reach is only between two builds."
  @spec restarts?(Wish.entry(), DateTime.t()) :: boolean()
  def restarts?(%{"stage" => "updating", "at" => at}, now), do: Wish.age(at, now) < @restarts
  def restarts?(_entry, _now), do: false

  @doc "What a machine's line says when it takes no update from here."
  @spec by_hand(String.t()) :: String.t()
  def by_hand(name), do: "Approve updates on #{name}."

  defp changes(machines) do
    for %{status: %{waiting: %{why: :approval} = waiting}} <- machines,
        uniq: true,
        do: Map.take(waiting, [:commit, :files, :compare])
  end
end
