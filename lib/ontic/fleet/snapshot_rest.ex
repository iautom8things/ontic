defmodule Ontic.Fleet.SnapshotRest do
  @moduledoc """
  What a snapshot left out to stay under its cap, in pages (ontic.access.req.peer_snapshot_rest).

  The machine that sends it names each page in `rest` by a digest of what is in it. The one that
  reads asks for the pages it does not have yet and puts all of them into the snapshot, so its
  pages list everything. The rows that change least come first in each list. A change then makes a
  new last page, and the others are not sent again.
  """

  @page_bytes 200 * 1024
  # A row that is larger than a page has one alone, and one over this is not offered.
  @page_max 2 * 1024 * 1024
  @most 12
  # What the owner can act on comes first, in case there are more pages than that.
  @lists ~w(waiting agents workers flows pr_watches answered snoozed steps)
  @rows ~w(agents workers flows pr_watches)
  @parts %{
    "waiting" => ~w(detail digest),
    "answered" => ~w(detail digest),
    "snoozed" => ~w(detail digest),
    "flows" => ~w(steps)
  }

  @type page :: %{String.t() => term()}

  @doc "The largest page that is sent and read, in bytes."
  @spec page_max() :: pos_integer()
  def page_max, do: @page_max

  @doc "How many pages belong to a snapshot at most."
  @spec most() :: pos_integer()
  def most, do: @most

  @doc """
  The pages of `left`, a list of rows for each list that lost some, as digest and JSON. The list
  `waiting`, `answered` or `snoozed` holds the details of items, and `steps` those of flows.
  """
  @spec pages(%{String.t() => [map()]}) :: [{String.t(), String.t()}]
  def pages(left) do
    for list <- @lists, page <- cut(left[list] || []) do
      json =
        IO.iodata_to_binary([
          ~s({"list":"),
          list,
          ~s(","rows":[),
          Enum.intersperse(page, ","),
          "]}"
        ])

      {Base.url_encode64(:crypto.hash(:sha256, json), padding: false), json}
    end
    |> Enum.reject(fn {_digest, json} -> byte_size(json) > @page_max end)
    |> Enum.take(@most)
  end

  defp cut(rows) do
    rows
    |> Enum.map(&Jason.encode!/1)
    |> Enum.chunk_while(
      {[], 0},
      fn row, {page, size} ->
        if page != [] and size + byte_size(row) > @page_bytes,
          do: {:cont, Enum.reverse(page), {[row], byte_size(row)}},
          else: {:cont, {[row | page], size + byte_size(row) + 1}}
      end,
      fn
        {[], _size} -> {:cont, nil}
        {page, _size} -> {:cont, Enum.reverse(page), nil}
      end
    )
  end

  @doc "The digests of the pages that `snapshot` names. An older Ontic names none."
  @spec named(map()) :: [String.t()]
  def named(%{"rest" => [_ | _] = rest}),
    do: rest |> Enum.filter(&is_binary/1) |> Enum.take(@most)

  def named(_snapshot), do: []

  @doc "`snapshot` with what `pages` hold, and `truncated` with what is still missing."
  @spec put(map(), [page()]) :: map()
  def put(snapshot, pages) do
    # The last page of a list is the one next to what the snapshot kept. A part can belong to a row
    # that was cut too, so the rows come first.
    {rows, parts} = Enum.split_with(pages, &(&1["list"] in @rows))
    Enum.reduce(Enum.reverse(rows) ++ parts, snapshot, &put_page/2)
  end

  defp put_page(%{"list" => list, "rows" => [_ | _] = rows}, snapshot) when list in @rows do
    # The first of them was the last of its list.
    snapshot
    |> Map.update(list, Enum.reverse(rows), &(List.wrap(&1) ++ Enum.reverse(rows)))
    |> Map.update("truncated", %{}, fn
      %{^list => n} = counts when is_integer(n) -> %{counts | list => max(n - length(rows), 0)}
      other -> other
    end)
  end

  defp put_page(%{"list" => "steps", "rows" => rows}, snapshot),
    do: put_parts(snapshot, "flows", rows)

  defp put_page(%{"list" => list, "rows" => rows}, snapshot) when is_map_key(@parts, list),
    do: put_parts(snapshot, list, rows)

  # A list this Ontic does not know.
  defp put_page(_page, snapshot), do: snapshot

  defp put_parts(snapshot, list, rows) do
    parts =
      for %{"id" => id} = row <- List.wrap(rows), into: %{}, do: {id, Map.take(row, @parts[list])}

    Map.update(snapshot, list, [], fn items ->
      for item <- List.wrap(items), do: Map.merge(item, parts[item["id"]] || %{})
    end)
  end
end
