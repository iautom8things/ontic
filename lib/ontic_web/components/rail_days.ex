defmodule OnticWeb.RailDays do
  @moduledoc """
  The quiet threads by day (ontic.web.shell.req.rail_days): Pinned, then
  Today, Yesterday and Earlier by when the owner last wrote in each, with the
  first 8 shown and the rest behind one Show more. The rail and /threads
  split their entries (`OnticWeb.Rail.grouped/4`) with `split/2`, so the
  desk and the phone read the same list.

  What needs the owner never hides behind Show more: a row that waits, is
  stuck or works, one with something at work below it, one with a reply they have
  not read, a pinned one and the open thread's own row always show.
  """

  alias Ontic.Agents.Presence
  alias Ontic.Stamp
  alias OnticWeb.RailTree

  @shown 8
  @max_visible 24
  @labels [pinned: "Pinned", today: "Today", yesterday: "Yesterday", earlier: "Earlier"]

  @type day :: %{
          key: String.t(),
          label: String.t(),
          entries: [OnticWeb.Rail.entry()]
        }

  @doc "How many quiet threads show before Show more."
  @spec shown() :: pos_integer()
  def shown, do: @shown

  @doc "Maximum default visible entries in the rail before folding overflow behind Show more."
  @spec max_visible() :: pos_integer()
  def max_visible, do: @max_visible

  @doc """
  `entries` by day, keeping their order within each, and how many are left
  behind Show more (0 with `all?`). A day with nothing to show is left out.

    * `open` - the open thread's slug, whose row always shows
    * `all?` - Show more was tapped
    * `at` - a row's time, `written_at/1` by default
    * `older` - slugs that go behind Show more however few rows there are
      (the older project managers of `Ontic.Agents.Presence.fold/2`)
    * `now` - what today is read against
    * `recent?` - one Recent heading over them all, for the inbox, whose rows
      are all of the last two days
  """
  @spec split([OnticWeb.Rail.entry()], keyword()) :: {[day()], non_neg_integer()}
  def split(entries, opts \\ []) do
    open = opts[:open]
    at = Keyword.get(opts, :at, &written_at/1)
    older = Keyword.get(opts, :older, MapSet.new())
    now = Keyword.get(opts, :now, DateTime.utc_now())

    max_visible = Keyword.get(opts, :max_visible, @max_visible)

    by_day = Enum.group_by(entries, &day(&1, at, now))
    ordered = for {day, _label} <- @labels, entry <- Map.get(by_day, day, []), do: {day, entry}

    {kept, left} =
      if opts[:all?],
        do: {ordered, []},
        else: keep(ordered, open, older, max_visible)

    # Show 1 more would take the line the row itself needs.
    {kept, left} = if length(left) == 1, do: {ordered, []}, else: {kept, left}

    days =
      for {day, label} <- @labels,
          rows = for({^day, entry} <- kept, do: entry),
          rows != [],
          do: %{key: Atom.to_string(day), label: label, entries: rows}

    days =
      if opts[:recent?] == true and days != [] do
        [%{key: "recent", label: "Recent", entries: Enum.flat_map(days, & &1.entries)}]
      else
        days
      end

    {days, length(left)}
  end

  @doc """
  `entries` by `Ontic.Agents.Presence.recency/2`, keeping their order
  (ontic.web.shell.req.inbox_recency). A group goes to the inbox when any
  member does.
  Options are `recency/2`'s.
  """
  @spec by_recency([OnticWeb.Rail.entry()], keyword()) :: %{
          inbox: [OnticWeb.Rail.entry()],
          older: [OnticWeb.Rail.entry()]
        }
  def by_recency(entries, opts \\ []) do
    opts = Keyword.put_new_lazy(opts, :now, &DateTime.utc_now/0)

    Map.merge(
      %{inbox: [], older: []},
      Enum.group_by(entries, &entry_recency(&1, opts))
    )
  end

  defp entry_recency({:row, row}, opts), do: Presence.recency(row, opts)

  defp entry_recency({:group, %{members: members}}, opts) do
    if Enum.any?(members, &(Presence.recency(&1, opts) == :inbox)), do: :inbox, else: :older
  end

  # Strictly caps default visible entries to `max_visible` (plus the currently
  # open thread, which never hides) while keeping at most `@shown` quiet rows.
  # Priority order when trimming overflow: open > urgent (waiting/stuck/working/
  # helpers) > pinned > unread > quiet (not in `older`). Original order is
  # preserved among kept entries.
  defp keep(ordered, open, older, max_visible) do
    indexed = Enum.with_index(ordered)

    # Select indexes to keep: open is unconditionally kept, and so is a project's row with
    # work below it, since it always stands last; all other items compete for up to
    # `max_visible` slots by priority tier.
    {open_idxs, rest} =
      Enum.split_with(indexed, fn {{_day, entry}, _i} ->
        open_entry?(entry, open) or busy_project?(entry)
      end)

    open_set = MapSet.new(open_idxs, &elem(&1, 1))
    budget = max(max_visible - MapSet.size(open_set), 0)

    # First keep up to `@shown` quiet/always slots in natural order, then ensure
    # high-priority items (urgent, pinned, unread) win over overflow quiet rows
    # when total exceeds `max_visible`.
    {urgent, after_urgent} =
      Enum.split_with(rest, fn {{_day, entry}, _i} -> urgent_entry?(entry) end)

    {pinned, after_pinned} =
      Enum.split_with(after_urgent, fn {{_day, entry}, _i} -> pinned_entry?(entry) end)

    {unread, quiet} =
      Enum.split_with(after_pinned, fn {{_day, entry}, _i} -> unread_entry?(entry) end)

    {selected_always, remaining} =
      take_budget([urgent, pinned, unread], budget)

    quiet_slots = min(@shown, remaining)

    selected_quiet =
      quiet
      |> Enum.reject(fn {{_day, entry}, _i} -> older?(entry, older) end)
      |> Enum.take(quiet_slots)
      |> Enum.map(&elem(&1, 1))

    kept_set =
      open_set
      |> MapSet.union(MapSet.new(selected_always))
      |> MapSet.union(MapSet.new(selected_quiet))

    {kept, left} =
      Enum.split_with(indexed, fn {_item, i} -> MapSet.member?(kept_set, i) end)

    {Enum.map(kept, &elem(&1, 0)), Enum.map(left, &elem(&1, 0))}
  end

  defp take_budget(tiers, budget) do
    Enum.reduce(tiers, {[], budget}, fn tier, {acc, rem_budget} ->
      if rem_budget <= 0 do
        {acc, 0}
      else
        taken = tier |> Enum.take(rem_budget) |> Enum.map(&elem(&1, 1))
        {acc ++ taken, rem_budget - length(taken)}
      end
    end)
  end

  defp busy_project?({:row, %{project_row?: true} = row}), do: RailTree.active_count(row) > 0
  defp busy_project?(_entry), do: false

  defp older?({:row, row}, older), do: MapSet.member?(older, row.slug)
  defp older?({:group, _group}, _older), do: false

  # A group is pinned when its first row is, and as recent as its newest.
  defp day({:group, %{members: [first | _] = members}}, at, now) do
    if first[:pinned?] == true,
      do: :pinned,
      else: members |> Enum.map(at) |> newest(now)
  end

  defp day({:row, %{pinned?: true}}, _at, _now), do: :pinned
  defp day({:row, row}, at, now), do: newest([at.(row)], now)

  @doc """
  When the owner last wrote in a row's thread, else when it was made. What an agent
  does there never moves it (ontic.web.shell.req.rail_days).
  """
  @spec written_at(map()) :: DateTime.t()
  def written_at(row),
    do: row[:owner_last_wrote_at] || row[:created_at] || ~U[1970-01-01 00:00:00Z]

  defp newest(times, now) do
    case Enum.reject(times, &is_nil/1) do
      [] -> :earlier
      times -> times |> Enum.max(DateTime) |> Stamp.day(now)
    end
  end

  defp open_entry?({:group, %{members: members}}, open),
    do: Enum.any?(members, &RailTree.holds?(&1, open))

  defp open_entry?({:row, row}, open), do: RailTree.holds?(row, open)

  defp urgent_entry?({:group, %{members: members}}), do: Enum.any?(members, &urgent_row?/1)
  defp urgent_entry?({:row, row}), do: urgent_row?(row)

  defp urgent_row?(row) do
    (row[:count] || 0) > 0 or
      row[:presence] in [:waiting, :stuck, :working] or
      (row[:helpers] || []) != [] or RailTree.active_count(row) > 0
  end

  defp pinned_entry?({:group, %{members: members}}),
    do: Enum.any?(members, &(&1[:pinned?] == true))

  defp pinned_entry?({:row, row}), do: row[:pinned?] == true

  defp unread_entry?({:group, %{members: members}}),
    do: Enum.any?(members, &(&1[:unread?] == true))

  defp unread_entry?({:row, row}), do: row[:unread?] == true
end
