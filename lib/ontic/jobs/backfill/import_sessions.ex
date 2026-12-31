defmodule Ontic.Jobs.Backfill.ImportSessions do
  @moduledoc """
  Imports the sessions the owner picked on a project's Backfill tab
  into its archive, off the page (ontic.repo_backfill.import_job). One job
  per Import selected, on the backfill queue, and at most one per project
  waiting or running at a time.

  Before it starts it sweeps the project's archive dir for copies a crash
  left with no record (`Ontic.Archive.sweep_orphans/1`). Then, one session
  at a time, this host's first and each peer's in turn:

    * a peer's session streams into a staging file under Ontic's state
      (`Ontic.Fleet.SessionPull.fetch/4`), checked against the digest the
      peer sent; this host's is read where its harness keeps it, found
      again by the discovery matcher;
    * a file whose bytes any archive already holds is skipped, naming the
      project that holds it;
    * `Ontic.Archive.import/3` with `append: true` adds it to the
      project's archive in one ledger change of its own, so the files
      imported before a restart stay imported and a retried job skips
      them by their digest.

  A session the archive already holds part of is a grown one: when the
  job runs it reads the archive's parts of it again
  (`Ontic.Backfill.Tail.parts/2`), never the page's older state, and
  imports only the whole lines after them as a part of its own
  (`Ontic.Archive.session_name/6`). This host's file is checked against
  the archived bytes and cut here; a peer's comes cut
  (`Ontic.Fleet.SessionPull.fetch/4`). Only that part's digest is checked
  against the archives. A session whose earlier bytes changed, a Grok
  session mid-turn and one with nothing new are reported, never imported.

  Each session carries its harness (`"harness"` in the job's args, Claude
  for a job queued before BF3 named none). Imports of one project run one
  after another, and one waits while a backfill pass reads the archive
  (`Ontic.Backfill.active_run?/1`): what it brings is for the next pass. A
  pass that starts during an import leaves the rest to a new job. The job empties its staging dir before it starts, so a retry
  after a crash mid-pull starts clean; each pulled file goes once its
  session is done, and the dir goes when the job ends. It tells the page each
  step on the project's topic as `{:backfill_tab, {:import, project_id,
  report}}`, and never starts the backfill.
  """
  use Oban.Worker,
    queue: :backfill,
    max_attempts: 3

  import Ecto.Query, only: [from: 2]

  alias Ontic.{Archive, Backfill, Instances, Paths, Repo}
  alias Ontic.Backfill.{SessionDiscovery, Tail}
  alias Ontic.Fleet.SessionPull
  alias Ontic.Projects.Project

  @live_s 600
  @wait_s 5

  @doc """
  Enqueues the import of `sessions` (`%{host:, harness:, profile:,
  session_id:}`) for `project`. It waits behind an import or a backfill pass
  that runs.
  """
  @spec enqueue(Project.t(), [map()]) :: {:ok, Oban.Job.t()} | {:error, Ecto.Changeset.t()}
  def enqueue(%Project{} = project, sessions) do
    Oban.insert(
      new(%{
        "project_id" => project.id,
        "sessions" =>
          for(
            s <- sessions,
            do: %{
              "host" => s.host,
              "harness" => Atom.to_string(Map.get(s, :harness) || :claude),
              "profile" => s.profile,
              "session_id" => s.session_id
            }
          )
      })
    )
  end

  @doc "Whether an import for `project` is waiting or running."
  @spec active?(Project.t()) :: boolean()
  def active?(%Project{id: id}) do
    worker = Oban.Worker.to_string(__MODULE__)

    Repo.exists?(
      from j in Oban.Job,
        where:
          j.worker == ^worker and j.state in ~w(available scheduled executing retryable) and
            fragment("?->>'project_id' = ?", j.args, ^id)
    )
  end

  @doc """
  The project's last import: whether it still goes on, its `sessions`, how many are `done` and, once
  it ended, its `report`. A page that did not hear each step reads it here. Nil without one.
  """
  @spec last(Project.t()) :: map() | nil
  def last(%Project{id: id}) do
    worker = Oban.Worker.to_string(__MODULE__)

    job =
      Repo.one(
        from j in Oban.Job,
          where: j.worker == ^worker and fragment("?->>'project_id' = ?", j.args, ^id),
          order_by: [desc: j.inserted_at],
          limit: 1
      )

    if job do
      %{
        active?: job.state in ~w(available scheduled executing retryable),
        sessions: Enum.flat_map(job.args["sessions"], &session/1),
        done: job.meta["done"] || 0,
        report: job.meta["report"]
      }
    end
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"project_id" => id, "sessions" => sessions}} = job) do
    project = Repo.get!(Project, id)

    if Backfill.active_run?(project) or behind_another?(job),
      do: {:snooze, @wait_s},
      else: import_all(project, Enum.flat_map(sessions, &session/1), job)
  end

  # An import of the same project that started before this one. A job that
  # snoozed may start after a younger one, so the id only breaks a tie.
  defp behind_another?(%Oban.Job{id: id, attempted_at: at}) when is_nil(id) or is_nil(at),
    do: false

  defp behind_another?(%Oban.Job{id: job_id, attempted_at: at, args: %{"project_id" => id}}) do
    Repo.exists?(
      from j in Oban.Job,
        where: j.worker == ^Oban.Worker.to_string(__MODULE__) and j.state == "executing",
        where: j.attempted_at < ^at or (j.attempted_at == ^at and j.id < ^job_id),
        where: fragment("?->>'project_id' = ?", j.args, ^id)
    )
  end

  defp import_all(project, sessions, job) do
    staging = Path.join([Paths.state_dir(), "backfill-staging", "#{project.slug}-#{job.id}"])
    _ = Archive.sweep_orphans(slug: Project.folder(project))
    _ = File.rm_rf(staging)

    try do
      sessions
      |> Enum.sort_by(&{&1.host != Instances.name(), &1.host})
      |> each(project, staging, %{imported: [], skipped: [], failed: [], job: job.id})
      |> Map.put(:current, nil)
      |> Map.put(:done, true)
      |> tap(&keep(&1, %{"report" => Map.take(&1, [:imported, :skipped, :failed])}))
      |> then(&notify(project, &1))

      :ok
    after
      File.rm_rf(staging)
    end
  end

  defp each([], _project, _staging, report), do: report

  defp each([s | rest] = sessions, project, staging, report) do
    report = notify(project, Map.put(report, :current, s.session_id))
    done = length(report.imported) + length(report.skipped) + length(report.failed)
    keep(report, %{"done" => done})

    case one(project, s, staging) do
      :run_exists ->
        {:ok, _job} = enqueue(project, sessions)
        report

      {:held, owner} ->
        s = Map.put(s, :held, true)
        why = "#{owner} already holds this session."
        each(rest, project, staging, add(report, :skipped, s, why))

      {kind, why} ->
        each(rest, project, staging, add(report, kind, s, why))
    end
  end

  defp session(%{"host" => host, "profile" => profile, "session_id" => id} = args) do
    s = %{
      host: host,
      harness: Archive.harness(args["harness"] || "claude"),
      profile: profile,
      session_id: id
    }

    if Archive.valid_session?(s), do: [s], else: []
  end

  defp session(_other), do: []

  defp add(report, kind, s, why) do
    entry = s |> Map.take([:host, :harness, :profile, :session_id, :held]) |> Map.put(:why, why)
    Map.update!(report, kind, &(&1 ++ [entry]))
  end

  # The job's own row holds how far it came, for `last/1`.
  defp keep(%{job: nil}, _meta), do: :ok

  defp keep(%{job: id}, meta),
    do: Repo.update_all(from(j in Oban.Job, where: j.id == ^id), set: [meta: meta])

  defp one(project, s, staging) do
    if Backfill.active_run?(project) do
      :run_exists
    else
      case Tail.parts(project.id, {s.host, s.harness, s.profile, s.session_id}) do
        [] -> whole(project, s, staging)
        parts -> grown(project, s, parts, staging)
      end
    end
  end

  defp whole(project, s, staging) do
    case source(project, s, staging) do
      {:ok, path, sha} ->
        import(project, s, path, sha)

      {:staged, path, sha} ->
        try do
          import(project, s, path, sha)
        after
          File.rm(path)
        end

      {:error, why} ->
        {:failed, why}
    end
  end

  # Only the whole lines after what the archive holds, as a part named
  # after its offset.
  defp grown(project, s, parts, staging) do
    with {:ok, %{offset: offset, prefix_sha256: sha}} <- Tail.prefix(parts, s.harness),
         {:ok, path, tail_sha} <- tail_source(project, s, staging, offset, sha) do
      try do
        import(project, Map.put(s, :offset, offset), path, tail_sha)
      after
        File.rm(path)
      end
    else
      {:error, :nothing_new} -> {:skipped, "Already imported."}
      {:error, why} when why in [:changed, :mid_turn, :missing] -> {:failed, Tail.message(why)}
      {:error, why} -> {:failed, why}
    end
  end

  defp tail_source(project, s, staging, offset, sha) do
    dest = staged(staging, s, offset)

    result =
      if s.host == Instances.name(),
        do: local_tail(project, s, offset, sha, dest),
        else: SessionPull.fetch(project, s, dest, offset: offset, prefix_sha256: sha)

    case result do
      {:ok, %{sha256: tail_sha}} -> {:ok, dest, tail_sha}
      error -> error
    end
  end

  defp local_tail(project, s, offset, sha, dest) do
    params = %{repo_key: project.repo_key, workdir: project.workdir, domain: project.domain}

    with {:ok, %{path: path}} <- SessionDiscovery.locate(params, s),
         {:ok, %File.Stat{mtime: mtime}} <- File.lstat(path, time: :posix),
         :ok <- settled(mtime) do
      case Tail.stage(path, offset, sha, dest) do
        {:error, why} when why in [:changed, :nothing_new] -> {:error, why}
        {:error, _posix} -> {:error, "This machine no longer has that session."}
        staged -> staged
      end
    else
      {:error, :live} -> {:error, "It changed in the last 10 minutes. Import it once it settles."}
      _ -> {:error, "This machine no longer has that session."}
    end
  end

  defp staged(staging, s, offset) do
    name = Enum.join([s.host, s.harness, s.profile, s.session_id, "from#{offset}"], "__")
    Path.join(staging, name <> ".jsonl")
  end

  defp source(project, %{host: host} = s, staging) do
    if host == Instances.name(), do: local(project, s), else: pull(project, s, staging)
  end

  defp local(project, s) do
    params = %{repo_key: project.repo_key, workdir: project.workdir, domain: project.domain}

    with {:ok, %{path: path}} <- SessionDiscovery.locate(params, s),
         {:ok, %File.Stat{mtime: mtime}} <- File.lstat(path, time: :posix),
         :ok <- settled(mtime),
         {:ok, sha} <- Archive.sha256(path) do
      {:ok, path, sha}
    else
      {:error, :live} -> {:error, "It changed in the last 10 minutes. Import it once it settles."}
      _ -> {:error, "This machine no longer has that session."}
    end
  end

  defp settled(mtime),
    do: if(System.os_time(:second) - mtime < @live_s, do: {:error, :live}, else: :ok)

  defp pull(project, s, staging) do
    dest =
      Path.join(
        staging,
        Enum.join([s.host, s.harness, s.profile, s.session_id], "__") <> ".jsonl"
      )

    case SessionPull.fetch(project, s, dest) do
      {:ok, %{sha256: sha}} -> {:staged, dest, sha}
      {:error, why} -> {:error, why}
    end
  end

  defp import(project, s, path, sha) do
    case Archive.owners([sha]) do
      %{^sha => %{id: id}} when id == project.id ->
        {:skipped, "Already imported."}

      %{^sha => %{name: owner}} ->
        {:held, owner}

      _none ->
        result =
          Archive.import(project, [path],
            append: true,
            sessions: [s],
            actor: :owner
          )

        case result do
          {:ok, _archive} -> {:imported, nil}
          {:error, :run_exists} -> :run_exists
          {:error, error} -> {:failed, Archive.message(error)}
        end
    end
  end

  defp notify(project, report) do
    Phoenix.PubSub.broadcast(
      Ontic.PubSub,
      Backfill.topic(project),
      {:backfill_tab, {:import, project.id, report}}
    )

    report
  end
end
