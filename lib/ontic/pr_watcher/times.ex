defmodule Ontic.PrWatcher.Times do
  @moduledoc """
  Since when a pull request is in the state that its row names (ontic.web.shell.req.pr_state_age).

  `details["times"]` of a watch has a time under the code of each state that has one. GitHub says
  when a pull request merged, closed or became a draft, when its checks ran and when a review was
  sent (`from_github/3`). Of the others, such as blocked, it gives no time, so `keep/3` puts in when
  Ontic first saw the state shown. A time that nobody knows is nil or missing, never a guess.
  """
  alias Ontic.PrWatcher.{Shown, Watch}

  @from_github ~w(merged closed draft running checks_failed passing changes_requested)
  @seen ~w(conflict unresolved ready behind blocked review_required)

  @type t :: %{String.t() => String.t() | nil}

  @doc """
  The times in `pr`, a pullRequest node. `checks` has the `state`, `main` for those that count,
  `began` and `ended` of each check of its commit, or is nil when GitHub sent only a part of them.
  `asked_at` is when the last review that asks for changes was sent.
  """
  @spec from_github(map(), [map()] | nil, String.t() | nil) :: t()
  def from_github(pr, checks, asked_at) do
    main = Enum.filter(checks || [], & &1.main)
    failed = for %{state: :failure} = check <- main, do: check.ended
    passed = for %{state: :success} = check <- main, do: check.ended

    for {code, at} <- [
          {"merged", pr["mergedAt"]},
          {"closed", pr["closedAt"]},
          {"draft", if(pr["isDraft"] == true, do: draft(pr))},
          {"changes_requested", asked_at},
          {"running", checks |> List.wrap() |> Enum.map(& &1.began) |> known() |> least()},
          {"checks_failed", least(whole(failed))},
          {"passing", if(length(passed) == length(main), do: greatest(whole(passed)))}
        ],
        time?(at),
        into: %{},
        do: {code, at}
  end

  # It was opened as one, unless it became one later.
  defp draft(%{"timelineItems" => %{"nodes" => nodes}} = pr) do
    case nodes do
      [] -> pr["createdAt"]
      [%{"__typename" => "ConvertToDraftEvent", "createdAt" => at}] -> at
      _unknown -> nil
    end
  end

  defp draft(_not_asked), do: nil

  # Which one was first or last is unknown while one of them has no time.
  defp whole(times), do: if(Enum.all?(times, &time?/1), do: times, else: [])
  defp known(times), do: Enum.filter(times, &time?/1)
  # GitHub writes each in UTC and to the second, so they sort as text.
  defp least(times), do: Enum.min(times, fn -> nil end)
  defp greatest(times), do: Enum.max(times, fn -> nil end)

  @doc """
  The details of `snap` with the time at which the state it shows was first seen. `watch` is the
  row before: while the state stays, so does its time.
  """
  @spec keep(map(), Watch.t(), DateTime.t()) :: map()
  def keep(%{state: :open, details: %{} = details} = snap, watch, now) do
    before = Map.take((watch.details || %{})["times"] || %{}, @seen)
    times = Map.merge(details["times"] || %{}, seen(snap, watch, before, now))
    Map.put(details, "times", times)
  end

  def keep(snap, _watch, _now), do: Map.get(snap, :details, %{})

  defp seen(snap, watch, before, now) do
    code = snap |> facts() |> Shown.code() |> to_string()
    # After each push GitHub works out anew whether the pull request can merge. Until it knows,
    # what stood before has not ended.
    kept = if snap.mergeable == :unknown, do: before, else: Map.take(before, [code])

    if code in @seen and not is_map_key(kept, code) do
      Map.put(kept, code, if(began_unseen?(watch, code), do: nil, else: DateTime.to_iso8601(now)))
    else
      kept
    end
  end

  # An Ontic from before these times saw the state already, and did not write down when.
  defp began_unseen?(%{last_succeeded_at: nil}, _code), do: false

  defp began_unseen?(watch, code) do
    not is_map_key(watch.details || %{}, "times") and to_string(Shown.code(watch)) == code
  end

  defp facts(snap) do
    %{
      mergeable: snap.mergeable,
      checks_state: snap.checks,
      review_state: snap.review,
      details: snap.details
    }
  end

  @doc "What of `times` can go to or come from a linked machine: known codes and nothing but times."
  @spec safe(term()) :: t()
  def safe(%{} = times) do
    for {code, at} <- times,
        code in @from_github or code in @seen,
        at == nil or time?(at),
        into: %{},
        do: {code, at}
  end

  def safe(_none), do: %{}

  @doc "The time under `code` in `details`: `{:ok, nil}` when the state began before Ontic looked."
  @spec fetch(map(), atom()) :: {:ok, DateTime.t() | nil} | :error
  def fetch(details, code) do
    with %{} = times <- details["times"], {:ok, at} <- Map.fetch(times, to_string(code)) do
      {:ok, if(time?(at), do: elem(DateTime.from_iso8601(at), 1))}
    else
      _none -> :error
    end
  end

  @doc "Whether Ontic itself saw `code` begin, since GitHub has no time for it."
  @spec seen?(atom()) :: boolean()
  def seen?(code), do: to_string(code) in @seen

  defp time?(at), do: is_binary(at) and match?({:ok, _at, _offset}, DateTime.from_iso8601(at))
end
