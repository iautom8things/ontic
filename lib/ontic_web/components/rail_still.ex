defmodule OnticWeb.RailStill do
  @moduledoc """
  The threads as they were drawn when the owner began to use the list
  (ontic.web.shell.req.hold_still), each row with what it says now. For the rail and /threads.
  """

  @layout [:above, :from, :by, :needs?, :shown_at]

  @doc """
  `list` (`OnticWeb.RailList.list/2`) in the places of `held`, the one they hold. A row that left
  the list goes, a pinned one goes to the pins, and what is new stands last under New. A
  reply they marked read here (`reading/2`) stands where it belongs at once, and Undo brings
  it back to the place it had. `unfolded` holds the keys of the rows whose branch shows.
  """
  @spec keep(map(), map() | nil, Enumerable.t()) :: map()
  def keep(list, nil, _unfolded), do: list

  def keep(list, held, unfolded) do
    entries = needs(list) ++ Enum.flat_map(list.days, & &1.entries)

    now = %{
      rows:
        entries
        |> Enum.flat_map(&tops/1)
        |> Enum.flat_map(&with_under/1)
        |> Map.new(&{&1.key, &1}),
      groups: for({:group, group} <- entries, into: %{}, do: {group.id, group}),
      unfolded: unfolded
    }

    read = read(list, entries, held[:reading])
    old_needs = redraw_all(needs(held), %{now | rows: Map.drop(now.rows, read)})
    days = for day <- held.days, do: %{day | entries: redraw_all(day.entries, now)}

    drawn =
      (old_needs ++ Enum.flat_map(days, & &1.entries))
      |> Enum.flat_map(&drawn(&1, now))
      |> MapSet.new()

    days = days |> Enum.reject(&(&1.entries == [])) |> put_back(list.days, drawn, read)
    drawn = MapSet.union(drawn, MapSet.new(read))
    new = Enum.flat_map(entries, &undrawn(&1, drawn))

    %{
      list
      | needs:
          (held.needs && old_needs != [] && put_needs(held.needs, list.needs, old_needs)) || nil,
        days: if(new == [], do: days, else: days ++ [%{key: "new", label: "New", entries: new}])
    }
  end

  @doc "`held` once the owner marked `rows`, a `mark_replies` event's, read in the list."
  @spec reading(map() | nil, map()) :: map() | nil
  def reading(%{} = held, %{"rows" => rows}) when is_list(rows) do
    asked = for %{"slug" => slug} = row <- rows, into: MapSet.new(), do: {row["instance"], slug}
    Map.update(held, :reading, asked, &MapSet.union(&1, asked))
  end

  def reading(held, _params), do: held

  # The keys of the rows they marked read that need them no more.
  defp read(_list, _entries, nil), do: []

  defp read(list, entries, reading) do
    unread = for entry <- needs(list), row <- tops(entry), into: MapSet.new(), do: row.key

    for entry <- entries,
        row <- tops(entry),
        {row[:instance], row[:there] || row.slug} in reading and row.key not in unread,
        do: row.key
  end

  # Those rows among the days they stand in now, each above the first entry that follows it there.
  defp put_back(days, _now, _drawn, []), do: days

  defp put_back(days, now, drawn, read) do
    read = MapSet.new(read)

    for {day, nth} <- Enum.with_index(now),
        entry <- day.entries,
        back <- undrawn(entry, drawn),
        Enum.all?(tops(back), &(&1.key in read)),
        reduce: days do
      days ->
        if Enum.any?(days, &(&1.key == day.key)) do
          for old <- days, do: if(old.key == day.key, do: put_among(old, back, day), else: old)
        else
          later = now |> Enum.drop(nth + 1) |> MapSet.new(& &1.key)
          {above, below} = Enum.split_while(days, &(&1.key not in later))
          above ++ [%{day | entries: [back]} | below]
        end
    end
  end

  defp put_among(old, back, day) do
    at =
      for {entry, at} <- Enum.with_index(day.entries),
          row <- tops(entry),
          into: %{},
          do: {row.key, at}

    place = fn entry -> entry |> tops() |> Enum.map(&Map.get(at, &1.key, -1)) |> Enum.max() end
    {above, below} = Enum.split_while(old.entries, &(place.(&1) <= place.(back)))
    %{old | entries: above ++ [back | below]}
  end

  defp needs(%{needs: %{entries: entries}}), do: entries
  defp needs(_list), do: []

  # The heading says how many need them now, in the lines it had.
  defp put_needs(held, now, entries) do
    now = now || %{count: 0, replies: []}
    %{held | entries: entries, count: now.count, replies: now.replies}
  end

  defp tops({:row, row}), do: [row]
  defp tops({:group, group}), do: group.members
  defp tops({:failures, failures}), do: failures.rows

  defp with_under(row), do: [row | Enum.flat_map(row[:under] || [], &with_under/1)]

  defp redraw_all(entries, now), do: Enum.flat_map(entries, &redraw(&1, now))

  defp redraw({:row, row}, now), do: for(row <- rows([row], now), do: {:row, row})

  defp redraw({:group, group}, now) do
    case rows(group.members, now) do
      [] -> []
      members -> [{:group, Map.put(now.groups[group.id] || group, :members, members)}]
    end
  end

  defp redraw({:failures, failures}, now) do
    case rows(failures.rows, now) do
      [] -> []
      rows -> [{:failures, %{failures | rows: rows}}]
    end
  end

  defp rows(rows, now),
    do: for(%{key: key} = row <- rows, fresh = now.rows[key], do: row(fresh, row, now))

  # A branch that shows keeps its rows too.
  defp row(fresh, held, now) do
    row = Map.merge(fresh, Map.take(held, @layout))

    if held.key in now.unfolded and is_map(held[:branch]),
      do: %{row | branch: Map.new(held.branch, fn {part, rows} -> {part, rows(rows, now)} end)},
      else: row
  end

  defp drawn(entry, now), do: entry |> tops() |> Enum.flat_map(&drawn_row(&1, now))

  defp drawn_row(row, now) do
    below =
      if row.key in now.unfolded and is_map(row[:branch]),
        do: row.branch |> Map.values() |> Enum.concat() |> Enum.flat_map(&drawn_row(&1, now)),
        else: []

    [row.key | below]
  end

  defp undrawn(entry, drawn) do
    case Enum.reject(tops(entry), &(&1.key in drawn)) do
      [] -> []
      rows -> undrawn(entry, rows, length(rows) == length(tops(entry)))
    end
  end

  defp undrawn(entry, _rows, true), do: [entry]
  defp undrawn(_entry, rows, false), do: for(row <- rows, do: {:row, row})
end
