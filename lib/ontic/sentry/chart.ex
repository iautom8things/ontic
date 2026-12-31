defmodule Ontic.Sentry.Chart do
  @moduledoc """
  What the Sentry tab of a project draws, as a map that goes over a link too (ontic.sentry.chart):
  its watches, the releases and one lane for each issue, with who had it when. It asks nobody.

  A lane has no title. The page reads those each time it opens (`Ontic.Sentry.Titles`).
  """
  import Ecto.Query

  alias Ontic.Bw.Boards
  alias Ontic.Projects.Project
  alias Ontic.{Repo, Sentry}
  alias Ontic.Sentry.{Incident, Link, Question}

  @days 7
  @most 100
  @watching [:seeding, :shadow, :active, :paused]
  @open [:new, :asked, :being_fixed, :fix_deployed, :watching]
  @order %{"you" => 0, "pm" => 1, "fix" => 2, "quiet" => 3, "closed" => 4}

  @doc "The days the longest view shows."
  @spec days() :: pos_integer()
  def days, do: @days

  @doc "The chart of `project` as of `now`."
  @spec read(Project.t(), DateTime.t()) :: map()
  def read(%Project{id: id}, now \\ DateTime.utc_now()) do
    links =
      Repo.all(
        from l in Link,
          where: l.project_id == ^id and l.status in ^@watching,
          order_by: [l.sentry_project_slug, l.environment],
          preload: :source
      )

    rows = rows(links, now)
    boards = Map.new(Boards.entries(), &{&1.path, &1.slug})
    questions = questions(rows, links)

    {shown, left} =
      rows
      |> Enum.map(&lane(&1, links, boards, questions[&1.ask_id]))
      |> Enum.sort_by(&order/1)
      |> Enum.split(@most)

    %{
      "at" => iso(now),
      "watches" => Enum.map(links, &watch(&1, now)),
      "releases" => links |> Enum.flat_map(&releases(&1, now)) |> Enum.sort_by(& &1["at"]),
      "lanes" => shown,
      "more" => length(left)
    }
  end

  @doc "How many issues of the project wait for the owner, for the tab."
  @spec needs(Project.t()) :: non_neg_integer()
  def needs(%Project{id: id}) do
    Repo.aggregate(
      from(i in Incident,
        join: l in assoc(i, :link),
        where: l.project_id == ^id and l.status == :active,
        where: i.state == :asked and i.asked_count >= 3
      ),
      :count
    )
  end

  # Everything open, and what moved in the days of the longest view.
  defp rows(links, now) do
    ids = Enum.map(links, & &1.id)
    from = DateTime.add(now, -@days, :day)

    Repo.all(
      from i in Incident,
        where: i.link_id in ^ids,
        where: i.state in ^@open or i.last_seen >= ^from or i.closed_at >= ^from
    )
  end

  # Those that still take an answer. One of a watch that only looks was never asked.
  defp questions(rows, links) do
    asks = for %{status: :active, id: id} <- links, do: id
    ids = for %{state: :asked, ask_id: "" <> _ = ask} = row <- rows, row.link_id in asks, do: ask

    Map.new(
      Repo.all(
        from q in Question,
          where: q.id in ^Enum.uniq(ids) and is_nil(q.consumed_at) and is_nil(q.void_at)
      ),
      &{&1.id, &1}
    )
  end

  defp watch(link, now) do
    %{
      "id" => link.id,
      "name" => link.sentry_project_slug,
      "environment" => link.environment,
      "status" => to_string(link.status),
      "machine" => link.source.machine,
      "read_at" => iso(link.last_state_at),
      "gap_since" => iso(link.gap_since),
      "since" => iso(link.inserted_at),
      "tally" => if(link.status == :shadow, do: Sentry.tally(link, now)),
      "ready" => Sentry.can_activate(link, now) == :ok,
      "min_events" => Sentry.settings(link).min_events,
      "min_users" => Sentry.settings(link).min_users
    }
  end

  # The first event that was seen of a release is when it ran for sure (`Ontic.Sentry.Observe`).
  defp releases(link, now) do
    from = now |> DateTime.add(-@days, :day) |> iso()

    for %{"version" => version} = release <- List.wrap(link.place["releases"]),
        at = release["first_event"],
        at >= from,
        do: %{"version" => short(version), "at" => at}
  end

  # Sentry's own names begin with the project, which stands above the chart.
  defp short(version), do: version |> String.split("@") |> List.last()

  # A board goes by its slug, since no path crosses a link.
  defp lane(row, links, boards, question) do
    link = Enum.find(links, &(&1.id == row.link_id))
    shadow? = link.status == :shadow

    %{
      "id" => row.id,
      "watch" => link.id,
      "issue" => row.sentry_issue_id,
      "short_id" => row.short_id,
      "type" => row.exception_type,
      "file" => row.file,
      "level" => row.level,
      "group" => group(row, link),
      "state" => to_string(row.state),
      "shadow" => shadow?,
      "back" => row.episode > 1,
      "count" => row.count,
      "users" => row.users,
      "first_seen" => iso(row.first_seen),
      "last_seen" => iso(row.last_seen),
      "spans" => spans(row, shadow?),
      "live_at" => iso(row.deployed_at),
      "until" => iso(row.watch_until || row.grace_until),
      "due_at" => iso(row.due_at),
      "question" => question && question.code,
      "nobody" => question && question.about["nobody"],
      "snoozed_until" => iso(row.snoozed_until),
      "closed_at" => iso(row.closed_at),
      "closed_reason" => row.closed_reason && to_string(row.closed_reason),
      "worker" => row.worker_ref,
      "pr" => row.pr_number,
      "repo" => row.pr_repo,
      "merged" => row.merged_at != nil,
      "ticket" => row.ticket_id,
      "board" => boards[row.ticket_board],
      "ticket_error" => row.ticket_error,
      "url" => row.url,
      "log" => Enum.map(row.log, &Map.take(&1, ~w(at actor from to)))
    }
  end

  defp group(%{state: :asked, asked_count: n}, %{status: :active}) when n >= 3, do: "you"
  defp group(%{state: state}, _link) when state in [:new, :asked], do: "pm"
  defp group(%{state: :being_fixed}, _link), do: "fix"
  defp group(%{state: state}, _link) when state in [:fix_deployed, :watching], do: "quiet"
  defp group(_closed_or_noise, _link), do: "closed"

  # Who had it from when on, up to its last event. The third line of a question is the ticket that
  # stands in for the answer, and from there on it waits for the owner. A watch that only looks
  # keeps nobody waiting.
  defp spans(row, shadow?) do
    {spans, _asked} =
      Enum.flat_map_reduce(row.log, 0, fn line, asked ->
        asked = if line["to"] == "asked", do: asked + 1, else: 0

        case had(line["to"], if(shadow?, do: 0, else: asked)) do
          nil -> {[], asked}
          who -> {[%{"at" => line["at"], "who" => who}], asked}
        end
      end)

    spans = Enum.dedup_by(spans, & &1["who"])

    # It began before Ontic had a row for it.
    case {spans, iso(row.first_seen)} do
      {[%{"at" => at} = first | rest], began}
      when began != nil and began < at and row.episode == 1 ->
        [%{first | "at" => began} | rest]

      _later ->
        spans
    end
  end

  defp had("asked", asked) when asked >= 3, do: "you"
  defp had(state, _asked) when state in ["new", "asked"], do: "pm"
  defp had("being_fixed", _asked), do: "fix"
  defp had("fix_deployed", _asked), do: "quiet"
  defp had("closed", _asked), do: "closed"
  defp had("known_noise", _asked), do: "closed"
  defp had(_same, _asked), do: nil

  defp order(lane), do: {@order[lane["group"]], reversed(lane["last_seen"] || "")}

  # The newest first, for text that sorts as its time does.
  defp reversed(text), do: for(<<byte <- text>>, do: 255 - byte)

  defp iso(nil), do: nil
  defp iso(at), do: at |> DateTime.truncate(:second) |> DateTime.to_iso8601()
end
