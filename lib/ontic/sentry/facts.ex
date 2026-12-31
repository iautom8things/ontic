defmodule Ontic.Sentry.Facts do
  @moduledoc """
  What Ontic knows around the incidents of a watched Sentry project (ontic.sentry.facts): its pull
  requests, the tickets of its incidents and the workers on them. It is looked up once for the
  whole link, so fifteen incidents cost as much as one, and `match/2` finds what belongs to each
  in memory.

  A lookup that fails is named in `missing`. It never reads as a list with nothing in it.

  The title and the branch of a pull request come from whoever opened it. Only the short ids of
  this Sentry project that stand in them are kept.
  """
  import Ecto.Query

  alias Ontic.{Bw, PrWatcher, Repo, Sentry}
  alias Ontic.Fleet.Remote
  alias Ontic.PrWatcher.{GitHub, Token}
  alias Ontic.Projects.Project
  alias Ontic.Jobs.SentryNames
  alias Ontic.Sentry.{Incident, Known, Link}
  alias Ontic.Sessions.Session
  alias Ontic.Workers.Worker

  @actor {:system, :sentry}
  @marker "ontic-sentry-issue:"
  @fresh 5 * 60
  @wait to_timeout(second: 20)
  @live ~w(starting running idle waiting queued)

  @typedoc "As it is saved on the link, with text keys."
  @type t :: %{String.t() => term()}
  @type match :: %{
          pulls: [map()],
          tickets: [map()],
          workers: [map()]
        }

  @doc """
  The facts of `link`, looked up again when they are older than five minutes. It asks GitHub and the
  board, so it runs outside of a transaction, and takes 20 seconds at most.
  """
  @spec get(Link.t(), DateTime.t()) :: t()
  def get(link, now \\ DateTime.utc_now()) do
    if link.facts_at && DateTime.diff(now, link.facts_at) < @fresh do
      link.facts
    else
      facts = gather(link)

      Sentry.write(link.id, link.home_gen, fn link ->
        Repo.update!(Ecto.Changeset.change(link, facts: facts, facts_at: now))
      end)

      facts
    end
  end

  defp gather(link) do
    project = Repo.get!(Project, link.project_id)

    asked = [
      {"pulls", "GitHub did not answer.", fn -> pulls(link, project) end},
      {"tickets", "The board did not answer.", fn -> tickets(link) end},
      {"workers", "The workers could not be read.", fn -> {:ok, workers(link)} end},
      {"release", nil, fn -> {:ok, release(link)} end}
    ]

    tasks = for {_key, _why, read} <- asked, do: Task.async(fn -> safely(read) end)

    answers =
      for {task, answer} <- Task.yield_many(tasks, @wait) do
        case answer || Task.shutdown(task, :brutal_kill) do
          {:ok, answer} -> answer
          _late -> :error
        end
      end

    Enum.zip_reduce(asked, answers, %{"missing" => []}, fn
      {key, _why, _read}, {:ok, rows}, facts ->
        Map.put(facts, key, rows)

      # A release nobody can place is left out, as every name is.
      {"release", _why, _read}, _failed, facts ->
        Map.put(facts, "release", nil)

      {key, _why, _read}, {:error, why}, facts when is_binary(why) ->
        facts |> Map.put(key, []) |> Map.update!("missing", &(&1 ++ [why]))

      {key, why, _read}, _failed, facts ->
        facts |> Map.put(key, []) |> Map.update!("missing", &(&1 ++ [why]))
    end)
  end

  # One lookup that breaks leaves the others whole.
  defp safely(read) do
    read.()
  rescue
    _error -> :error
  catch
    :exit, _reason -> :error
  end

  defp pulls(_link, %{repo_key: nil}), do: {:error, "The project has no repository."}

  defp pulls(link, %{repo_key: slug, domain: domain}) do
    with {:account, account} when is_binary(account) <- {:account, PrWatcher.account(domain)},
         {:ok, token} <- Token.fetch(account),
         {:ok, pulls} <- GitHub.pulls(slug, token) do
      names = names(link)

      {:ok,
       for pull <- pulls do
         %{
           "number" => pull.number,
           "state" => to_string(pull.state),
           "names" => named("#{pull.title}\n#{pull.branch}", names),
           "files" => pull.files,
           "merge" => pull.merge,
           "merged_at" => pull.merged_at
         }
       end}
    else
      {:account, nil} -> {:error, "No GitHub account is set for #{domain} repositories."}
      {:error, _why} -> :error
    end
  end

  # Sentry begins every short id of a project alike, mostly with the project's slug.
  defp names(link) do
    known =
      Repo.all(
        from i in Incident,
          where: i.link_id == ^link.id,
          order_by: [desc: i.n],
          limit: 1,
          select: i.short_id
      )

    begins =
      for id <- ["#{link.sentry_project_slug}-0" | known],
          do: id |> String.upcase() |> String.replace(~r/-[^-]*\z/, "") |> Regex.escape()

    ~r/(?<![A-Za-z0-9_-])(?:#{begins |> Enum.uniq() |> Enum.join("|")})-[0-9A-Z]{1,13}(?![A-Za-z0-9])/i
  end

  defp named(text, names),
    do: names |> Regex.scan(text) |> Enum.map(fn [id] -> String.upcase(id) end) |> Enum.uniq()

  @doc "The line in a ticket's description that names the Sentry issue it is for."
  @spec marker(Link.t(), String.t()) :: String.t()
  def marker(link, issue_id), do: "#{@marker} #{link.tenant}/#{issue_id}"

  # bw finds a part of a line, so each line is compared whole.
  defp tickets(link) do
    begins = marker(link, "")

    with {:ok, tickets} <-
           Bw.list(@actor, link.board, %{grep: @marker, all: true, links: false}) do
      {:ok,
       for ticket <- tickets,
           issues = issues(ticket["description"], begins),
           issues != [] do
         %{"id" => ticket["id"], "status" => ticket["status"], "issues" => issues}
       end}
    else
      {:error, _why} -> :error
    end
  end

  defp issues(text, begins) do
    for line <- String.split(text || "", "\n"),
        line = String.trim(line),
        String.starts_with?(line, begins),
        id = String.replace_prefix(line, begins, ""),
        id =~ ~r/\A\d{1,20}\z/,
        do: id
  end

  @doc "The newest release of a `place.state` that ran. An event of it shows that it did."
  @spec ran(map()) :: map() | nil
  def ran(place) do
    for(%{"last_event" => "" <> _} = one <- place["releases"] || [], do: one)
    |> Enum.max_by(&(&1["created_at"] || ""), fn -> nil end)
  end

  defp release(link) do
    with %{"version" => version, "created_at" => at} <- ran(link.place),
         "" <> _ = root <- SentryNames.root(link.id),
         "" <> _ = name <- Known.release(root, version) do
      %{"version" => name, "created_at" => at}
    else
      _none -> nil
    end
  end

  @doc "The live workers of the link's project here, and those of its board on linked machines."
  @spec workers(Link.t()) :: [map()]
  def workers(link) do
    here =
      Repo.all(
        from w in Worker,
          left_join: s in Session,
          on: s.id == w.session_id,
          where: w.project_id == ^link.project_id,
          where:
            w.status in [:queued, :starting] or (w.status == :started and s.status != :ended),
          select: %{ref: w.ticket_ref, ticket: w.ticket_id, pull: w.pr_number}
      )

    key = Bw.Identity.peer_key(link.board)

    there =
      for worker <- Remote.workers(),
          key != nil and worker.board_key == key,
          not worker.down and worker.state in @live do
        %{ref: worker.ref, ticket: worker.ticket_id, pull: worker.pr_number}
        |> Map.put(:machine, worker.instance)
      end

    for worker <- here ++ there do
      %{
        "ref" => worker.ref,
        "ticket" => worker.ticket || worker.ref,
        "pull" => worker.pull,
        "machine" => worker[:machine]
      }
    end
  end

  @doc """
  What of `facts` belongs to `incident`: its tickets, the live workers on them, and the pull
  requests that name its short id, that such a worker opened or that touch its file, each with
  `why` it is there.
  """
  @spec match(t(), Incident.t()) :: match()
  def match(facts, incident) do
    tickets =
      for ticket <- facts["tickets"] || [],
          incident.sentry_issue_id in ticket["issues"] or ticket["id"] == incident.ticket_id,
          do: ticket

    ids = for ticket <- tickets, do: ticket["id"]

    workers =
      for worker <- facts["workers"] || [],
          worker["ticket"] in ids or worker["ref"] == incident.worker_ref,
          do: worker

    theirs = for %{"pull" => number} when number != nil <- workers, do: number

    pulls =
      for pull <- facts["pulls"] || [], why = why(pull, incident, theirs) do
        Map.put(pull, "why", why)
      end

    %{pulls: pulls, tickets: tickets, workers: workers}
  end

  defp why(pull, incident, theirs) do
    cond do
      String.upcase(incident.short_id) in pull["names"] -> "names"
      pull["number"] in theirs -> "worker"
      incident.file != nil and incident.file in pull["files"] -> "file"
      true -> nil
    end
  end
end
