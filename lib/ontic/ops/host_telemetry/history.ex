defmodule Ontic.Ops.HostTelemetry.History do
  @moduledoc """
  The last 10 minutes of this machine in 40 columns of 15 seconds, for the Machine section to
  look back (ontic.platform.host_history). It lives in memory alone, so a restart empties it.

  A column stands for a slot of the clock. A slot nobody read, as while the machine slept or
  before Ontic started, has none. The CPU of a column is the mean over its readings, each
  weighed by the time it covers. All else is as the last of them has it.

  `agents` holds what each working agent took, by its session. It is nil when only the total is
  known. What an agent is called stands once in `names`, for as long as a column has it.

  The history of a linked machine (`merge/2`) is made of what it sends. `domains` says of which
  ones its agents are. Nothing in it tells of any other agent.
  """
  alias Ontic.Ops.{HostLoad, HostTelemetry}
  alias Ontic.Ops.HostTelemetry.Working

  @slot_s 15
  @columns 40

  @type agent :: %{cpu: float() | nil, rss: non_neg_integer()}

  @typedoc "`load` is the load against the cores, and `tones` say whether work waited for a part."
  @type column :: %{
          slot: integer(),
          reading: HostTelemetry.t(),
          load: float() | nil,
          band: HostLoad.band(),
          tones: %{
            cpu: HostTelemetry.tone(),
            memory: HostTelemetry.tone(),
            disk: HostTelemetry.tone()
          },
          agents: %{String.t() => agent()} | nil
        }

  @type t :: %{
          columns: [column()],
          names: %{String.t() => map()},
          open: %{passed: number(), cpu: float(), agents: %{String.t() => float()}},
          domains: [:work | :personal]
        }

  @doc "How many columns there are."
  @spec columns() :: pos_integer()
  def columns, do: @columns

  @doc "The seconds a column stands for."
  @spec slot_s() :: pos_integer()
  def slot_s, do: @slot_s

  @doc "The slot of the Unix time `seconds`."
  @spec slot(integer()) :: integer()
  def slot(seconds), do: Integer.floor_div(seconds, @slot_s)

  @doc "The time a slot starts."
  @spec at(integer()) :: DateTime.t()
  def at(slot), do: DateTime.from_unix!(slot * @slot_s)

  @doc "No columns."
  @spec new() :: t()
  def new, do: %{columns: [], names: %{}, open: open(), domains: [:work, :personal]}

  @doc "The newest slot it has, or 0."
  @spec newest(t()) :: integer()
  def newest(%{columns: [%{slot: slot} | _older]}), do: slot
  def newest(_empty), do: 0

  @doc """
  A column of a linked machine, from what it sent. `state` is the band of its load then, or nil
  from an older Ontic, which is worked out here.
  """
  @spec column(integer(), HostTelemetry.t(), float() | nil, map() | nil, HostLoad.band() | nil) ::
          column()
  def column(slot, reading, load, agents, state \\ nil) do
    band = state || HostLoad.band(load)

    %{slot: slot, reading: reading, load: load, band: band, agents: agents}
    |> Map.put(:tones, tones(reading, band))
  end

  @doc """
  The history with `load`, a reading of `Ontic.Ops.HostLoad`, in its newest column, so that it
  says now what the sidebar says. The columns are read less often than the load.
  """
  @spec put_load(t(), map() | nil) :: t()
  def put_load(%{columns: [column | older]} = history, %{band: band, ratio: ratio})
      when band != :unknown do
    column = %{column | load: ratio, band: band, tones: tones(column.reading, band)}
    %{history | columns: [column | older]}
  end

  def put_load(history, _unknown), do: history

  @doc """
  The history with the newer columns of `part`. One whose clock was set back, or that now
  answers for other domains, starts anew with them.
  """
  @spec merge(t(), t()) :: t()
  def merge(history, %{columns: columns} = part) do
    first = newest(part) - @columns

    if part.domains != history.domains or newest(part) < newest(history) do
      part
    else
      sent = MapSet.new(columns, & &1.slot)
      kept = Enum.reject(history.columns, &(&1.slot in sent or &1.slot <= first))
      columns = columns ++ kept
      %{part | columns: columns, names: names(history.names, part.names, columns)}
    end
  end

  defp tones(reading, band),
    do: Map.new([:cpu, :memory, :disk], &{&1, HostTelemetry.tone(reading, &1, band)})

  defp open, do: %{passed: 0, cpu: 0.0, agents: %{}}

  @doc """
  The history with one more `reading`, taken in `slot` and `passed` milliseconds after the one
  before it (nil for the first). `working` are the agents with what each took, or nil when that
  could not be read, and `load` is the reading of `Ontic.Ops.HostLoad`.
  """
  @spec add(t(), integer(), HostTelemetry.t(), [Working.t()] | nil, pos_integer() | nil, map()) ::
          t()
  def add(history, slot, reading, working, passed, load) do
    # A clock set back starts anew.
    history =
      case history.columns do
        [%{slot: last} | _older] when last > slot -> new()
        [%{slot: ^slot} | _older] -> history
        _older -> %{history | open: open()}
      end

    older = Enum.reject(history.columns, &(&1.slot == slot or &1.slot <= slot - @columns))
    open = weigh(history.open, reading.cpu, working || [], passed)

    reading = %{reading | cpu: mean(open, open.cpu), working: nil}
    band = load[:band] || :unknown

    column = %{
      slot: slot,
      reading: reading,
      load: load[:ratio],
      band: band,
      tones: tones(reading, band),
      agents: working && agents(open, working)
    }

    columns = [column | older]

    named =
      Map.new(
        working || [],
        &{&1.session_id, Map.take(&1, [:session_id, :slug, :name, :harness, :model, :domain])}
      )

    %{history | columns: columns, names: names(history.names, named, columns), open: open}
  end

  # Only a reading that knows the CPU says something about it.
  defp weigh(open, cpu, working, passed) when is_float(cpu) and is_integer(passed) do
    agents =
      for %{cpu: share} = agent when is_float(share) <- working, reduce: open.agents do
        agents -> Map.update(agents, agent.session_id, share * passed, &(&1 + share * passed))
      end

    %{passed: open.passed + passed, cpu: open.cpu + cpu * passed, agents: agents}
  end

  defp weigh(open, _cpu, _working, _passed), do: open

  defp mean(%{passed: 0}, _sum), do: nil
  defp mean(%{passed: passed}, sum), do: sum / passed

  # One that ended within the slot still took its CPU.
  defp agents(open, working) do
    rss = Map.new(working, &{&1.session_id, &1.rss})

    for id <- Enum.uniq(Map.keys(rss) ++ Map.keys(open.agents)), into: %{} do
      {id, %{cpu: mean(open, open.agents[id] || 0.0), rss: rss[id] || 0}}
    end
  end

  defp names(names, named, columns) do
    seen =
      for %{agents: %{} = agents} <- columns, {id, _took} <- agents, into: MapSet.new(), do: id

    names |> Map.merge(named) |> Map.filter(fn {id, _name} -> id in seen end)
  end
end
