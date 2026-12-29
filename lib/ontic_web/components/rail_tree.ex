defmodule OnticWeb.RailTree do
  @moduledoc """
  The rows of the rail and /threads as one tree (ontic.web.shell.req.rail_tree).

  `Ontic.Threads.Tree` says what stands under what on one machine. This says it for the rows
  one view draws: those of every machine, after the domain focus and the machine filter.

  A row is never dropped. It stands under the nearest one above it that has a row here. What an
  agent started and finds none stands under its project's lead, without a lead's row under one
  row for the project, and without a project on its own. A lead is always on top. A row that
  `lifted` names, since it needs the owner or is pinned, is on top too, and what is under it
  goes with it. It still counts for the rows above it, and `above` names the nearest one.

  A row has a `key`: `chat:<agent id>`, `thread:<thread id>` or `worker:<ticket ref>`, with
  `<machine>:` before it for another machine's. These say where it stands, each optional:

    * `up` - the keys it may stand under, the best first
    * `moved_to` - the key it goes on under on another machine
    * `lead?` - whether it leads its project
    * `by_agent?` - whether an agent started it
    * `leads` - the keys of its project's lead, the best first
    * `home` - the project's own row, a map with a key, drawn when no lead has one
    * `domain` - rows of two domains never nest; nil nests under any
    * `unseen_workers` - how many workers it runs that have no row on any page
    * `counted_by` - for a worker that a linked machine started on another one, the machine
      that started it, which counts it among its own `descendants` too
    * `descendants` - on another machine's row, how much that machine says works below it.
      What of that has no row here counts too, as helpers
  """

  @typedoc "A row as it is drawn: the ones under it, and what works at any depth below it."
  @type tree :: %{
          required(:key) => String.t(),
          required(:above) => map() | nil,
          required(:under) => [tree()],
          required(:active) => active(),
          optional(atom()) => term()
        }

  @type active :: %{
          threads: non_neg_integer(),
          workers: non_neg_integer(),
          helpers: non_neg_integer()
        }

  @none %{threads: 0, workers: 0, helpers: 0}
  @busy [:working, :waiting]

  @doc """
  The rows on top, each with the ones under it, in the order of `rows`, the projects' rows last.

    * `lifted` - whether a row stands on top whatever is above it
    * `known` - by key, the `up` and `moved_to` of conversations with no row here, so the
      way up goes through them
    * `traced` - whether a lifted row leaves a mark where it would stand, a map whose
      `pin_of` is its key (ontic.web.shell.req.thread_pins)
  """
  @spec build([map()], keyword()) :: [tree()]
  def build(rows, opts \\ []) do
    lifted = Keyword.get(opts, :lifted, fn _row -> false end)
    traced = Keyword.get(opts, :traced, fn _row -> false end)
    rows = Enum.uniq_by(rows, & &1.key)
    here = Map.new(rows, &{&1.key, &1})
    known = Map.merge(Keyword.get(opts, :known, %{}), here)

    above = rows |> Map.new(&{&1.key, above(&1, here, known)}) |> without_loops(here)

    # Threads on two machines can name one project. This machine's page of it goes first.
    homes =
      for(
        row <- Enum.sort_by(rows, &(&1[:instance] != nil)),
        %{key: key} = home <- [above[row.key]],
        do: {key, home}
      )
      |> Enum.uniq_by(&elem(&1, 0))

    above = Map.new(above, fn {key, up} -> {key, key_of(up)} end)

    all = Map.merge(Map.new(homes), here)
    active = active(rows, above)

    {top, _under} = Enum.split_with(rows, &(above[&1.key] == nil or lifted.(&1)))

    under =
      for row <- rows, up = above[row.key], reduce: %{} do
        under ->
          cond do
            not lifted.(row) -> Map.update(under, up, [row], &[row | &1])
            traced.(row) -> Map.update(under, up, [mark(row)], &[mark(row) | &1])
            true -> under
          end
      end
      |> Map.new(fn {key, rows} -> {key, Enum.reverse(rows)} end)

    # The owner writes in no project's row, so those stand last, by name, and never move.
    drawn_homes =
      for(
        {key, home} <- homes,
        Enum.any?(under[key] || [], &(not mark?(&1))),
        do: put_last_active(home, under[key])
      )
      |> Enum.sort_by(&{&1[:label], &1.key})

    draw = fn row, draw ->
      Map.merge(row, %{
        above: all[above[row.key]],
        under: for(child <- Map.get(under, row.key, []), do: draw.(child, draw)),
        active: Map.get(active, row.key, @none)
      })
    end

    Enum.map(top ++ drawn_homes, &draw.(&1, draw))
  end

  @doc "Every row of `trees`, each before the ones under it."
  @spec rows([tree()]) :: [tree()]
  def rows(trees), do: Enum.flat_map(trees, &[&1 | rows(&1.under)])

  @doc "Whether a row only marks where a pinned one would stand."
  @spec mark?(map()) :: boolean()
  def mark?(row), do: is_map_key(row, :pin_of)

  defp mark(row) do
    %{
      key: "pin:" <> row.key,
      slug: "pin:" <> row.slug,
      pin_of: row.key,
      dom: row[:id] || "thread-row-" <> row.slug,
      label: row.label,
      handle: row[:handle],
      presence: :off,
      ref: row[:ref],
      helpers: []
    }
  end

  @doc "What `active` reads with nothing below."
  @spec none() :: active()
  def none, do: @none

  @doc "How many work or wait below a row, of any kind."
  @spec active_count(map()) :: non_neg_integer()
  def active_count(%{active: active}), do: active.threads + active.workers + active.helpers
  def active_count(_row_of_no_tree), do: 0

  @doc "The row under `row`, at any depth, that is the open thread's or has its helper, or nil."
  @spec find(map(), String.t()) :: map() | nil
  def find(row, open) do
    Enum.find_value(row[:under] || [], &if(own?(&1, open), do: &1, else: find(&1, open)))
  end

  @doc "Whether a row is the open thread's, has its helper or stands above it."
  @spec holds?(map(), String.t() | nil) :: boolean()
  def holds?(_row, nil), do: false
  def holds?(row, open), do: own?(row, open) or find(row, open) != nil

  defp own?(row, open),
    do: row.slug == open or Enum.any?(row[:helpers] || [], &(&1.slug == open))

  ## Upwards

  # The key a row stands under, the project's own row, or nil.
  defp above(%{lead?: true}, _here, _known), do: nil

  defp above(row, here, known) do
    {found, _seen} = first_row(row[:up] || [], row, here, known, MapSet.new([row.key]))
    found || fallback(row, here)
  end

  defp fallback(%{by_agent?: true} = row, here) do
    Enum.find(row[:leads] || [], row[:home], &(&1 != row.key and shown?(&1, row, here)))
  end

  defp fallback(_row, _here), do: nil

  # Depth first, and no key twice, so a loop among hidden ones ends.
  defp first_row(keys, row, here, known, seen) do
    Enum.reduce_while(keys, {nil, seen}, fn key, {nil, seen} ->
      case visit(key, row, here, known, seen) do
        {nil, seen} -> {:cont, {nil, seen}}
        found -> {:halt, found}
      end
    end)
  end

  defp visit(key, row, here, known, seen) do
    if key in seen do
      {nil, seen}
    else
      seen = MapSet.put(seen, key)
      place = known[key] || %{}

      # A thread that moved goes on over there, also while its old row still shows.
      with {nil, seen} <- first_row(List.wrap(place[:moved_to]), row, here, known, seen) do
        cond do
          shown?(key, row, here) -> {key, seen}
          place[:lead?] == true -> {nil, seen}
          true -> first_row(place[:up] || [], row, here, known, seen)
        end
      end
    end
  end

  defp shown?(key, row, here) do
    case here do
      %{^key => other} -> same_domain?(row[:domain], other[:domain])
      _none -> false
    end
  end

  defp same_domain?(a, b), do: is_nil(a) or is_nil(b) or a == b

  # Rows can stand in a ring, as when one moves under its own child. The oldest of them goes
  # to the lead, which is always on top, or stands on its own.
  defp without_loops(above, here) do
    {above, _done} =
      Enum.reduce(Map.keys(above), {above, MapSet.new()}, fn key, {above, done} ->
        case ring(key, above, done, []) do
          {nil, done} ->
            {above, done}

          {ring, done} ->
            row = ring |> Enum.map(&here[&1]) |> Enum.min_by(&age/1)
            {Map.put(above, row.key, fallback(row, here)), done}
        end
      end)

    above
  end

  defp ring(key, above, done, path) do
    cond do
      not is_binary(key) or key in done ->
        {nil, MapSet.union(done, MapSet.new(path))}

      key in path ->
        {[key | Enum.take_while(path, &(&1 != key))], MapSet.union(done, MapSet.new(path))}

      true ->
        ring(above[key], above, done, [key | path])
    end
  end

  defp age(row) do
    at = row[:created_at]
    {if(at, do: DateTime.to_unix(at, :microsecond), else: 0), row.key}
  end

  # A project's row is as recent as the threads under it.
  defp put_last_active(home, rows) do
    case for(%{last_active_at: %DateTime{} = at} <- rows, do: at) do
      [] -> home
      times -> Map.put(home, :last_active_at, Enum.max(times, DateTime))
    end
  end

  defp key_of(%{key: key}), do: key
  defp key_of(key), do: key

  ## What works below

  defp active(rows, above) do
    Enum.reduce(rows, %{}, fn row, sums ->
      helpers = Enum.count(row[:helpers] || [], &(&1[:presence] in @busy))
      kind = if row[:ref], do: :workers, else: :threads
      busy = if row[:presence] in @busy, do: 1, else: 0

      unseen = row[:unseen_workers] || 0
      sums = sums |> add(row.key, :helpers, helpers) |> add(row.key, :workers, unseen)

      Enum.reduce(line(above[row.key], above), sums, fn key, sums ->
        sums |> add(key, :helpers, helpers) |> add(key, :workers, unseen) |> add(key, kind, busy)
      end)
    end)
    |> unseen_there(rows, above)
  end

  # Another machine counts everything below its row, the helpers too, which have no row here.
  # The deepest rows go first, so what one adds counts once in those above it.
  defp unseen_there(sums, rows, above) do
    here = Map.new(rows, &{&1.key, &1})

    rows
    |> Enum.filter(&((&1[:descendants] || 0) > 0))
    |> Enum.sort_by(&length(line(above[&1.key], above)), :desc)
    |> Enum.reduce({sums, %{}}, fn row, {sums, seen} ->
      rest = max(row.descendants - Map.get(seen, row.key, 0), 0)
      rest = max(rest - busy_below(row, rows, above), 0)
      line = line(above[row.key], above)
      sums = Enum.reduce([row.key | line], sums, &add(&2, &1, :helpers, rest))
      there = Enum.filter(line, &(here[&1][:instance] == row.instance))
      {sums, Enum.reduce(there, seen, &Map.update(&2, &1, rest, fn n -> n + rest end))}
    end)
    |> elem(0)
  end

  defp busy_below(row, rows, above) do
    Enum.count(rows, fn other ->
      other[:presence] in @busy and row.instance in [other[:instance], other[:counted_by]] and
        row.key in line(above[other.key], above)
    end)
  end

  defp line(nil, _above), do: []
  defp line(key, above), do: [key | line(above[key], above)]

  defp add(sums, _key, _kind, 0), do: sums

  defp add(sums, key, kind, n),
    do: Map.update(sums, key, %{@none | kind => n}, &Map.update!(&1, kind, fn m -> m + n end))
end
