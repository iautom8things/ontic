defmodule Ontic.Events.Sentry do
  @moduledoc """
  New and returned issues of Sentry (ontic.events.sentry), read through mcpd.

  A read asks twice. Sentry's newest issues come first, page by page, down to two minutes before
  the newest one of the last read. Then come all issues that are regressed now. Sentry gives no
  time for a regression, so the cursor holds which ones were, and one that joins them is an event.

  It names no time window, so Sentry's own holds: an issue it has not seen for longer than that
  is in neither list.

  Every time here is Sentry's own, so a clock that is off changes nothing. An issue has no
  author, and its title can hold what a visitor typed, so all of it counts as from outside.
  """
  @behaviour Ontic.Events.Provider

  alias Ontic.Events.Mcpd

  @service "sentry"
  @page 100
  @overlap_seconds 120

  # Sentry counts as work, as Jira does (ontic.domains.req.jira_work_only).
  @impl true
  def accounts(:work), do: Mcpd.accounts(@service)
  def accounts(:personal), do: []

  @impl true
  def here?, do: Mcpd.here?(@service)

  @impl true
  def missing, do: Mcpd.missing(@service)

  @impl true
  def fields, do: ~w(kinds resources subjects text_any)

  @impl true
  def kinds, do: ~w(issue.created issue.regressed)

  @impl true
  def kind_words("issue.created"), do: "new issue"
  def kind_words("issue.regressed"), do: "issue came back"
  def kind_words(_kind), do: nil

  @impl true
  def left_out,
    do: "Only projects with recent issues are listed. Type any other name under Others."

  # mcpd has no list of projects, so these are the ones of the newest issues.
  @impl true
  def resources(account) do
    case newest(account, nil) do
      {:ok, %{"items" => issues}} ->
        {:ok,
         issues |> Enum.map(&project/1) |> Enum.reject(&is_nil/1) |> Enum.uniq() |> Enum.sort()}

      {:wait, _seconds, words} ->
        {:error, words}

      {:error, words} ->
        {:error, words}
    end
  end

  @impl true
  def read(account, _wanted, %{"step" => "regressed"} = cursor), do: regressed(account, cursor)
  def read(account, _wanted, cursor), do: created(account, cursor)

  ## New issues

  # The cursor names the issues of the last two minutes, because Ontic forgets an event after a
  # week and the newest issue can be older. The first read only fills it in.
  defp created(account, %{"seen" => seen} = cursor), do: created(account, cursor, seen)
  defp created(account, cursor), do: created(account, cursor, nil)

  defp created(account, cursor, seen) do
    with {:ok, %{"items" => issues} = page} <- newest(account, cursor["next"]) do
      issues = for issue <- issues, at = time(issue["firstSeen"]), do: {issue, at}
      since = time(cursor["since"])
      newest = latest([time(cursor["newest"]), since | Enum.map(issues, &elem(&1, 1))])
      down_to = overlap(if seen, do: since, else: newest)

      new = for {_issue, at} = new <- issues, from?(at, down_to), do: new
      kept = for {issue, at} <- new, from?(at, overlap(newest)), do: issue["id"]
      kept = (cursor["kept"] || []) ++ kept

      events =
        for {issue, at} <- new,
            seen != nil and issue["id"] not in seen,
            do: event(issue, "issue.created", at, "created")

      cursor =
        if page["next_cursor"] && length(new) == length(issues),
          do:
            Map.merge(cursor, %{
              "next" => page["next_cursor"],
              "newest" => text(newest),
              "kept" => kept
            }),
          else: %{
            "step" => "regressed",
            "since" => text(newest),
            "seen" => Enum.uniq(kept),
            "regressed" => cursor["regressed"],
            "found" => []
          }

      {:ok, %{events: events, cursor: cursor, more?: true}}
    end
  end

  defp overlap(nil), do: nil
  defp overlap(at), do: DateTime.add(at, -@overlap_seconds)

  defp from?(_at, nil), do: true
  defp from?(at, down_to), do: not DateTime.before?(at, down_to)

  # An empty query asks for all issues. Without one Sentry leaves out those that are resolved.
  defp newest(account, next), do: issues(account, %{"query" => "", "sort" => "new"}, next)

  ## Issues that came back

  # Without a list from before, as at the first read, the list is all this read is for.
  defp regressed(account, %{"regressed" => before, "found" => found} = cursor) do
    with {:ok, %{"items" => issues} = page} <-
           issues(account, %{"query" => "is:regressed", "sort" => "date"}, cursor["next"]) do
      joined =
        for %{"id" => id} = issue <- issues,
            before != nil and id not in before and id not in found,
            at = time(issue["lastSeen"]),
            do: event(issue, "issue.regressed", at, "regressed:#{issue["lastSeen"]}")

      found = Enum.uniq(found ++ for(%{"id" => id} <- issues, do: id))

      cursor =
        if next = page["next_cursor"],
          do: Map.merge(cursor, %{"found" => found, "next" => next}),
          else: cursor |> Map.take(~w(since seen)) |> Map.put("regressed", found)

      {:ok, %{events: joined, cursor: cursor, more?: Map.has_key?(cursor, "step")}}
    end
  end

  defp issues(account, params, next) do
    params = Map.put(params, "limit", @page)
    params = if next, do: Map.put(params, "cursor", next), else: params
    Mcpd.read(@service, account, "issues_list", params)
  end

  defp event(issue, kind, at, change) do
    %{
      key: "issue:#{issue["id"]}:#{change}",
      at: at,
      kind: kind,
      resource: project(issue),
      subject: issue["shortId"],
      text: issue["title"],
      url: issue["permalink"]
    }
  end

  defp project(issue), do: get_in(issue, ["project", "slug"])

  defp latest(times), do: times |> Enum.reject(&is_nil/1) |> Enum.max(DateTime, fn -> nil end)

  defp time(nil), do: nil

  defp time(text) do
    case DateTime.from_iso8601(text) do
      {:ok, at, _offset} -> %{at | microsecond: {elem(at.microsecond, 0), 6}}
      _no_time -> nil
    end
  end

  defp text(nil), do: nil
  defp text(at), do: DateTime.to_iso8601(at)
end
