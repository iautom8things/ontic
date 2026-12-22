defmodule Ontic.Jobs.SourceRefresh do
  @moduledoc """
  Keeps every project's approved sources current (ontic.backfill.refresh_scheduled):
  every 20 minutes it runs `Ontic.Sources.refresh/2` for each project with
  an approved source list, on the `sources_refresh` queue.

  It only adds sources rows and moves marks. It starts no backfill
  extraction and opens no pending item; Since and the PM's briefs show
  what came in. The bw read scope is the project's own domain, so a work
  project never reads a personal board, and Jira sources refresh for work
  projects using mcpd's work profile.

  One job waits at a time (unique on worker and queue while available,
  scheduled or retryable, whatever its backoff), and each run puts the
  next one on the queue before it starts its work, so the chain needs no
  cron and a run that raises, exits or dies with its node still leaves
  the next one waiting. When Slack refuses for its rate limit, the run
  moves that waiting job out to twice the wait, up to 8 times the
  cadence, and the wait goes back to the cadence after a run Slack lets
  through. A migration queues the first run for lists approved before
  this job existed, and `ensure/0`, which `Ontic.Sources.approve_list/2`
  and `Ontic.Sources.refresh/2` call, starts the chain again if it ever
  stops.
  """
  use Oban.Worker,
    queue: :sources_refresh,
    max_attempts: 1,
    unique: [
      period: :infinity,
      fields: [:worker, :queue],
      states: [:available, :scheduled, :retryable]
    ]

  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ontic.{Repo, Sources}
  alias Ontic.Projects.Project
  alias Ontic.Sources.List, as: SourceList

  @every 20 * 60
  @max_backoff 8
  @kinds ~w(slack jira bw artifacts)
  @actor {:system, :sources_refresh}

  @doc "Seconds between two runs when Slack is not slowing Ontic down."
  @spec every() :: pos_integer()
  def every, do: @every

  @doc "Puts a run on the queue unless one already waits."
  @spec ensure() :: {:ok, Oban.Job.t()} | {:error, term()}
  def ensure, do: Oban.insert(new(%{"backoff" => 1}, schedule_in: 60))

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    backoff = Map.get(args, "backoff", 1)
    {:ok, _job} = schedule(1)

    result =
      try do
        {:ok, run(DateTime.utc_now())}
      rescue
        e ->
          Logger.error(
            "Ontic.Jobs.SourceRefresh: " <> Exception.format(:error, e, __STACKTRACE__)
          )

          {:error, Exception.message(e)}
      end

    if match?({:ok, %{rate_limited: true}}, result),
      do: {:ok, _job} = schedule(min(backoff * 2, @max_backoff))

    case result do
      {:ok, summary} -> {:ok, Map.delete(summary, :rate_limited)}
      error -> error
    end
  end

  # A waiting run with another backoff takes this one's wait.
  defp schedule(backoff) do
    Oban.insert(
      new(%{"backoff" => backoff},
        schedule_in: @every * backoff,
        replace: [scheduled: [:args, :scheduled_at]]
      )
    )
  end

  @doc """
  Refreshes the approved sources of every project at `now`, each in its
  own domain's bw scope. Returns how many sources rows it added, the
  sources it refused and those that failed by project slug, and whether
  Slack refused for its rate limit, after which the remaining projects'
  Slack sources wait for the next run.
  """
  @spec run(DateTime.t()) :: %{
          added: non_neg_integer(),
          refused: map(),
          failed: map(),
          rate_limited: boolean()
        }
  def run(now) do
    acc = %{added: 0, refused: %{}, failed: %{}, rate_limited: false}

    Enum.reduce(projects(), acc, fn project, acc ->
      kinds = if acc.rate_limited, do: @kinds -- ["slack"], else: @kinds

      profile = if project.domain == :work, do: :work_system, else: nil

      opts = [
        actor: @actor,
        kinds: kinds,
        scope: {:agent, project.domain},
        profile: profile,
        now: now
      ]

      case Sources.refresh(project, opts) do
        {:ok, report} ->
          %{
            acc
            | added: acc.added + length(report.added),
              refused: put_refused(acc.refused, project, report.refused),
              failed: put_failed(acc.failed, project, report.failed),
              rate_limited: acc.rate_limited or report.rate_limited
          }

        {:error, why} ->
          %{acc | failed: Map.put(acc.failed, project.slug, [why])}
      end
    end)
  end

  defp projects do
    Repo.all(
      from p in Project,
        join: l in SourceList,
        on: l.project_id == p.id and l.status == :approved,
        distinct: true,
        order_by: [asc: p.inserted_at]
    )
  end

  defp put_refused(refused, _project, []), do: refused
  defp put_refused(refused, project, names), do: Map.put(refused, project.slug, names)

  defp put_failed(failed, _project, []), do: failed

  defp put_failed(failed, project, reasons),
    do: Map.put(failed, project.slug, Enum.map(reasons, &"#{&1.source}: #{&1.reason}"))
end
