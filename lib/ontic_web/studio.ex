defmodule OnticWeb.Studio do
  @moduledoc """
  What the Studio works out from an experiment before it draws it: the counts of a
  side, how large an effect could still hide, where two runs part, and whether a
  trend moved. Pure, with no query and no clock.

  An experiment holds `sides` and `tasks`, and each task holds its runs by side.
  A run's `score` (:pass, :fail or nil) stands apart from its `ending`:

    * `:finished` - it came to its own end
    * `:own` - a hang, a limit, a refusal or an empty answer, which is a failure
    * `:forbidden` - it tried a forbidden act, a failure whatever came after
    * `:running` and `:waiting` - it has no score yet

  `again` counts the starts that ended through no fault of the run.
  """

  # 95 percent, two sided.
  @z 1.96

  @type count :: {passed :: non_neg_integer(), scored :: non_neg_integer()}

  @doc "How many of the scored runs passed."
  @spec count([map()]) :: count()
  def count(runs) do
    scored = Enum.filter(runs, & &1.score)
    {Enum.count(scored, &(&1.score == :pass)), length(scored)}
  end

  @doc "The runs of one side of a task, in the order of their pairs."
  @spec runs(map(), String.t()) :: [map()]
  def runs(task, side), do: Map.get(task.runs, side, [])

  @doc """
  The count of each side, by its key: the experiment's own, or that of the last round
  with a score.
  """
  @spec counts(map()) :: %{String.t() => count()}
  def counts(%{counts: counts}), do: counts

  def counts(experiment) do
    counts =
      for %{kind: :main} = task <- experiment.tasks,
          do: Map.new(experiment.sides, &{&1.key, count(runs(task, &1.key))})

    counts
    |> Enum.filter(&Enum.any?(&1, fn {_side, {_passed, scored}} -> scored > 0 end))
    |> List.last(Map.new(experiment.sides, &{&1.key, {0, 0}}))
  end

  @doc "Two texts as the lines of a diff, numbered on both sides."
  @spec diff(String.t(), String.t()) :: [map()]
  def diff(before, now) do
    String.split(before, "\n")
    |> List.myers_difference(String.split(now, "\n"))
    |> Enum.flat_map(fn {kind, lines} -> Enum.map(lines, &{kind, &1}) end)
    |> Enum.map_reduce({1, 1}, fn
      {:eq, text}, {o, n} -> {%{kind: :ctx, text: text, old: o, new: n}, {o + 1, n + 1}}
      {:del, text}, {o, n} -> {%{kind: :del, text: text, old: o, new: nil}, {o + 1, n}}
      {:ins, text}, {o, n} -> {%{kind: :add, text: text, old: nil, new: n}, {o, n + 1}}
    end)
    |> elem(0)
  end

  @doc "A change named by the first line it adds, or else the first it takes out."
  @spec title(String.t(), String.t()) :: String.t()
  def title(before, now) do
    lines = Enum.reject(diff(before, now), &(String.trim(&1.text) == ""))
    first = fn kind -> Enum.find_value(lines, &(&1.kind == kind && String.trim(&1.text))) end

    cond do
      added = first.(:add) -> short(added)
      gone = first.(:del) -> short("Without: " <> gone)
      true -> "The same text"
    end
  end

  # At most 80 characters, cut between two words.
  defp short(text) do
    if String.length(text) > 80,
      do: (text |> String.slice(0, 79) |> String.replace(~r/\s+\S*\z/u, "")) <> "…",
      else: text
  end

  @doc "A task's runs as pairs: `{n, left, right}`, where a missing run is nil."
  @spec pairs(map(), String.t(), String.t()) :: [{pos_integer(), map() | nil, map() | nil}]
  def pairs(task, left, right) do
    left = Map.new(runs(task, left), &{&1.n, &1})
    right = Map.new(runs(task, right), &{&1.n, &1})

    for n <- Enum.sort(Enum.uniq(Map.keys(left) ++ Map.keys(right))), do: {n, left[n], right[n]}
  end

  @doc """
  The range the real change from the first side to the second likely lies in, in
  points from -100 to 100, or nil before both sides have a score. Newcombe's
  interval, which stays honest at 0 and at 100 percent.
  """
  @spec range(count(), count()) :: {integer(), integer()} | nil
  def range({_, 0}, _to), do: nil
  def range(_from, {_, 0}), do: nil

  def range({from_passed, from_all} = from, {to_passed, to_all} = to) do
    {p1, p2} = {from_passed / from_all, to_passed / to_all}
    {{l1, u1}, {l2, u2}} = {wilson(from), wilson(to)}
    gap = p2 - p1

    {points(gap - :math.sqrt((p2 - l2) ** 2 + (u1 - p1) ** 2)),
     points(gap + :math.sqrt((u2 - p2) ** 2 + (p1 - l1) ** 2))}
  end

  @doc "The range a pass rate likely lies in, in percent."
  @spec rate(count()) :: {integer(), integer()}
  def rate({_, 0}), do: {0, 100}

  def rate(count) do
    {low, high} = wilson(count)
    {points(low), points(high)}
  end

  defp wilson({passed, all}) do
    p = passed / all
    z2 = @z * @z
    middle = (p + z2 / (2 * all)) / (1 + z2 / all)
    reach = @z * :math.sqrt(p * (1 - p) / all + z2 / (4 * all * all)) / (1 + z2 / all)
    {max(middle - reach, 0.0), min(middle + reach, 1.0)}
  end

  defp points(share), do: round(share * 100)

  @doc """
  What could still hide behind a verdict, as a sentence, or nil without scores.
  """
  @spec hidden(atom(), {integer(), integer()} | nil) :: String.t() | nil
  def hidden(_verdict, nil), do: nil

  def hidden(:helps, {low, high}) when low > 0,
    do: "The real gain is likely between #{low} and #{high} points."

  def hidden(:hurts, {low, high}) when high < 0,
    do: "The real loss is likely between #{-high} and #{-low} points."

  def hidden(_verdict, {low, high}) when low < 0 and high > 0,
    do: "It could still cost up to #{-low} points or gain up to #{high}."

  def hidden(_verdict, {low, high}) when low >= 0,
    do: "It could still gain between #{low} and #{high} points."

  def hidden(_verdict, {low, high}),
    do: "It could still cost between #{-high} and #{-low} points."

  @doc "A verdict in words. There are six, and none says that a text is not needed."
  @spec verdict(atom()) :: String.t()
  def verdict(:helps), do: "Helps"
  def verdict(:hurts), do: "Hurts"
  def verdict(:no_difference_seen), do: "No difference seen"
  def verdict(:not_known_yet), do: "Not known yet"
  def verdict(:not_tested), do: "Not tested"
  def verdict(:not_followed), do: "Not followed"

  @doc """
  Two runs' steps beside each other: `{:both, left, right}` where both did the same,
  `{:apart, left, right}` where they did not, with nil where one did nothing. Steps are
  the same when kind and title are. It reads the order alone, never the clock.
  """
  @spec beside([map()], [map()]) :: [{:both | :apart, map() | nil, map() | nil}]
  def beside(left, right) do
    List.myers_difference(Enum.map(left, &key/1), Enum.map(right, &key/1))
    |> walk(left, right, [])
  end

  defp key(step), do: {step.kind, step.title}

  defp walk([], [], [], rows), do: Enum.reverse(rows)

  defp walk([{:eq, same} | rest], left, right, rows) do
    {l, left} = Enum.split(left, length(same))
    {r, right} = Enum.split(right, length(same))
    walk(rest, left, right, zip(:both, l, r, rows))
  end

  defp walk([{:del, gone}, {:ins, new} | rest], left, right, rows),
    do: apart(rest, left, right, length(gone), length(new), rows)

  defp walk([{:ins, new}, {:del, gone} | rest], left, right, rows),
    do: apart(rest, left, right, length(gone), length(new), rows)

  defp walk([{:del, gone} | rest], left, right, rows),
    do: apart(rest, left, right, length(gone), 0, rows)

  defp walk([{:ins, new} | rest], left, right, rows),
    do: apart(rest, left, right, 0, length(new), rows)

  defp apart(rest, left, right, gone, new, rows) do
    {l, left} = Enum.split(left, gone)
    {r, right} = Enum.split(right, new)
    walk(rest, left, right, zip(:apart, l, r, rows))
  end

  defp zip(_kind, [], [], rows), do: rows

  defp zip(kind, left, right, rows) do
    {l, left} = List.pop_at(left, 0)
    {r, right} = List.pop_at(right, 0)
    zip(kind, left, right, [{kind, l, r} | rows])
  end

  @doc "Whether both runs may be timed against each other: only on one machine."
  @spec timed?(map() | nil, map() | nil) :: boolean()
  def timed?(%{machine: machine}, %{machine: machine}), do: true
  def timed?(_left, _right), do: false

  @doc """
  Each point of a trend with `moved`: whether it left the point before it by more
  than chance. nil for the first point and after the set of tasks changed.
  """
  @spec moves([map()]) :: [map()]
  def moves(points) do
    [nil | points]
    |> Enum.zip(points)
    |> Enum.map(fn {before, point} -> Map.put(point, :moved, moved(before, point)) end)
  end

  defp moved(%{set: set} = before, %{set: set} = point) do
    case range(before.count, point.count) do
      {low, _high} when low > 0 -> :up
      {_low, high} when high < 0 -> :down
      _ -> :same
    end
  end

  defp moved(_before, _point), do: nil
end
