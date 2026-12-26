defmodule Ontic.Backfill do
  @moduledoc """
  The backfill: turns triage-chief's frozen archive and the owner's approved
  sources into facts through a staged merge, once per project
  (ontic.backfill).

  `start/1` starts the run once the project has 10 saved eval questions
  and an approved source list (ontic.backfill.start_requires_questions_and_sources);
  E2 calls it from both Save and Approve, and whichever comes second starts
  the run. A project with no handover (a repo backfill) needs no
  questions: it starts on the owner's Start backfill once it holds imported
  Claude sessions or an approved source list
  (ontic.repo_backfill.start_without_questions). Until then it refuses and names each missing step. Those steps
  are advice: the owner's own tap on Start passes `now: true` and starts
  the run without them. Once a run exists it starts no second one. It returns at once: it inserts the
  run as starting and enqueues one `Ontic.Jobs.Backfill.Start` job in the
  same change (ontic.backfill.start_runs_as_job). That job (`begin/1`),
  off the page and across restarts:

    1. chunks the archive one file at a time, in name order, by a token
       budget over what the extractor reads (`Ontic.Backfill.Chunker`),
       read from that file by `Ontic.Backfill.Reader`, so no chunk crosses
       two sessions, and adds one chunk per approved source;
    2. reads `agent-usage --headroom` for the extractor's profile for the
       project (`extractor_runtime/1`, the work profile for work)
       (`Ontic.Backfill.Headroom`): with no headroom, every job waits for
       the reported reset and the run raises one pending item;
    3. enqueues one job per chunk on the backfill queue (concurrency 4):
       `Ontic.Jobs.Backfill.ArchiveChunk` at priority 2 and `SlackChannel`,
       `JiraFilter`, `BwBoard` and `Artifacts` at priority 1, so a small
       backfill of a few sources never waits an hour behind another
       project's long archive, and moves the run to running or waiting.
       An archive file that holds no record gets one done marker chunk
       (`record_count` 0, never enqueued), so it counts as read and no
       count shows it.

  A read that fails leaves the run start_failed with the reason, and
  `start/1` called again (Retry on the Backfill row) enqueues the start
  job again.

  A project keeps one run (`backfill_runs_one_per_project`), but on a
  project with no handover a done run can read again
  (ontic.repo_backfill.incremental): sessions and sources added after it
  finished wait as `pending_inputs/2`, and `continue/2` (Backfill new
  inputs) starts a new pass on the same run. The pass chunks only archive
  files and sources no chunk of the run covers, numbers its chunks after
  the run's last, and runs the same merge and digest. With
  `refresh_sources: true` the pass also reads each source the run already
  read again, from where its last done chunk stopped
  (`Ontic.Backfill.Work`), so Check sources for updates needs no new input. A pass is active
  while the run is starting, running, waiting or merging
  (`active_run?/1`); only then are the archive and the source list
  closed. `start/1` never starts a pass on a done run, since the Handover
  tab calls it on every save.

  Each chunk job runs one extractor session that writes candidates
  (`Ontic.Backfill.Work`). When every chunk has finished, `Merge` commits
  the candidates as facts (`Ontic.Backfill.Merge`), and `Consolidate`
  proposes node merges and writes the run's one digest
  (`Ontic.Backfill.Digest`). Nothing starts a backfill job or a refresh on
  a schedule (ontic.backfill.refresh_on_ask_only).

  For the Handover tab (E2): `status/1` (the run, its counts per source and
  its failed chunks), `retry/1` (one failed chunk's job again, and no
  other), `retry_merge/1` (a merge that stopped, again), `missing/1` and `message/1`, `digest/1` and `topic/1`: every
  backfill write is a ledger change on the project's tables, so the
  listener announces it on `project:<id>`.
  """
  import Ecto.Query, only: [from: 2]
  import Ontic.Repo.Dialect, only: [boolean: 1, first_item: 2]

  alias Ontic.{Agents, Archive, Domains, Handover, Ledger, Pending, Repo, Sources, Stamp}
  alias Ontic.Backfill.{Audit, Chunk, Chunker, Digest, Headroom, Reader, Run}
  alias Ontic.Jobs.Backfill, as: Jobs
  alias Ontic.Projects.Project

  @limits %{
    chunk_tokens: 20_000,
    page_tokens: 10_000,
    page_bytes: 40_000,
    excerpt_tokens: 300,
    search_cap: 20,
    read_timeout: to_timeout(minute: 2)
  }

  # How long past the read limit the Backfill row waits before it takes a
  # start's read for stopped and offers Retry.
  @stall_margin to_timeout(minute: 1)

  @extractor "backfill-extractor"

  @doc """
  The chunk and read limits: `chunk_tokens` (a chunk's budget),
  `page_tokens` (one `archive.read_chunk` page), `page_bytes` (that
  page's records as the JSON the tool answers with, kept under Claude
  Code's 50,000-character inline cap for a tool result, with room for the
  page's other fields), `excerpt_tokens` (a tool result's bound),
  `search_cap` (`archive.search` matches) and `read_timeout` (ms: how
  long the start job's read of the archive may take before the Backfill
  row takes it for stopped, a plain safety limit, since a 250 MB archive
  reads in seconds). `config :ontic, Ontic.Backfill, limits: %{...}`
  overrides any of them.
  """
  @spec limits() :: map()
  def limits do
    Map.merge(
      @limits,
      Map.new(Keyword.get(Ontic.Env.get(__MODULE__, []), :limits, %{}))
    )
  end

  @doc "The topic where the listener announces the project's backfill writes."
  @spec topic(Project.t() | String.t()) :: String.t()
  def topic(%Project{id: id}), do: topic(id)
  def topic(project_id) when is_binary(project_id), do: "project:" <> project_id

  @doc """
  What a project's archive holds, as pages and prompts name it: the old
  agent's conversation on a handover project ("triage-chief's
  conversation"), else "Sessions from <project>'s repo".
  """
  @spec archive_label(Project.t()) :: String.t()
  def archive_label(%Project{handover_from: from}) when is_binary(from) and from != "",
    do: "#{from}'s conversation"

  def archive_label(%Project{name: name}), do: "Sessions from #{name}'s repo"

  @doc "The slug of the agent whose definition every extractor session runs."
  def extractor_slug, do: @extractor

  ## Starting

  @doc """
  What to do before the run, which keeps it from starting on its own and
  reads as advice beside Start. On a handover project:
  `{:questions, saved}` while fewer than 10 questions are saved and
  `:sources` while no source list is approved. On any other project:
  `:inputs` while it holds neither an imported archive nor an approved
  source list. `:extractor` is included when the `backfill-extractor`
  agent is not configured. Empty when nothing is left to do.
  """
  @spec missing(Project.t()) ::
          [{:questions, non_neg_integer()} | :sources | :inputs | :extractor]
  def missing(%Project{} = project) do
    steps =
      if Handover.handover?(project) do
        saved = map_size(Handover.questions(project))

        Enum.reject(
          [
            if(saved < Handover.count(), do: {:questions, saved}),
            if(Sources.approved_list(project) == nil, do: :sources)
          ],
          &is_nil/1
        )
      else
        if Archive.for_project(project) == nil and Sources.approved_list(project) == nil,
          do: [:inputs],
          else: []
      end

    if Agents.get(@extractor) == nil, do: steps ++ [:extractor], else: steps
  end

  @doc "How a missing step reads on the Backfill row."
  @spec message({:questions, non_neg_integer()} | :sources | :inputs | :extractor) :: String.t()
  def message({:questions, saved}),
    do:
      "Best with your #{Handover.count()} questions saved. #{saved} of #{Handover.count()} are written."

  def message(:sources), do: "Best with an approved source list."

  def message(:inputs),
    do: "Import sessions or add a source, so the backfill has something to read."

  def message(:extractor),
    do: "The backfill reads with Claude. Start sets that up on a Claude profile of this project."

  @doc """
  Starts the project's one backfill run and returns at once: `{:ok, run}`
  with the run starting and one `Ontic.Jobs.Backfill.Start` job enqueued
  in the same change. Called again while the run exists it writes and
  enqueues nothing, unless the run's start failed, or its read outlived
  the read limit (`status/1`'s `stalled_at`, as when the node stopped
  mid-read): then it enqueues the start job again from a fresh
  started_at and the approved source list. Refuses with `{:error, {:missing, steps}}` (see
  `missing/1`) and writes nothing until each step is done. With `now: true`, the
  owner's own tap, no step holds it: it makes the extractor where there is
  none, and refuses with `{:error, :no_claude}` only when the project has no
  Claude profile to read with.
  """
  @spec start(Project.t(), keyword()) :: {:ok, Run.t()} | {:error, term()}
  def start(%Project{} = project, opts \\ []) do
    if opts[:now] do
      with :ok <- ensure_extractor(project), do: start_run(project)
    else
      case missing(project) do
        [] -> start_run(project)
        missing -> {:error, {:missing, missing}}
      end
    end
  end

  defp start_run(project) do
    case run_for(project) do
      nil -> create(project)
      run -> if restartable?(run, project), do: restart(run, project), else: {:ok, run}
    end
  end

  defp ensure_extractor(project) do
    with nil <- Agents.get(@extractor),
         profile when is_binary(profile) <- claude_profile(project) || {:error, :no_claude},
         {:ok, _agent} <- Agents.Seeds.ensure_extractor(:owner, project, profile) do
      :ok
    else
      %Agents.Agent{} -> :ok
      error -> error
    end
  end

  # The project's default when that is Claude, else the first Claude profile
  # that may run the project and is on this machine.
  defp claude_profile(project) do
    case Domains.default_runtime(project) do
      {:ok, %{harness: :claude, profile: profile}} ->
        profile

      _other_or_none ->
        Domains.snapshot(project).profiles
        |> Map.keys()
        |> Enum.sort()
        |> Enum.find_value(fn {harness, profile} = pair ->
          if harness == :claude and Domains.allowed?(project, pair) and
               Ontic.Runtime.Profiles.installed?(harness, profile),
             do: profile
        end)
    end
  end

  @doc "The project's run, or nil."
  @spec run_for(Project.t() | String.t()) :: Run.t() | nil
  def run_for(%Project{id: id}), do: run_for(id)
  def run_for(project_id), do: Repo.get_by(Run, project_id: project_id)

  @active [:starting, :running, :waiting, :merging]

  @doc """
  Whether a backfill pass is running for a project (or a run itself): its
  run is starting, running, waiting or merging. A session imported or a
  source approved then waits for the next pass.
  """
  @spec active_run?(Project.t() | Run.t() | String.t() | nil) :: boolean()
  def active_run?(nil), do: false
  def active_run?(%Run{status: status}), do: status in @active
  def active_run?(%Project{id: id}), do: active_run?(id)

  def active_run?(project_id) when is_binary(project_id),
    do: Repo.exists?(from r in Run, where: r.project_id == ^project_id and r.status in @active)

  ## Incremental passes

  @doc """
  The ids of the archive files `run`'s chunks already read: one query over
  the first item of each archive chunk. A run written before chunk items
  named their file counts every file imported before the run as read.
  """
  @spec covered_file_ids(Run.t()) :: MapSet.t(String.t())
  def covered_file_ids(%Run{} = run) do
    ids =
      Repo.all(
        from c in Chunk,
          where: c.run_id == ^run.id and c.source == :archive,
          distinct: true,
          select: first_item(c.items, "file_id")
      )

    legacy =
      if nil in ids do
        Repo.all(
          from f in Ontic.Archive.ArchiveFile,
            where: f.project_id == ^run.project_id and f.inserted_at <= ^run.inserted_at,
            select: f.id
        )
      else
        []
      end

    MapSet.new(Enum.reject(ids, &is_nil/1) ++ legacy)
  end

  @doc "The `{kind, target}` of each source `run` already has a chunk for."
  @spec covered_sources(Run.t()) :: MapSet.t({String.t(), String.t()})
  def covered_sources(%Run{} = run) do
    Repo.all(
      from c in Chunk,
        where: c.run_id == ^run.id and c.source != :archive,
        select: {c.source, c.target}
    )
    |> MapSet.new(fn {source, target} -> {Atom.to_string(source), target} end)
  end

  @doc "Whether a listed source is one `covered` (`covered_sources/1`) holds."
  @spec covered_source?(MapSet.t(), map()) :: boolean()
  def covered_source?(covered, %{"kind" => kind} = source),
    do: Enum.any?([source["id"], source["name"]], &MapSet.member?(covered, {kind, &1}))

  def covered_source?(_covered, _source), do: false

  @doc """
  What the project holds that its run has not read:
  `%{files: archive files, sources: listed sources}`. Sources come from
  the list waiting for approval, else the approved one; with
  `approved_only: true` from the approved list alone, as a pass reads.
  Before any run, everything counts.
  """
  @spec pending_inputs(Project.t(), keyword()) :: %{files: list(), sources: [map()]}
  def pending_inputs(%Project{} = project, opts \\ []) do
    run = run_for(project)
    {files, sources} = if run, do: {covered_file_ids(run), covered_sources(run)}, else: {nil, nil}

    list =
      if Keyword.get(opts, :approved_only, false),
        do: Sources.approved_list(project),
        else: Sources.proposed_list(project) || Sources.approved_list(project)

    %{
      files:
        case Archive.for_project(project) do
          nil -> []
          archive -> Enum.reject(archive.files, &(files && MapSet.member?(files, &1.id)))
        end,
      sources:
        Enum.reject((list && list.sources) || [], &(sources && covered_source?(sources, &1)))
    }
  end

  @doc """
  Backfill new inputs: starts a new pass on a done run, to read the sessions and approved sources its run has not
  read. It moves the run back to starting with the approved list, keeps
  its digest item and its first consolidation time, and enqueues one
  `Ontic.Jobs.Backfill.Start` job in the same change. With
  `refresh_sources: true` it also inserts one pending chunk for each
  approved source the run already read, numbered after that source's last
  chunk with the same target, in the same change, so the start job, a
  restart or a stalled read keeps them. Refuses a project with no run or an unfinished one (`:not_done`,
  `:running`), and one with nothing new and nothing to refresh
  (`:nothing_new`), writing nothing.
  """
  @spec continue(Project.t(), keyword()) :: {:ok, Run.t()} | {:error, atom()}
  def continue(%Project{} = project, opts \\ []) do
    refresh? = Keyword.get(opts, :refresh_sources, false)

    {:system, :backfill}
    |> Ledger.transact("Started a new backfill pass for #{project.name}", fn _change ->
      lock!(start_key(project.id))
      next_pass(project, run_for(project), refresh?)
    end)
    |> case do
      {:ok, {_change, run}} -> {:ok, run}
      error -> error
    end
  end

  defp next_pass(_project, nil, _refresh?), do: {:error, :not_done}

  defp next_pass(project, %Run{status: :done} = run, refresh?) do
    approved = Sources.approved_list(project)
    refresh = if refresh?, do: refreshable(run, approved), else: []

    case pending_inputs(project, approved_only: true) do
      %{files: [], sources: []} when refresh == [] ->
        {:error, :nothing_new}

      _pending ->
        run =
          run
          |> Ecto.Changeset.change(
            status: :starting,
            source_list_id: (approved && approved.id) || run.source_list_id,
            started_at: DateTime.utc_now(),
            finished_at: nil,
            reason: nil
          )
          |> Repo.update!()

        insert_refresh_chunks!(run, refresh)
        Oban.insert!(Jobs.Start.new(%{"run_id" => run.id}))
        {:ok, run}
    end
  end

  defp next_pass(_project, %Run{status: status}, _refresh?) when status in @active,
    do: {:error, :running}

  defp next_pass(_project, _run, _refresh?), do: {:error, :not_done}

  @doc """
  The approved sources `run` already read, each as `{kind, target}` with
  the target its chunks name, for Check sources for updates. A source
  counts once one of its chunks is done; one whose chunks all failed
  stays on Retry instead.
  """
  @spec refreshable(Run.t(), Ontic.Sources.List.t() | nil) :: [{atom(), String.t()}]
  def refreshable(_run, nil), do: []

  def refreshable(%Run{} = run, list) do
    covered =
      Repo.all(
        from c in Chunk,
          where: c.run_id == ^run.id and c.source != :archive and c.status == :done,
          distinct: true,
          select: {c.source, c.target}
      )
      |> MapSet.new(fn {source, target} -> {Atom.to_string(source), target} end)

    for %{"kind" => kind} = source <- list.sources,
        target = Enum.find([source["id"], source["name"]], &MapSet.member?(covered, {kind, &1})),
        target != nil,
        uniq: true,
        do: {String.to_existing_atom(kind), target}
  end

  defp insert_refresh_chunks!(_run, []), do: []

  defp insert_refresh_chunks!(run, refresh) do
    next = next_numbers(run)

    refresh
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.flat_map(fn {kind, targets} ->
      for {target, n} <- Enum.with_index(targets, Map.get(next, kind, 0)) do
        Repo.insert!(%Chunk{
          run_id: run.id,
          project_id: run.project_id,
          source: kind,
          n: n,
          target: target
        })
      end
    end)
  end

  @doc "How a refused `continue/2` reads on the Backfill row."
  @spec continue_message(atom()) :: String.t()
  def continue_message(:nothing_new), do: "There is nothing new to read."
  def continue_message(:running), do: "A backfill pass is already running."
  def continue_message(_why), do: "The new pass did not start. Try again."

  defp create(project) do
    list = Sources.approved_list(project)

    {:system, :backfill}
    |> Ledger.transact("Started the backfill for #{project.name}", fn _change ->
      lock!(start_key(project.id))

      if run_for(project) do
        {:error, :exists}
      else
        run =
          Repo.insert!(%Run{
            project_id: project.id,
            source_list_id: list && list.id,
            status: :starting,
            started_at: DateTime.utc_now()
          })

        Oban.insert!(Jobs.Start.new(%{"run_id" => run.id}))
        {:ok, run}
      end
    end)
    |> case do
      {:ok, {_change, run}} -> {:ok, run}
      {:error, :exists} -> {:ok, run_for(project)}
      error -> error
    end
  end

  defp restartable?(%Run{status: :start_failed}, _project), do: true

  defp restartable?(%Run{status: :starting} = run, project),
    do: DateTime.after?(DateTime.utc_now(), reading(run, project).stalled_at)

  defp restartable?(_run, _project), do: false

  defp restart(run, project) do
    {:system, :backfill}
    |> Ledger.transact("Started the backfill for #{project.name} again", fn _change ->
      lock!(start_key(project.id))

      case Repo.get!(Run, run.id) do
        %Run{status: status} = run when status in [:starting, :start_failed] ->
          # A source approved since the failed start joins this one.
          approved = Sources.approved_list(project)

          run =
            run
            |> Ecto.Changeset.change(
              status: :starting,
              source_list_id: (approved && approved.id) || run.source_list_id,
              reason: nil,
              started_at: DateTime.utc_now()
            )
            |> Repo.update!()

          Oban.insert!(Jobs.Start.new(%{"run_id" => run.id}))
          {:ok, run}

        moved_on ->
          {:ok, moved_on}
      end
    end)
    |> case do
      {:ok, {_change, run}} -> {:ok, run}
      error -> error
    end
  end

  @doc """
  What the start job does for run `run_id` (`Ontic.Jobs.Backfill.Start`):
  reads and chunks the archive, then in one change inserts the chunks,
  enqueues their jobs and moves the run to running, or to waiting when
  The work profile has no headroom. A run that is no longer starting is
  left alone, so a job retried or rescued after its change committed
  inserts nothing twice. A read that fails leaves the run start_failed
  with the reason and answers `{:cancel, reason}`, so Oban does not read
  again by itself.
  """
  @spec begin(String.t()) :: :ok | {:cancel, String.t()} | {:error, term()}
  def begin(run_id) do
    with %Run{status: :starting} = run <- Repo.get(Run, run_id),
         project = Repo.get!(Project, run.project_id),
         {:ok, {_archive, chunks, _empty} = archive_chunks} <- archive_chunks(project, run) do
      case run_sources(run) do
        [] when chunks == [] ->
          if Repo.exists?(from c in Chunk, where: c.run_id == ^run.id) do
            chunk!(run, project, archive_chunks, [])
          else
            reason =
              if elem(archive_chunks, 0),
                do: "Nothing to read: the imported sessions hold no records.",
                else: "Nothing to read yet. Import sessions or add a source, then try again."

            start_failed(run_id, reason)
            {:cancel, reason}
          end

        sources ->
          chunk!(run, project, archive_chunks, sources)
      end
    else
      {:error, {:archive, why}} ->
        reason = "The archive could not be read: #{why}."
        start_failed(run_id, reason)
        {:cancel, reason}

      _not_starting ->
        :ok
    end
  end

  # The sources of the run's approved list that no chunk of the run has
  # read yet; a run started with no list (a repo backfill of sessions
  # alone) has none.
  defp run_sources(%Run{source_list_id: nil}), do: []

  defp run_sources(%Run{source_list_id: id} = run) do
    covered = covered_sources(run)
    Enum.reject(Repo.get!(Ontic.Sources.List, id).sources, &covered_source?(covered, &1))
  end

  defp chunk!(run, project, archive_chunks, sources) do
    wait = wait_until(project, DateTime.utc_now())

    {:system, :backfill}
    |> Ledger.transact("Read the archive for #{project.name}'s backfill", fn _change ->
      lock!(start_key(project.id))

      case Repo.get!(Run, run.id) do
        %Run{status: :starting} = run when elem(archive_chunks, 1) == [] and sources == [] ->
          if pending_chunks(run) == [],
            do: nothing_new!(run, archive_chunks),
            else: start!(run, project, archive_chunks, sources, wait)

        %Run{status: :starting} = run ->
          start!(run, project, archive_chunks, sources, wait)

        _moved_on ->
          {:error, :not_starting}
      end
    end)
    |> case do
      {:ok, _started} -> :ok
      {:error, :not_starting} -> :ok
      error -> error
    end
  end

  # A later pass whose new sessions held nothing to read and that refreshes
  # no source: the run is as done as it was, its digest and facts
  # untouched, and each empty file gets its marker so it counts as read.
  defp nothing_new!(run, {archive, [], empty}) do
    insert_markers!(run, archive, empty, next_numbers(run))

    run
    |> Ecto.Changeset.change(
      status: :done,
      finished_at: DateTime.utc_now(),
      reason: "The newly imported sessions held no extractable records."
    )
    |> Repo.update!()

    {:ok, :done}
  end

  # Inserts the pass's chunks and enqueues them with every chunk still
  # pending on the run, such as the refresh chunks `continue/2` inserted.
  defp start!(run, project, archive_chunks, sources, wait) do
    waiting = pending_chunks(run)
    chunks = insert_chunks!(run, archive_chunks, sources)

    run
    |> Ecto.Changeset.change(
      status: if(wait, do: :waiting, else: :running),
      wait_until: wait
    )
    |> Repo.update!()

    if wait, do: open_quota_item!(run, project, wait)
    Enum.each(waiting ++ chunks, &enqueue!(&1, wait))
    {:ok, :started}
  end

  defp pending_chunks(run),
    do:
      Repo.all(
        from c in Chunk,
          where: c.run_id == ^run.id and c.status == :pending,
          order_by: [c.source, c.n]
      )

  @doc """
  Leaves a starting run start_failed with `reason`, for Retry on the
  Backfill row; a run that has moved on stays as it is. The reason names
  what failed, never text from a record.
  """
  @spec start_failed(String.t(), String.t()) :: :ok
  def start_failed(run_id, reason) do
    {:system, :backfill}
    |> Ledger.transact("The backfill did not start", fn _change ->
      run = Repo.get!(Run, run_id)
      lock!(start_key(run.project_id))

      case Repo.get!(Run, run_id) do
        %Run{status: :starting} = run ->
          {:ok,
           run |> Ecto.Changeset.change(status: :start_failed, reason: reason) |> Repo.update!()}

        _moved_on ->
          {:error, :not_starting}
      end
    end)

    :ok
  end

  defp start_key(project_id), do: "backfill_start:" <> project_id

  # One file at a time, in name order (time order for collected
  # sessions), so a chunk never crosses two sessions and each chunk names
  # the one file its records live in. A file an earlier pass of the run
  # read is never read again. Answers the chunks and the ids of the files
  # that held no record, for their markers.
  defp archive_chunks(project, run) do
    case Reader.archive(project) do
      {:ok, archive} ->
        covered = covered_file_ids(run)

        archive.files
        |> Enum.reject(&MapSet.member?(covered, &1.id))
        |> Enum.sort_by(& &1.name)
        |> Enum.reduce_while({:ok, [], []}, fn file, {:ok, acc, empty} ->
          case Reader.file_records(file) do
            {:ok, []} ->
              {:cont, {:ok, acc, empty ++ [file.id]}}

            {:ok, records} ->
              chunks =
                records
                |> Chunker.chunk(limits().chunk_tokens)
                |> Enum.map(&Map.put(&1, :file_id, file.id))

              {:cont, {:ok, acc ++ chunks, empty}}

            {:error, why} ->
              {:halt, {:error, {:archive, why}}}
          end
        end)
        |> case do
          {:ok, chunks, empty} -> {:ok, {archive, chunks, empty}}
          error -> error
        end

      {:error, _no_archive} ->
        {:ok, {nil, [], []}}
    end
  end

  defp archive_bytes(archive), do: archive.files |> Enum.map(&(&1.size || 0)) |> Enum.sum()

  # While the start job reads: the archive's size, and the time past which
  # a read still running has outlived the read limit, so it stopped with no
  # answer (the node stopped mid-read) and Retry may start it again.
  defp reading(%Run{status: :starting} = run, project) do
    bytes =
      case Reader.archive(project) do
        {:ok, archive} -> archive_bytes(archive)
        {:error, _none} -> 0
      end

    %{
      bytes: bytes,
      stalled_at:
        DateTime.add(run.started_at, limits().read_timeout + @stall_margin, :millisecond)
    }
  end

  defp reading(_run, _project), do: nil

  # A later pass numbers its chunks after the run's last of each source,
  # so (run_id, source, n) stays unique.
  defp insert_chunks!(run, {archive, chunks, empty}, sources) do
    next = next_numbers(run)

    archive_rows =
      for {chunk, n} <- Enum.with_index(chunks, Map.get(next, :archive, 0)) do
        first = hd(chunk.records)
        last = List.last(chunk.records)

        %Chunk{
          run_id: run.id,
          project_id: run.project_id,
          source: :archive,
          n: n,
          archive_id: archive.id,
          first_uuid: first.uuid,
          last_uuid: last.uuid,
          items:
            Enum.map(
              chunk.records,
              &%{"id" => &1.uuid, "at" => iso(&1.at), "file_id" => chunk.file_id}
            ),
          record_count: length(chunk.records),
          token_count: chunk.tokens
        }
      end

    source_rows =
      sources
      |> Enum.group_by(& &1["kind"])
      |> Enum.flat_map(fn {kind, listed} ->
        source_kind = String.to_existing_atom(kind)

        for {source, n} <- Enum.with_index(listed, Map.get(next, source_kind, 0)) do
          %Chunk{
            run_id: run.id,
            project_id: run.project_id,
            source: source_kind,
            n: n,
            target: source["id"] || source["name"]
          }
        end
      end)

    inserted = Enum.map(archive_rows ++ source_rows, &Repo.insert!/1)
    insert_markers!(run, archive, empty, %{archive: Map.get(next, :archive, 0) + length(chunks)})
    inserted
  end

  defp next_numbers(run) do
    Repo.all(
      from c in Chunk,
        where: c.run_id == ^run.id,
        group_by: c.source,
        select: {c.source, max(c.n)}
    )
    |> Map.new(fn {source, n} -> {source, n + 1} end)
  end

  # One done chunk per archive file that held no record: it names the
  # file, so `covered_file_ids/1` counts it as read, holds no record and
  # is never enqueued. `marker?/1` keeps it out of every count.
  defp insert_markers!(_run, _archive, [], _next), do: []

  defp insert_markers!(run, archive, file_ids, next) do
    for {file_id, n} <- Enum.with_index(file_ids, Map.get(next, :archive, 0)) do
      Repo.insert!(%Chunk{
        run_id: run.id,
        project_id: run.project_id,
        source: :archive,
        n: n,
        archive_id: archive.id,
        items: [%{"file_id" => file_id}],
        record_count: 0,
        token_count: 0,
        status: :done
      })
    end
  end

  @doc """
  Whether a chunk is an empty archive file's marker: an archive chunk with
  no record whose one item names its file and no record. A row read
  through `marker_flag/1` carries the check as `marker: true`.
  """
  @spec marker?(map()) :: boolean()
  def marker?(%{source: :archive, record_count: 0, marker: true}), do: true

  def marker?(%{source: :archive, record_count: 0, items: [%{"file_id" => _} = item]}),
    do: not Map.has_key?(item, "id")

  def marker?(_chunk), do: false

  @doc """
  Adds `marker` to each row a chunk query selects as a map, read from the
  first item in SQL, so `marker?/1` needs no items loaded.
  """
  @spec marker_flag(Ecto.Query.t()) :: Ecto.Query.t()
  def marker_flag(query) do
    from c in query,
      select_merge: %{
        marker:
          boolean(
            not is_nil(first_item(c.items, "file_id")) and is_nil(first_item(c.items, "id"))
          )
      }
  end

  defp iso(nil), do: nil
  defp iso(at), do: DateTime.to_iso8601(at)

  # The reset to wait for, when the extractor's profile for the project
  # has no headroom now.
  defp wait_until(project, now) do
    case extractor_runtime(project) do
      nil ->
        nil

      runtime ->
        case Headroom.impl().check(runtime.harness, runtime.profile) do
          {:wait, %DateTime{} = at} -> if DateTime.after?(at, now), do: at
          _ -> nil
        end
    end
  end

  @doc """
  Where the extractor sessions of `project`'s backfill run:
  `%{harness:, model:, profile:}`, or `nil` when no `backfill-extractor`
  agent is configured. The Backfill extractor definition's own
  runtime (Claude on the work profile) when the domain rule lets that profile
  run the project, as for every work project; otherwise the project's
  default runtime (`Ontic.Domains.default_runtime/1`), so a personal
  project's chunks run on a personal profile. A host with no allowed
  profile keeps the definition's, and the launch then refuses with the
  rule.
  """
  @spec extractor_runtime(Project.t()) ::
          %{
            harness: atom(),
            model: String.t(),
            profile: String.t()
          }
          | nil
  def extractor_runtime(%Project{} = project) do
    case Agents.get(@extractor) do
      nil ->
        nil

      agent ->
        version = Agents.current_version(agent)
        own = %{harness: version.harness, model: version.model, profile: version.profile}

        cond do
          Domains.allowed?(project, {own.harness, own.profile}) ->
            own

          match?({:ok, _}, Domains.default_runtime(project)) ->
            {:ok, runtime} = Domains.default_runtime(project)
            runtime

          true ->
            own
        end
    end
  end

  @doc "The profile a project's extractor runs on, as a page names it: \"Claude work\"."
  @spec profile_label(Project.t()) :: String.t()
  def profile_label(%Project{} = project) do
    case extractor_runtime(project) do
      nil -> "No extractor"
      runtime -> "#{Ontic.Harness.label(runtime.harness)} #{runtime.profile}"
    end
  end

  @doc false
  # Enqueues a chunk's job inside the running change, scheduled at `at`
  # when given: a source chunk at priority 1, ahead of archive chunks at 2.
  def enqueue!(%Chunk{} = chunk, at \\ nil) do
    opts = [priority: priority(chunk.source)]
    opts = if at, do: Keyword.put(opts, :scheduled_at, at), else: opts

    Oban.insert!(worker(chunk.source).new(%{"chunk_id" => chunk.id}, opts))
  end

  @doc "The Oban priority of a chunk source's job: 2 for the archive, 1 for a source."
  @spec priority(atom()) :: 1 | 2
  def priority(:archive), do: 2
  def priority(_source), do: 1

  @doc "The job module of a chunk source."
  @spec worker(atom()) :: module()
  def worker(:archive), do: Jobs.ArchiveChunk
  def worker(:slack), do: Jobs.SlackChannel
  def worker(:jira), do: Jobs.JiraFilter
  def worker(:bw), do: Jobs.BwBoard
  def worker(:artifacts), do: Jobs.Artifacts

  ## The quota item

  @doc false
  # Opens the run's one pending item about the quota, unless one is open,
  # inside the running change. An advisory lock keeps two chunks that meet
  # the quota at once from opening two.
  def open_quota_item!(run, project, reset_at) do
    lock!("backfill_quota:" <> run.id)

    if quota_item(run) == nil do
      Pending.open!({:system, :backfill}, %{
        kind: :report,
        summary:
          "The #{project.name} backfill is out of quota on #{profile_label(project)}. It goes on by itself #{Stamp.at(reset_at)}.",
        refs: %{"backfill_run_id" => run.id, "about" => "quota", "reset_at" => iso(reset_at)},
        project_id: project.id
      })
    end
  end

  @doc "The run's open pending item about the quota, or nil."
  @spec quota_item(Run.t()) :: Pending.Item.t() | nil
  def quota_item(%Run{id: id}) do
    :report
    |> Pending.open_for("backfill_run_id", id)
    |> Enum.find(&(&1.refs["about"] == "quota"))
  end

  # A transaction-scoped advisory lock on `key`.
  defp lock!(key), do: Repo.advisory_lock!(key)

  ## The Handover tab

  @doc """
  The run as the Backfill row shows it: `%{run: nil, missing: steps}`
  before it starts, else the run, its status and times, why its start
  failed (`reason`), while it starts the archive's size and the time past
  which its read has stopped (`reading`, else nil), counts per source
  (chunks, done, failed, candidates and facts), the failed chunks with
  their source and reason, the fact count, the secrets left out and the
  digest item. Empty archive files' markers count nowhere.

  `queued_behind` names the other projects whose backfill chunks run now,
  but only while this run is running and none of its current pass's
  chunks has started or finished: the run waits for a slot behind them.
  Otherwise it is `[]` and costs no query. `merge_stopped` is
  `merge_stopped?/1`.
  """
  @spec status(Project.t()) :: map()
  def status(%Project{} = project) do
    case run_for(project) do
      nil ->
        %{run: nil, missing: missing(project)}

      run ->
        chunks =
          from(c in Chunk,
            where: c.run_id == ^run.id,
            order_by: [asc: c.source, asc: c.n],
            select:
              map(c, [
                :id,
                :source,
                :n,
                :status,
                :target,
                :reason,
                :record_count,
                :inserted_at,
                :updated_at
              ])
          )
          |> marker_flag()
          |> Repo.all()
          |> Enum.reject(&marker?/1)

        counts = Digest.counts(run)

        %{
          run: run,
          status: run.status,
          reason: run.reason,
          reading: reading(run, project),
          started_at: run.started_at,
          finished_at: run.finished_at,
          wait_until: run.wait_until,
          sources:
            for {source, group} <- Enum.group_by(chunks, & &1.source) do
              %{
                source: source,
                chunks: length(group),
                done: Enum.count(group, &(&1.status == :done)),
                failed: Enum.count(group, &(&1.status == :failed)),
                candidates: Map.get(counts.candidates, source, 0),
                facts: Map.get(counts.facts, source, 0)
              }
            end,
          failed:
            for c <- chunks, c.status == :failed do
              %{
                chunk_id: c.id,
                source: c.source,
                n: c.n,
                target: c.target,
                reason: c.reason,
                updated_at: c.updated_at
              }
            end,
          facts: counts.total_facts,
          secrets: counts.secrets,
          digest_item_id: run.digest_item_id,
          queued_behind: queued_behind(run, chunks),
          merge_stopped: merge_stopped?(run)
        }
    end
  end

  # While a chunk waits and none has run or finished since the pass
  # started, the projects whose chunks run now hold the slots. A refresh
  # chunk inserted before a restart moved started_at still counts.
  defp queued_behind(%Run{status: :running} = run, chunks) do
    moved? = fn c ->
      c.status != :pending and not DateTime.before?(c.updated_at, run.started_at)
    end

    if Enum.any?(chunks, &(&1.status == :pending)) and not Enum.any?(chunks, moved?) do
      Repo.all(
        from c in Chunk,
          join: p in Project,
          on: p.id == c.project_id,
          where: c.status == :running and c.run_id != ^run.id,
          distinct: true,
          order_by: p.name,
          select: p.name
      )
    else
      []
    end
  end

  defp queued_behind(_run, _chunks), do: []

  @doc """
  The owner's Retry on a failed chunk: enqueues that chunk's job again, and
  no other, and puts the run back to running with no finished_at. When the
  chunk finishes, the merge and Consolidate run again and the run's digest
  item gives way to a new one (`Ontic.Backfill.Digest.consolidate/1`). A
  chunk that has not failed answers `{:error, :not_failed}`, and a run
  whose next pass is starting `{:error, :starting}`, so a stale Retry
  never overwrites the start.
  """
  @spec retry(String.t()) :: {:ok, Chunk.t()} | {:error, term()}
  def retry(chunk_id) do
    with {:ok, id} <- Ecto.UUID.cast(chunk_id),
         %Chunk{status: :failed} = chunk <- Repo.get(Chunk, id) || {:error, :not_found} do
      {:system, :backfill}
      |> Ledger.transact("Retried #{chunk.source} chunk #{chunk.n}", fn _change ->
        # Consolidate takes this lock too, so it never marks the run done
        # over a retry it did not see.
        lock!("backfill_digest:" <> chunk.run_id)

        case Repo.get!(Run, chunk.run_id) do
          %Run{status: status} = run when status in [:running, :waiting, :merging, :done] ->
            chunk =
              chunk |> Ecto.Changeset.change(status: :pending, reason: nil) |> Repo.update!()

            run
            |> Ecto.Changeset.change(status: :running, finished_at: nil, reason: nil)
            |> Repo.update!()

            enqueue!(chunk)
            {:ok, chunk}

          _starting ->
            {:error, :starting}
        end
      end)
      |> case do
        {:ok, {_change, chunk}} -> {:ok, chunk}
        error -> error
      end
    else
      %Chunk{} -> {:error, :not_failed}
      :error -> {:error, :not_found}
      error -> error
    end
  end

  @doc """
  Whether `run` reads merging while no job will finish it: its merge or
  Consolidate gave up on its last try, or was cancelled
  (ontic.backfill.stopped_merge_retries). Candidates may still be pending.
  """
  @spec merge_stopped?(Run.t()) :: boolean()
  def merge_stopped?(%Run{status: :merging, id: id}) do
    workers = Enum.map([Jobs.Merge, Jobs.Consolidate], &inspect/1)

    not Repo.exists?(
      from j in Oban.Job,
        where:
          j.worker in ^workers and
            j.state in ["available", "scheduled", "executing", "retryable"] and
            fragment("?->>'run_id'", j.args) == type(^id, :string)
    )
  end

  def merge_stopped?(%Run{}), do: false

  @doc """
  The owner's Retry on a merge that stopped: enqueues the run's Merge again,
  which reads only what is still pending. Any other run answers
  `{:error, :not_stopped}` and enqueues nothing.
  """
  @spec retry_merge(Project.t()) :: {:ok, Run.t()} | {:error, :not_stopped}
  def retry_merge(%Project{} = project) do
    run = run_for(project)

    if run && merge_stopped?(run) do
      Oban.insert!(Jobs.Merge.new(%{"run_id" => run.id}))
      {:ok, run}
    else
      {:error, :not_stopped}
    end
  end

  @doc "The run's digest, read whole: see `Ontic.Backfill.Digest.build/1`."
  @spec digest(Run.t()) :: map()
  defdelegate digest(run), to: Digest, as: :build

  @doc "The duplicate audit for a project: see `Ontic.Backfill.Audit.run/1`."
  @spec audit(String.t()) :: map()
  defdelegate audit(project_id), to: Audit, as: :run
end
