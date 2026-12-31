defmodule OnticWeb.MachineView do
  @moduledoc """
  What the Machine section shows of a machine's last 10 minutes
  (ontic.web.shell.req.machine_section): the word for how it is and since when, who takes the
  most, the rows of its agents, and the columns that the page draws and looks back in.

  An agent that the page may not name (`shows?`) keeps its CPU and its memory in "others" and
  brings nothing else: no name, no id and no count. While there can be such agents (`whole?` is
  false) "others" never says how many they are, and nobody is said to take the most unless
  that holds for all of them.

  The history of a link for one domain says nothing of other agents, so what they take is in
  "the rest". There an agent takes the most only when it takes more than the rest does.
  """
  alias Ontic.Ops.{HostLoad, HostTelemetry}
  alias Ontic.Ops.HostTelemetry.History
  alias Ontic.Stamp

  @gib 2 ** 30
  @mib 2 ** 20
  @gb 1_000_000_000
  # The columns of a minute, and how far ahead an agent is that takes another one's place.
  @minute 4
  @clear 0.02
  @rank %{quiet: 0, ink: 1, stuck: 2}

  @type took :: %{cpu: float() | nil, rss: non_neg_integer()}
  @type t :: %{
          columns: [map()],
          names: map(),
          now: integer(),
          tone: HostTelemetry.tone(),
          part: :cpu | :memory | :disk | nil,
          by: :cpu | :memory,
          since: integer() | nil,
          order: [String.t()],
          rows: [map()] | nil,
          lead: map() | nil,
          leads?: boolean(),
          others: map() | nil,
          rest: number() | nil,
          total?: boolean(),
          whole?: boolean(),
          away?: boolean(),
          heard: DateTime.t()
        }

  @doc """
  The view of a `history` with at least one column. Options: `:shows?` says whether an agent of
  a domain may be named, `:whole?` that all may, `:working` what each does now, `:more` how many
  the machine left out, `:before` the last view, `:away?` that it is out of reach, `:slot`
  the slot that is now, and `:heard` when a machine out of reach was last heard of.
  """
  @spec new(History.t(), keyword()) :: t()
  def new(%{columns: [_ | _]} = history, opts \\ []) do
    shows? = Keyword.get(opts, :shows?, fn _domain -> true end)
    away? = Keyword.get(opts, :away?, false)
    names = Map.filter(history.names, fn {_id, agent} -> shows?.(agent.domain) end)
    # Of one domain, or of none, somebody else may take more.
    unsure? = length(history.domains) < 2
    [column | _older] = columns = Enum.map(history.columns, &cut(&1, names, unsure?))

    {tone, since} = if away?, do: {:quiet, nil}, else: state(columns)
    part = if tone != :quiet, do: part(columns, tone)
    by = if part == :memory, do: :memory, else: :cpu

    before =
      case opts[:before] do
        %{by: ^by, order: order} -> order
        _none -> []
      end

    order = order(before, columns, by)
    more = Keyword.get(opts, :more, 0)

    Map.merge(
      %{
        columns: columns,
        names: names,
        now: if(away?, do: max(opts[:slot] || column.slot, column.slot), else: column.slot),
        tone: tone,
        part: part,
        by: by,
        since: since,
        order: order,
        rows: column.agents && rows(order, column, names, opts[:working] || []),
        more: more,
        total?: Enum.any?(columns, &(&1.agents == nil)),
        whole?: Keyword.get(opts, :whole?, true) and more == 0,
        away?: away?,
        heard: opts[:heard] || History.at(column.slot)
      },
      split(column, order, names, by, unsure?)
    )
  end

  defp cut(%{agents: nil} = column, _names, _unsure?),
    do: Map.merge(column, %{hidden: nil, tops: nil})

  defp cut(column, names, unsure?) do
    {shown, gone} = Map.split(column.agents, Map.keys(names))
    gone = Map.values(gone)
    hidden = %{cpu: sum(gone, &amount(&1, :cpu)), rss: sum(gone, &amount(&1, :memory))}
    column = Map.merge(column, %{agents: shown, hidden: hidden})

    tops =
      Map.new([:cpu, :memory], fn by ->
        most = gone |> Enum.map(&amount(&1, by)) |> Enum.max(fn -> 0 end)
        {by, top(column, by, most, unsure?)}
      end)

    Map.put(column, :tops, tops)
  end

  # Who takes the most of all, or nil when that is, or may be, one with no name here.
  defp top(%{agents: agents} = column, by, most_hidden, unsure?) do
    {id, took} = Enum.max_by(agents, fn {_id, took} -> amount(took, by) end, fn -> {nil, nil} end)

    if id && amount(took, by) >= most_hidden && (not unsure? or tops_rest?(took, column, by)),
      do: id
  end

  defp tops_rest?(nil, _column, _by), do: false

  defp tops_rest?(took, column, by) do
    rest = rest(column, by)
    rest != nil and amount(took, by) > rest
  end

  # What is no agent's, or nil without a total.
  defp rest(%{reading: reading} = column, by) do
    total = if by == :cpu, do: reading.cpu, else: used(reading)
    total && max(total - agents(column, by), 0)
  end

  defp agents(column, by),
    do: sum(Map.values(column.agents), &amount(&1, by)) + amount(column.hidden, by)

  ## How it is, and since when

  # A new word of memory or disk needs a full column and the one that runs, so a figure near its
  # limit does not make the word flicker. The machine held the state of its load itself
  # (`Ontic.Ops.HostLoad`), and the sidebar shows it, so it counts as it is.
  defp state(columns) do
    states =
      columns
      |> Enum.reverse()
      |> Enum.map_reduce(nil, fn column, before ->
        {cpu, others} = Map.pop!(column.tones, :cpu)
        raw = @rank[worst(others)]

        rank =
          case before do
            {slot, last, state} when slot == column.slot - 1 ->
              state |> max(min(raw, last)) |> min(max(raw, last))

            _first_or_gap ->
              raw
          end

        shown = %{slot: column.slot, raw: max(raw, @rank[cpu]), rank: max(rank, @rank[cpu])}
        {shown, {column.slot, raw, rank}}
      end)
      |> elem(0)
      |> Enum.reverse()

    [%{rank: rank} | _older] = states
    {tone, ^rank} = Enum.find(@rank, fn {_tone, n} -> n == rank end)
    {tone, if(rank > 0, do: since(states, rank))}
  end

  # Nil when it began before what is known.
  defp since([%{slot: slot} | older], rank) do
    case older do
      [%{slot: before} = next | _rest] when before == slot - 1 ->
        if next.rank >= rank or next.raw >= rank, do: since(older, rank), else: slot

      _end_or_gap ->
        nil
    end
  end

  defp worst(tones), do: tones |> Map.values() |> Enum.max_by(&@rank[&1])

  defp part([column | older], tone) do
    parts = &Enum.find([:memory, :cpu, :disk], fn part -> &1.tones[part] == tone end)
    parts.(column) || Enum.find_value(older, parts) || :cpu
  end

  ## Who takes what

  # Two rows change places only when one was clearly ahead for a minute.
  defp order(before, [%{agents: agents} | _older] = columns, by) when is_map(agents) do
    minute = columns |> Enum.take(@minute) |> Enum.filter(& &1.agents)
    share = &share(&1.agents[&2], &1, by)
    mean = fn id -> minute |> Enum.map(&share.(&1, id)) |> Enum.sum() end
    kept = Enum.filter(before, &is_map_key(agents, &1))
    new = agents |> Map.keys() |> Enum.reject(&(&1 in kept)) |> Enum.sort_by(&{-mean.(&1), &1})

    ahead? = fn id, other ->
      length(minute) == @minute and
        Enum.all?(minute, &(share.(&1, id) - share.(&1, other) > @clear))
    end

    (kept ++ new) |> Enum.reduce([], &place(&1, &2, ahead?)) |> Enum.reverse()
  end

  defp order(_before, _total_alone, _by), do: []

  # Into a list that has the last one first.
  defp place(id, [above | rest], ahead?) do
    if ahead?.(id, above), do: [above | place(id, rest, ahead?)], else: [id, above | rest]
  end

  defp place(id, [], _ahead?), do: [id]

  defp share(nil, _column, _by), do: 0.0
  defp share(took, _column, :cpu), do: took.cpu || 0.0
  defp share(took, %{reading: %{memory_total: total}}, :memory), do: took.rss / (total || @gib)

  defp rows(order, column, names, working) do
    now = Map.new(working, &{&1.session_id, &1})

    for id <- order do
      doing = Map.take(now[id] || %{doing: nil, command?: false}, [:doing, :command?])
      names[id] |> Map.merge(column.agents[id]) |> Map.merge(doing)
    end
  end

  defp split(%{agents: nil}, _order, _names, _by, _unsure?),
    do: %{lead: nil, leads?: false, others: nil, rest: nil}

  defp split(column, order, names, by, unsure?) do
    lead = List.first(order)
    leads = if lead, do: amount(column.agents[lead], by), else: 0
    sure? = not unsure? or tops_rest?(column.agents[lead], column, by)

    %{
      lead: lead && Map.put(names[lead], :took, column.agents[lead]),
      leads?: column.tops[by] != nil and sure?,
      others: %{count: length(order) - 1, took: max(agents(column, by) - leads, 0)},
      rest: rest(column, by)
    }
  end

  defp amount(took, :cpu), do: took.cpu || 0.0
  defp amount(took, :memory), do: took.rss

  defp sum(list, value), do: list |> Enum.map(&(value.(&1) || 0)) |> Enum.sum()

  @doc "The bytes of memory in use, or nil."
  @spec used(HostTelemetry.t()) :: non_neg_integer() | nil
  def used(%{memory_total: total, memory_free: free}) when is_integer(total) and is_integer(free),
    do: total - free

  def used(_unknown), do: nil

  ## The words

  @doc "The verdict: a mark, what it is, for how long, and a sentence in which `:lead` is the agent."
  @spec verdict(t()) :: %{
          mark: atom() | nil,
          word: String.t(),
          for: String.t() | nil,
          says: list()
        }
  def verdict(%{away?: true, heard: heard, now: now}) do
    slot = heard |> DateTime.to_unix() |> History.slot()

    %{
      mark: :gone,
      word: "Offline",
      for: if(now > slot, do: lasted(now - slot)),
      says: ["Last heard #{Stamp.at(heard)}. The figures are from then."]
    }
  end

  def verdict(%{tone: :quiet, columns: [%{reading: reading, tones: tones} = now | _older]} = view) do
    calm? = Enum.all?(Map.values(tones), &(&1 == :quiet))

    says =
      &%{mark: :unknown, word: &1, for: nil, says: [if(calm?, do: &2, else: "Nothing waits.")]}

    case {reading.cpu, used(reading)} do
      {nil, nil} ->
        %{mark: :unknown, word: "No reading yet", for: nil, says: []}

      # The CPU is counted between two readings, so the first one has no figure.
      {nil, _used} when length(view.columns) == 1 ->
        says.("No CPU figure yet", "Memory and disk are calm.")

      {nil, _used} ->
        says.("CPU unknown", "Memory and disk are calm.")

      {_cpu, nil} ->
        says.("Memory unknown", "CPU and disk are calm.")

      _known ->
        %{mark: nil, word: "Calm", for: nil, says: [calm(now)]}
    end
  end

  def verdict(%{tone: :ink} = view),
    do: %{mark: nil, word: "Busy", for: lasted(view), says: why(view) ++ most(view)}

  def verdict(%{tone: :stuck, part: part} = view) do
    word =
      case part do
        :memory -> "Work waits for memory"
        :cpu -> "Work waits for the CPU"
        :disk -> "The disk is almost full"
      end

    %{mark: :waits, word: word, for: lasted(view), says: grown(view) || why(view) ++ most(view)}
  end

  # A full CPU or a load over the cores stands right below, so the word says why it is no trouble.
  defp calm(%{load: load, reading: %{cpu: cpu}})
       when is_float(load) and (load >= 1 or cpu >= 0.9) do
    {busy, _waits} = HostLoad.limits()
    "The load is #{times(load)}. Below #{round(busy)}× nothing waits long."
  end

  defp calm(_far_from_any), do: "Nothing is near its limit."

  # What makes it so. The words for trouble with memory or the disk say it themselves.
  defp why(%{part: :cpu, columns: [%{load: load} | _older]}) when is_number(load),
    do: ["The load is #{times(load)}. "]

  defp why(%{tone: :ink, part: :memory, columns: [%{reading: reading} | _older]}) do
    case used(reading) do
      nil -> []
      used -> ["Memory is #{percent(used / reading.memory_total)} full. "]
    end
  end

  defp why(_said), do: []

  defp most(%{part: :disk, columns: [%{reading: %{disk_free: free}} | _older]}),
    do: ["#{size(free, @gb)} GB of the disk are free."]

  defp most(%{leads?: true, lead: lead, by: :cpu}),
    do: [:lead, " takes the most, #{percent(lead.took.cpu || 0.0)}."]

  defp most(%{leads?: true, lead: lead, by: :memory}),
    do: [:lead, " holds the most, #{memory(lead.took.rss)}."]

  # Nobody to name, but work waits.
  defp most(%{tone: :stuck, by: :memory, columns: [%{reading: reading} | _older]}),
    do: ["#{of(used(reading), reading.memory_total, @gib)} GB are in use."]

  defp most(_nobody), do: []

  # Whose memory grew, against the column in which it held the least.
  defp grown(%{part: :memory, leads?: true, lead: lead, columns: columns}) do
    held =
      for %{agents: %{} = agents, slot: slot} <- columns,
          %{rss: rss} <- [agents[lead.session_id]],
          do: {rss, slot}

    {least, slot} = Enum.min(held)

    if lead.took.rss - least >= @gib do
      grew = round((lead.took.rss - least) / @gib)
      then = Stamp.clock(History.at(slot))
      [:lead, " holds #{memory(lead.took.rss)}, #{grew} GB more than at #{then}."]
    end
  end

  defp grown(_other), do: nil

  @doc "The verdict in the few words of a thread's line."
  @spec brief(t()) :: %{mark: atom() | nil, word: String.t(), for: String.t() | nil}
  def brief(view) do
    verdict = verdict(view)

    word =
      case {view.tone, view.part} do
        {:stuck, :memory} -> "Waits for memory"
        {:stuck, :cpu} -> "Waits for the CPU"
        {:stuck, :disk} -> "Disk almost full"
        _busy -> verdict.word
      end

    %{mark: verdict.mark, word: word, for: if(view.tone == :ink, do: verdict.for)}
  end

  defp lasted(%{since: nil}), do: nil
  defp lasted(%{since: since, now: now}), do: lasted(now - since)

  defp lasted(slots) do
    case max(round(slots * History.slot_s() / 60), 1) do
      minutes when minutes < 120 -> "for #{minutes} min"
      minutes when minutes < 2880 -> "for #{div(minutes, 60)} hours"
      minutes -> "for #{div(minutes, 1440)} days"
    end
  end

  @doc "The figures of a column in words, by its parts."
  @spec figures(map()) :: map()
  def figures(%{reading: reading, load: load}) do
    used = used(reading)
    disk = reading.disk_total && reading.disk_free && reading.disk_total - reading.disk_free

    %{
      cpu: %{
        share: reading.cpu,
        words: words([load && times(load) <> " load", reading.cores && cores(reading.cores)])
      },
      memory: %{
        share: used && used / reading.memory_total,
        words: if(used, do: memory_words(reading, used), else: "not read")
      },
      disk: %{
        share: disk && disk / reading.disk_total,
        words: disk && "#{round(disk / @gb)} of #{round(reading.disk_total / @gb)} GB",
        free: disk && "#{size(reading.disk_free, @gb)} GB free"
      }
    }
  end

  defp memory_words(reading, used) do
    of = of(used, reading.memory_total, @gib) <> " GB"

    # Full swap says more than what the memory holds.
    if HostTelemetry.tone(reading, :swap) == :ink,
      do:
        words([
          of,
          "swap #{size(reading.swap_used, @gib)} of #{size(reading.swap_total, @gib)} GB"
        ]),
      else:
        words([
          of,
          named(reading.memory_app, "apps"),
          named(reading.memory_cached, "cached") || named(reading.memory_compressed, "compressed")
        ])
  end

  defp named(nil, _word), do: nil
  defp named(bytes, word), do: "#{size(bytes, @gib)} #{word}"

  defp cores(1), do: "1 core"
  defp cores(n), do: "#{n} cores"

  @doc ~s(A load against the cores as "1.50×". Cut, not rounded, as the gauge has it.)
  @spec times(float()) :: String.t()
  def times(ratio) do
    cut = trunc(Float.round(ratio * 100, 6)) / 100
    :erlang.float_to_binary(cut, decimals: 2) <> "×"
  end

  defp words(parts) do
    case Enum.filter(parts, & &1) do
      [] -> nil
      parts -> Enum.join(parts, " · ")
    end
  end

  @doc ~s(A share as "42%", or a dash.)
  @spec percent(float() | nil) :: String.t()
  def percent(nil), do: "–"
  def percent(share), do: "#{round(share * 100)}%"

  @doc ~s(Bytes as "1.4 GB" or "420 MB".)
  @spec memory(number()) :: String.t()
  def memory(bytes) when bytes >= @gib, do: "#{size(bytes, @gib)} GB"
  def memory(bytes), do: "#{round(bytes / @mib)} MB"

  defp of(used, total, unit), do: "#{size(used, unit)} of #{size(total, unit)}"

  # A whole number says no ".0".
  defp size(n, unit) do
    tenths = round(n * 10 / unit)

    if rem(tenths, 10) == 0,
      do: "#{div(tenths, 10)}",
      else: "#{div(tenths, 10)}.#{rem(tenths, 10)}"
  end

  ## For the page

  @doc """
  What the page draws the columns from: those from the slot `from` on, or all with nil, and the
  names of the agents in them that are not in `known`.
  """
  @spec json(t(), integer() | nil, MapSet.t()) :: map()
  def json(view, from, known) do
    columns = Enum.filter(view.columns, &(from == nil or &1.slot >= from))
    ids = for %{agents: %{} = agents} <- columns, {id, _took} <- agents, uniq: true, do: id
    [%{slot: heard} | _older] = view.columns

    %{
      all: from == nil,
      now: view.now,
      heard: heard,
      by: view.by,
      lead: view.lead && view.lead.session_id,
      whole: view.whole?,
      off: view.away?,
      from: Stamp.clock(History.at(view.now - History.columns() + 1)),
      since: since_json(view, heard),
      names: for(id <- ids, id not in known, into: %{}, do: {id, view.names[id].name}),
      columns: Enum.map(columns, &column_json/1)
    }
  end

  defp since_json(%{away?: true, heard: at}, heard),
    do: %{s: heard, tone: :quiet, says: "last heard #{Stamp.stamp(at)}"}

  defp since_json(%{since: nil}, _heard), do: nil

  defp since_json(%{since: since, tone: tone}, _heard) do
    word = if tone == :stuck, do: "waits", else: "busy"
    %{s: since, tone: tone, says: "#{word} since #{Stamp.clock(History.at(since))}"}
  end

  defp column_json(column) do
    figures = figures(column)

    %{
      s: column.slot,
      at: Stamp.clock(History.at(column.slot)),
      cpu: rounded(figures.cpu.share),
      memory: rounded(figures.memory.share),
      total: column.reading.memory_total && div(column.reading.memory_total, @mib),
      tones: Enum.map([:cpu, :memory, :disk], &@rank[column.tones[&1]]),
      says: says_then(worst(column.tones), column.reading.cpu),
      words: [figures.cpu.words, figures.memory.words, figures.disk.words, figures.disk.free],
      disk: rounded(figures.disk.share),
      agents: column.agents && Map.new(column.agents, fn {id, took} -> {id, took_json(took)} end),
      hidden: column.hidden && took_json(column.hidden),
      tops: column.tops && [column.tops.cpu, column.tops.memory]
    }
  end

  defp says_then(:quiet, nil), do: "No CPU figure then."
  defp says_then(:quiet, _cpu), do: "Calm then."
  defp says_then(:ink, _cpu), do: "Busy then."
  defp says_then(:stuck, _cpu), do: "Work waited then."

  defp took_json(took), do: [rounded(took.cpu || 0.0), round(took.rss / @mib)]

  defp rounded(nil), do: nil
  defp rounded(share), do: Float.round(share / 1, 4)
end
