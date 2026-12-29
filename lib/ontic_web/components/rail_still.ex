defmodule OnticWeb.RailStill do
  @moduledoc """
  The threads as they were drawn when the owner began to use the list
  (ontic.web.shell.req.hold_still), each row with what it says now. For the rail and /threads.
  """

  @layout [:above, :from, :by, :needs?, :shown_at]

  @doc """
  `list` (`OnticWeb.Rail.list/2`) in the places of `held`, the one they hold. A row that left
  the list goes, a pinned one goes to the pins, and what is new stands last under New.
  `unfolded` holds the keys of the rows whose branch shows.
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

    old_needs = redraw_all(needs(held), now)
    days = for day <- held.days, do: %{day | entries: redraw_all(day.entries, now)}

    drawn =
      (old_needs ++ Enum.flat_map(days, & &1.entries))
      |> Enum.flat_map(&drawn(&1, now))
      |> MapSet.new()

    new = Enum.flat_map(entries, &undrawn(&1, drawn))
    days = Enum.reject(days, &(&1.entries == []))

    %{
      list
      | needs:
          (held.needs && old_needs != [] && put_needs(held.needs, list.needs, old_needs)) || nil,
        days: if(new == [], do: days, else: days ++ [%{key: "new", label: "New", entries: new}])
    }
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
