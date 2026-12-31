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

  While a linked machine watches a whole project, each read ends with its states
  (`Ontic.Events.Sentry.Places`). Without one nothing more is asked.
  """
  @behaviour Ontic.Events.Provider

  import Ontic.Events.Sentry.Places, only: [latest: 1, overlap: 1, text: 1, time: 1]

  alias Ontic.Events.Mcpd
  alias Ontic.Events.Sentry.Places

  @service "sentry"
  @page 100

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

      {kind, words} when kind in [:error, :sign_in] ->
        {:error, words}
    end
  end

  @impl true
  def state_kinds, do: Places.kinds()

  @impl true
  def principal(account), do: Places.principal(account)

  @impl true
  def restart(cursor) do
    events = Map.take(cursor, ~w(since seen regressed))

    if states = cursor["states"],
      do: Map.put(events, "states", Places.restart(states)),
      else: events
  end

  @impl true
  def check(account, filter, _by) do
    if Enum.any?(filter["kinds"] || [], &(&1 in state_kinds())),
      do: Places.check(account, filter),
      else: {:ok, filter}
  end

  # The states have a cursor of their own beside that of the events.
  @impl true
  def read(account, wanted, cursor) do
    {states, cursor} = Map.pop(cursor, "states")

    cond do
      not Places.wanted?(wanted) and cursor["step"] == "states" ->
        {:ok, %{events: [], cursor: Map.delete(cursor, "step"), more?: false}}

      not Places.wanted?(wanted) ->
        events(account, cursor)

      cursor["step"] == "states" ->
        with {:ok, page} <- Places.read(account, wanted, states) do
          cursor = if page.more?, do: cursor, else: Map.delete(cursor, "step")
          {:ok, Map.merge(page, %{events: [], cursor: Map.put(cursor, "states", page.cursor)})}
        end

      true ->
        with {:ok, page} <- events(account, cursor) do
          cursor = if page.more?, do: page.cursor, else: Map.put(page.cursor, "step", "states")
          cursor = Map.put(cursor, "states", states)
          {:ok, Map.merge(page, %{cursor: cursor, more?: true, trouble: states["trouble"]})}
        end
    end
  end

  defp events(account, %{"step" => "regressed"} = cursor), do: regressed(account, cursor)
  defp events(account, cursor), do: created(account, cursor)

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

      # Sentry cuts the first time of an old issue to the last 90 days, and sorts by that one.
      events =
        for {issue, at} <- new,
            seen != nil and issue["id"] not in seen,
            from?(time(issue["lifetime"]["firstSeen"]) || at, down_to),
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
end
