defmodule OnticWeb.RailList do
  @moduledoc """
  Which row of `OnticWeb.Rail` and /threads stands where: the pins, Needs you and the days, with
  the thread groups gathered (ontic.web.shell.req.attention_flow, ontic.web.shell.req.inbox).
  It draws nothing.
  """
  alias Ontic.Agents.Presence
  alias Ontic.Fleet.Starters
  alias Ontic.ThreadGroups
  alias OnticWeb.{DomainFocus, RailDays, RailTree, Skyline}
  alias OnticWeb.Live.Shell

  import OnticWeb.ShellComponents, only: [instance_name: 0]

  @max_idle_nested 5
  # How many pinned rows show before Show more.
  @max_pins 5

  @typedoc "A section's entry: a thread's rows, or a group with its rows."
  @type entry :: {:row, map()} | {:group, map()}

  @typedoc "One drawn section: the entries of this machine and of the others."
  @type section :: %{
          key: String.t(),
          label: String.t(),
          count: non_neg_integer(),
          entries: [entry()]
        }

  @doc """
  The threads as the rail and /threads draw them (ontic.web.shell.req.inbox):
  `needs`, a section or nil, then `days` with how many rows `more` holds back,
  then `aside`, what `OnticWeb.RailAway.put_away/1` folds. `sections` are {key, rows} in
  `Shell.groups/0`'s order, after the domain focus, workers among them.

  Every row of every machine goes into one tree (`OnticWeb.RailTree`,
  ontic.web.shell.req.rail_tree), and the list holds the ones on top, each with
  its `branch`: the rows `shown` under it, the idle ones behind `more` and the
  ended ones in `finished`. What waits, is stuck or has a reply they have not
  read stands in Needs you at any depth, and says `from` whom. The rest stands
  under Recent, by when the owner last wrote there, so no agent's turn moves a row.
  `pins` holds the pinned rows, in no other section (ontic.web.shell.req.thread_pins).

  The inbox (`view`, the default) puts the rows `OnticWeb.RailDays.by_recency/2`
  calls older in `aside`. `view: :all` keeps every row, by day
  (`OnticWeb.RailDays.split/2`), and the ended ones of each branch.

  With `mode: "fixed"` (ontic.web.shell.req.keep_in_place) the rest stands in the
  order each thread was made. `key` names the days' box: quiet, or threads while
  they are in place.

  Under a picked machine `needs.elsewhere` counts what needs them on the other
  ones, and `elsewhere` holds the open thread's row when it runs on another one,
  so no section holds or counts it.

  Under a `project`, its domain and slug, only the rows of that project on any machine stand in the
  list, and `elsewhere` holds the open thread's row when it is of none or another.

  Options: `mode`, `view`, `machine` (keeps the rows of one machine), `project`, `index`
  (the thread groups), `members` (their rows on other machines), `peers` (other
  machines' open threads, `OnticWeb.RailPeers.peer_rows/4`), `known` (`RailPeers.known/2`), `asks` (Home's places,
  `Ontic.Attention.thread_places/1`), `focus`, `scale` (`OnticWeb.Skyline.hold/3`), `open` and
  `all?`, as `OnticWeb.RailDays.split/2` takes them.
  """
  @spec list([{String.t(), [map()]}], keyword()) :: %{
          key: String.t(),
          pins: %{entries: [entry()], more: non_neg_integer()},
          needs: section() | nil,
          days: [RailDays.day()],
          more: non_neg_integer(),
          aside: [entry()],
          elsewhere: [entry()]
        }
  def list(sections, opts) do
    fixed? = opts[:mode] == "fixed"
    inbox? = opts[:view] != :all
    open = opts[:open]
    now = opts[:now] || DateTime.utc_now()
    key = if fixed?, do: "threads", else: "quiet"
    peers = (opts[:peers] || []) ++ (opts[:members] || [])

    all =
      for row <- placed(sections, peers, opts[:focus]), do: Skyline.put_peak(row, opts[:scale])

    {rows, others} = Enum.split_with(all, &of?(&1, opts[:project]))

    {rows, away} =
      Enum.split_with(rows, &(opts[:machine] == nil or machine(&1) == opts[:machine]))

    needs? = &needs?(&1, now)

    {pins, rows} =
      rows
      |> tree(opts, needs?)
      |> Enum.map(&arrange(&1, now, open))
      |> Enum.split_with(&(&1[:pinned?] == true))

    {needs, rest} = Enum.split_with(rows, needs?)

    needs =
      needs
      |> Enum.map(&Map.merge(&1, %{needs?: true, from: &1.above && &1.above.label}))
      |> then(&Shell.order("needs-you", &1))
      |> Enum.sort_by(&{need(&1), home_place(&1, opts[:asks] || %{})})

    # An old reply waits aside, where its machine's name needs the room it had in Needs you.
    rest =
      Enum.map(rest, &if(&1[:instance] && &1[:unread?], do: Map.put(&1, :needs?, true), else: &1))

    rest = if fixed?, do: Shell.in_place(rest), else: rest
    tops = [{"needs-you", needs}, {key, rest}]

    index = groups_drawn(opts[:index], tops)
    shown = grouped(tops, index)
    {kept, aside} = put_aside(shown[key], inbox?, open, now)

    {_shown, older} =
      if inbox?,
        do: {rest, []},
        else: Presence.fold(rest, Enum.find_value(rest, &(RailTree.holds?(&1, open) && &1.slug)))

    {days, more} =
      RailDays.split(kept,
        open: open,
        all?: opts[:all?],
        older: MapSet.new(older, & &1.slug),
        now: now,
        recent?: inbox? and not fixed?
      )

    %{
      key: key,
      pins: pins(pins, all, needs?, open, opts[:pins?] == true),
      needs: needs_section(shown["needs-you"], away, open),
      days: sorted_times(days),
      more: more,
      aside: aside,
      elsewhere: for(row <- away ++ others, RailTree.holds?(row, open), do: {:row, row})
    }
  end

  # The pinned rows, the oldest pin first, so nothing but a pin moves one. Past the fifth
  # they stay behind one line, but never the open thread or a row that needs the owner.
  defp pins(rows, all, needs?, open, all?) do
    by_key = Map.new(all, &{&1.key, &1})

    {shown, behind} =
      rows
      |> Enum.sort_by(& &1.key)
      |> Enum.sort_by(&(&1[:pinned_at] || ~U[1970-01-01 00:00:00Z]), DateTime)
      |> Enum.map(&Map.merge(&1, %{needs?: needs?.(&1), by: started_by(&1, by_key), from: nil}))
      |> Enum.with_index()
      |> Enum.split_with(fn {row, i} ->
        i < @max_pins or row.needs? or RailTree.holds?(row, open)
      end)

    # Show 1 more would take the line the row itself needs.
    if all? or length(behind) < 2 do
      rows = Enum.sort_by(shown ++ behind, &elem(&1, 1))
      %{entries: for({row, _i} <- rows, do: {:row, row}), more: 0, behind: length(behind)}
    else
      entries = for {row, _i} <- shown, do: {:row, row}
      %{entries: entries, more: length(behind), behind: length(behind)}
    end
  end

  # Which agent started a pinned row, and its conversation when this list knows it. Its
  # project's lead is no answer: that one may only stand above it.
  defp started_by(row, by_key) do
    key = row[:opened_by]
    from = by_key[key]
    name = row[:starter_name] || (from && from.label)

    if name do
      %{
        name: name,
        path: (from && from.path) || path_of(key),
        instance: from && from[:instance] != row[:instance] && machine(from)
      }
    end
  end

  # One that was put away has no row, and still opens.
  defp path_of("thread:" <> id), do: "/chat/" <> id
  defp path_of("worker:" <> ref), do: "/chat/" <> ref
  defp path_of(_key), do: nil

  # A row on top says the time it is sorted by, so the times run down the list.
  defp sorted_times(days) do
    time = fn row -> Map.put(row, :shown_at, row[:owner_last_wrote_at] || row[:created_at]) end

    for day <- days do
      entries =
        Enum.map(day.entries, fn
          {:row, row} -> {:row, time.(row)}
          {:group, group} -> {:group, %{group | members: Enum.map(group.members, time)}}
        end)

      %{day | entries: entries}
    end
  end

  @doc """
  What works below each thread, by the slug of its row, for a page that lists threads and
  draws no tree. `groups` are `Shell.threads/0`'s and `peers` `RailPeers.peer_rows/4`'s.
  """
  @spec active_below(%{String.t() => [map()]}, [map()], DomainFocus.focus()) ::
          %{String.t() => RailTree.active()}
  def active_below(groups, peers, focus) do
    here = for {key, rows} <- groups, rows = Enum.filter(rows, & &1[:place]), do: {key, rows}
    trees = here |> placed(peers, focus) |> RailTree.build()
    for row <- RailTree.rows(trees), into: %{}, do: {row.slug, row.active}
  end

  @doc """
  The scale the bars of these rows share (`OnticWeb.Skyline.hold/3`). `groups` are
  `Shell.threads/0`'s and `agents` `Ontic.Fleet.Remote.agents/1`'s, whose work shows under no
  focus only, as in `placed/3`.
  """
  @spec scale(Skyline.scale() | nil, map(), [map()], DomainFocus.focus()) :: Skyline.scale() | nil
  def scale(held, groups, agents, focus) do
    here = for {_key, rows} <- groups, row <- rows, do: row[:done]

    there =
      if focus in [nil, :all], do: for(row <- agents, do: %{parts: row[:completed_3h]}), else: []

    Skyline.hold(held, here ++ there)
  end

  @doc """
  Every row of `sections` and `peers` with its key in the tree, what it was `opened_by`, the
  section its presence gives it and, under no focus, no domain: then rows of two domains may nest.
  """
  @spec placed([{String.t(), [map()]}], [map()], DomainFocus.focus()) :: [map()]
  def placed(sections, peers, focus) do
    here = for {key, rows} <- sections, row <- rows, do: Map.put(row, :section, key)
    there = Enum.map(peers, &Map.put_new(&1, :section, peer_section(&1)))

    leads =
      for %{project_slug: slug, place: %{key: key, lead?: true}} when is_binary(slug) <- here,
          do: {slug, key}

    leads = Map.new(leads)

    starters =
      for row <- here, key <- row[:away_workers] || [], into: %{}, do: {key, row.place.key}

    started_there = started_there(here, there)

    for row <- here ++ there do
      place = row[:place] || %{key: "slug:" <> row.slug}

      # A worker started from here on another machine, which does not know by whom.
      place =
        if starter = starters[place.key],
          do: Map.update(place, :up, [starter], &[starter | &1]),
          else: place

      # A worker here that a conversation on another machine started.
      place =
        if starter = row[:instance] == nil && started_there[row[:ref]],
          do:
            Map.merge(place, %{
              up: [starter | place[:up] || []],
              opened_by: starter
            }),
          else: place

      # Its own machine may have no lead with a row, while this one has.
      place =
        if row[:instance] && row[:project_slug],
          do: Map.update(place, :leads, [], &(&1 ++ List.wrap(leads[row.project_slug]))),
          else: place

      row = row |> Map.merge(place) |> Map.put(:say_working?, true)

      # What agents write to each other is no reply to the owner.
      row = if row[:theirs?] == false, do: Map.put(row, :unread?, false), else: row
      # Another machine counts what was done in every domain it may show, so under a focus
      # that number does not show.
      cond do
        focus in [nil, :all] -> Map.put(row, :domain, nil)
        row[:instance] -> Map.delete(row, :done)
        true -> row
      end
    end
  end

  # The rows of other machines that workers here stand under, by the worker's ref.
  defp started_there(here, there) do
    workers =
      for %{ref: ref, place: %{started_there: %{} = by}} <- here,
          do: %{instance: instance_name(), ref: ref, started_by_remote: by}

    rows =
      for %{instance: machine, place: %{key: key}} = row <- there do
        key = String.replace_prefix(key, machine <> ":", "")
        %{instance: machine, peer_key: key, session_id: row[:stuck_session]}
      end

    for {{_here, ref}, key} <- Starters.among(workers ++ rows), into: %{}, do: {ref, key}
  end

  @doc "The section of a linked machine's row. A question on a machine out of reach still waits."
  def peer_section(%{was: was}), do: group_section(was)
  def peer_section(row), do: group_section(row.presence)

  defp machine(row), do: row[:instance] || instance_name()

  @doc """
  Why the open thread stands apart: the machine filter says it first.
  """
  def elsewhere_label([{:row, row} | _], picked, project) do
    if project == nil or (picked != nil and machine(row) != picked),
      do: "Open on another machine",
      else: "Open outside #{project}"
  end

  defp tree(rows, opts, needs?) do
    rows
    |> Enum.sort_by(& &1.slug)
    |> Enum.sort_by(&RailDays.written_at/1, {:desc, DateTime})
    |> RailTree.build(
      known: opts[:known] || %{},
      lifted: &(needs?.(&1) or &1[:pinned?] == true),
      traced: &(&1[:pinned?] == true)
    )
  end

  # A reply they have not read needs them once its thread is done working, unless only agents
  # write there or its thread ended and the inbox let it go. What stands below a row says
  # nothing of its own reply, and that they have it open asks nothing of them.
  defp needs?(row, now) do
    row[:section] == "needs-you" or
      (unread?(row) and :working not in [row.presence, row[:was]] and
         row
         |> Map.drop([:under, :active])
         |> Map.put(:unread?, true)
         |> Presence.recency(now: now) == :inbox)
  end

  defp unread?(row) do
    (row[:unread?] == true or row[:was_unread?] == true) and row[:theirs?] != false
  end

  # What waits first, then what is stuck, then the replies.
  defp need(%{presence: :waiting}), do: 0
  defp need(%{was: :waiting}), do: 0
  defp need(row), do: if(row.presence == :stuck or row[:was] == :stuck, do: 1, else: 2)

  # What waits stands as Home lists it. What Home does not list comes after, newest first, as
  # an atom sorts after every number.
  defp home_place(row, asks), do: if(need(row) == 0, do: Map.get(asks, row.path, :unlisted))

  # What a branch draws once it is unfolded: what lives, then the idle ones, of which the
  # ones past the fifth stay behind one line, then a line that counts the ended ones. A
  # session ends by itself, so one the owner wrote in lately is not ended yet.
  defp arrange(row, now, open) do
    under = Enum.map(row.under, &arrange(&1, now, open))
    {live, rest} = Enum.split_with(under, &live?(&1, open))
    {ended, idle} = Enum.split_with(rest, &ended?(&1, now))
    more = Enum.drop(idle, @max_idle_nested)
    behind = MapSet.new(more ++ ended, & &1.key)

    Map.merge(row, %{
      under: under,
      branch: %{
        shown: Enum.reject(live ++ idle, &(&1.key in behind)),
        more: more,
        finished: ended
      }
    })
  end

  defp ended?(row, now) do
    since = DateTime.add(now, -Presence.inbox_window_hours(), :hour)
    wrote = row[:owner_last_wrote_at]

    row.presence == :off and row[:instance] == nil and
      (wrote == nil or DateTime.compare(wrote, since) == :lt)
  end

  defp live?(row, open) do
    RailTree.mark?(row) or row.presence in [:working, :waiting, :stuck] or
      RailTree.holds?(row, open) or
      row[:unread?] == true or (row[:guard_count] || 0) > 0 or RailTree.works_below?(row) or
      Enum.any?(row.branch.shown, &(not RailTree.mark?(&1)))
  end

  # Under a picked machine what waits or is stuck on another one still counts, a reply does not.
  defp needs_section(entries, away, open) do
    elsewhere =
      for(%{section: "needs-you"} = row <- away, row.slug != open, do: machine(row))
      |> Enum.frequencies()
      |> Enum.sort()

    if entries != [] or elsewhere != [] do
      %{
        key: "needs-you",
        label: "Needs you",
        count: length(entries),
        entries: same_failures(entries),
        replies: replies(entries),
        elsewhere: elsewhere
      }
    end
  end

  # The rows that stand here only for a reply, each with the turn they have not seen.
  defp replies(entries) do
    rows =
      Enum.flat_map(entries, fn
        {:row, row} -> [row]
        {:group, group} -> group.members
      end)

    for %{unread?: true, finished_at: %DateTime{} = at} = row <- rows,
        need(row) == 2 and (row[:count] || 0) == 0,
        do: %{slug: row[:there] || row.slug, instance: row[:instance], at: at}
  end

  # Three or more that stopped for one reason stand as one entry, where the first of them
  # stood, with one button to dismiss them all.
  defp same_failures(entries) do
    why = fn
      {:row, %{presence: :stuck, why: why}} when is_binary(why) -> why
      _other -> nil
    end

    many =
      entries |> Enum.group_by(why) |> Map.delete(nil) |> Map.filter(&(length(elem(&1, 1)) > 2))

    {entries, _done} =
      Enum.flat_map_reduce(entries, MapSet.new(), fn entry, done ->
        reason = why.(entry)

        cond do
          not is_map_key(many, reason) ->
            {[entry], done}

          reason in done ->
            {[], done}

          true ->
            {[{:failures, %{why: reason, rows: rows_of(many[reason])}}], MapSet.put(done, reason)}
        end
      end)

    entries
  end

  defp rows_of(entries), do: for({:row, row} <- entries, do: row)

  # A group's members on other machines carry its id, and a group holds rows on top alone.
  # A group with one row in the list draws as that row, in the section the row has on its
  # own: a heading over one thread only takes a line.
  defp groups_drawn(index, tops) do
    rows = for {_key, rows} <- tops, row <- rows, do: row

    by_slug =
      Map.merge(index.by_slug, for(%{group_id: id} = row <- rows, into: %{}, do: {row.slug, id}))

    many =
      rows |> Enum.map(&by_slug[&1.slug]) |> Enum.frequencies() |> Map.filter(&(elem(&1, 1) > 1))

    %{index | by_slug: Map.filter(by_slug, &is_map_key(many, elem(&1, 1)))}
  end

  defp put_aside(entries, false, _open, _now), do: {entries, []}

  defp put_aside(entries, true, open, now) do
    %{inbox: kept, older: older} = RailDays.by_recency(entries, open: open, now: now)
    {kept, newest_first(older)}
  end

  defp newest_first(entries) do
    Enum.sort_by(
      entries,
      fn
        {:row, row} -> row[:last_active_at] || ~U[1970-01-01 00:00:00Z]
        {:group, %{members: [row | _]}} -> row[:last_active_at] || ~U[1970-01-01 00:00:00Z]
      end,
      {:desc, DateTime}
    )
  end

  @doc """
  Each section's rows with thread groups gathered (ontic.web.shell.req.thread_groups):
  `sections` are {key, rows} in rail order (Needs you, then the rest). A row in a group joins it, and the group
  stands where its first row stood, in that row's section, as
  `{:group, %{id, name, collapsed, members}}` with its rows in the order
  they stood; every other row stays `{:row, row}`. A group holds the rows on
  top alone: what stands under one of them in the tree stays there.
  """
  @spec grouped(
          [{String.t(), [map()]}],
          ThreadGroups.index()
        ) :: %{String.t() => [entry()]}
  def grouped(sections, %{groups: []}),
    do: Map.new(sections, fn {key, rows} -> {key, Enum.map(rows, &{:row, &1})} end)

  def grouped(sections, %{groups: groups, by_slug: by_slug}) do
    keys = Enum.map(sections, &elem(&1, 0))

    placed =
      sections
      |> Enum.flat_map(fn {key, rows} -> Enum.map(rows, &{key, &1}) end)
      |> Enum.with_index(fn {key, row}, pos ->
        %{key: key, row: row, at: {Enum.find_index(keys, &(&1 == key)), pos}}
      end)

    info = Map.new(groups, &{&1.id, &1})

    members =
      placed
      |> Enum.filter(&info[by_slug[&1.row.slug]])
      |> Enum.group_by(&by_slug[&1.row.slug])
      |> Map.new(fn {id, rows} -> {id, Enum.sort_by(rows, & &1.at)} end)

    for key <- keys, into: %{} do
      entries =
        for %{key: ^key} = place <- placed,
            entry = entry(place, members[by_slug[place.row.slug]], info[by_slug[place.row.slug]]),
            do: entry

      {key, entries}
    end
  end

  defp group_section(presence) when presence in [:stuck, :waiting], do: "needs-you"
  defp group_section(_presence), do: "quiet"

  # A group stands where its most urgent row stood; its other rows go with it.
  defp entry(place, nil, _group), do: {:row, place.row}

  defp entry(%{at: at}, [%{at: at} | _] = members, group),
    do: {:group, Map.put(group, :members, Enum.map(members, & &1.row))}

  defp entry(_place, _members, _group), do: nil

  @doc "Whether `list/2` drew nothing, the open thread of another machine aside."
  @spec list_empty?(map()) :: boolean()
  def list_empty?(list),
    do: list.pins.entries == [] and list.needs == nil and list.days == [] and list.more == 0

  @doc "Whether `row` is of `project`. All are while no project filters the list."
  @spec of?(map(), {atom(), String.t()} | nil) :: boolean()
  def of?(_row, nil), do: true
  def of?(row, project), do: row[:of_project] == project
end
