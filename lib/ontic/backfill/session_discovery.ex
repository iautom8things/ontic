defmodule Ontic.Backfill.SessionDiscovery do
  @moduledoc """
  Finds the sessions on this host that ran in a repo's checkouts, for a
  repo backfill (ontic.repo_backfill.discovery, ontic.repo_backfill.harnesses):
  Claude, Codex, Antigravity and Grok sessions. It reads only metadata:
  where each session ran, its first and last timestamp, its size and when
  it last changed. It never returns transcript text.

  `discover/2` takes `%{repo_key:, workdir:, domain:}`:

    * The repo comes from the catalog (`Ontic.Repos.Catalog`), waiting for
      a cold catalog's first scan. A repo with no key, or a local-only key
      (no git remote, so another host keys it differently), answers
      `status: :no_remote_key`; a key this host does not hold answers
      `status: :repo_not_on_host`; a repo of the other domain answers
      `status: :domain_mismatch`. The domain is the catalog entry's, never
      a fresh classification of a path.
    * Profiles are this host's profiles of each harness
      (`Ontic.Runtime.Profiles`; Antigravity's one `personal` home) with an
      explicit row in `Ontic.Domains` (or `default` on a work-only host). A
      profile with no row is never scanned. A personal project scans
      personal profiles only. A work project scans work profiles, and lists
      personal profiles' sessions too, unchecked and marked
      `profile_domain: :personal`, only when their cwd is the work repo.
    * The repo's roots are its catalog paths, the project's workdir when
      it lies inside one, its worktrees (`Ontic.Worktrees.Inventory`) and
      its workers' worktrees. A cwd is the repo's when it is a root or
      inside one, or the catalog maps it to the same repo; a cwd under
      another repo or under Ontic's state dir is refused, so `harbor`
      never takes `harbor_client`.
    * Each harness has its own matcher. Claude: a root's dir name
      (`Ontic.Harness.History.Claude.project_dir/1`) nominates
      `<home>/projects/<dir>` folders, and each top-level `.jsonl` there is
      listed by the first `cwd` it records. Codex: the newest
      `<home>/state_*.sqlite` lists threads with their cwd and rollout
      file, read only (`file:...?mode=ro`, and `immutable=1` only with no
      `-wal`), subagent threads left out and the rollout's own head cwd
      confirmed; with no readable index it walks `<home>/sessions` and
      `<home>/archived_sessions`. Antigravity: `conversation_summaries.db`,
      read the same way, by each conversation's workspace folders, and
      its `transcript_full.jsonl`; a conversation that touches a repo of
      the other domain is refused whole, and one that spans another repo
      of the same domain is listed `multi_repo?` and never pre-selected.
      Grok: `<home>/sessions/<URL-encoded cwd>/<id>/updates.jsonl`, refused
      when its `summary.json` names another cwd.
    * Every step from the profile home down is read with lstat and a
      symlink is refused, and a path an index names is walked the same way,
      so a scan never leaves the profile home.
    * Sessions Ontic ran itself (a `sessions.harness_session_id` on this
      host) are left out and counted in `skipped_ontic_sessions`.
    * One scan runs per host at a time (`{:error, :busy}` otherwise). Each
      harness keeps its 200 newest matching sessions, so one busy harness
      never crowds out another or another repo's sessions. A scan reads at
      most 64 KiB from the head and the tail of each file and stops after
      2 seconds with `truncated: true`. An index that exists but cannot be
      read adds a note, such as "Antigravity index unreadable".

  Each session is `{host, harness, profile, session_id}` with its cwd,
  worktree name, times and size, `live?` (changed in the last 10 minutes),
  `over_cap?` (over 512 MiB), `recent?` (within 90 days), `multi_repo?`
  and `checked?`, which pre-selects a recent, settled, in-cap, one-repo
  session of the project's own domain. `import_state/2` adds, on the
  importing host, whether each one is new, imported or grew since.

  `locate/2` runs the same matcher for one session, for the peer fetch.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Archive, Domains, Instances, Paths, Repo}
  alias Ontic.Archive.ArchiveFile
  alias Ontic.Backfill.Tail
  alias Ontic.Harness.Antigravity
  alias Ontic.Harness.History.Claude
  alias Ontic.Ops.{Cmd, Disk}
  alias Ontic.Projects.Project
  alias Ontic.Repos.Catalog
  alias Ontic.Runtime.Profiles
  alias Ontic.Sessions.Session
  alias Ontic.Workers.Worker
  alias Ontic.Worktrees.Inventory

  @budget_ms 2_000
  @file_cap 200
  @head_bytes 65_536
  @meta_bytes 4_096
  @size_cap 512 * 1024 * 1024
  @live_s 600
  @recent_days 90
  @disk [timeout: 1_000]
  @index_bytes 32 * 1024 * 1024
  @summary_bytes 1_048_576

  @session_id ~r/\A[A-Za-z0-9][A-Za-z0-9-]*\z/
  @profile ~r/\A[A-Za-z0-9][A-Za-z0-9.-]*\z/

  @type params :: %{
          required(:repo_key) => String.t() | nil,
          optional(:workdir) => String.t() | nil,
          required(:domain) => :work | :personal
        }

  @type status :: :ok | :repo_not_on_host | :no_remote_key | :domain_mismatch

  @doc "The largest session file a scan offers or a fetch serves: 512 MiB."
  @spec size_cap() :: pos_integer()
  def size_cap, do: @size_cap

  @doc """
  The sessions of the repo in `params` on this host:
  `{:ok, %{host:, status:, sessions:, skipped_ontic_sessions:, truncated:, notes:}}`,
  or `{:error, :busy}` while another scan runs. Options: `:now`,
  `:budget_ms`, `:file_cap` (per harness) and `:harnesses` (all four by
  default).
  """
  @spec discover(params(), keyword()) :: {:ok, map()} | {:error, :busy}
  def discover(params, opts \\ []) do
    lock = {lock_resource(), self()}

    if :global.set_lock(lock, [node()], 0) do
      try do
        {:ok, scan(params, opts)}
      after
        :global.del_lock(lock, [node()])
      end
    else
      {:error, :busy}
    end
  end

  @doc "What `discover/2` finds of a repository that is not on this host."
  @spec absent(term()) :: map()
  def absent(key), do: Map.put(empty(), :status, absent_status(key))

  @doc false
  # One scan per host; a test's scans share its own lock.
  def lock_resource, do: {__MODULE__, Ontic.Env.async_owner()}

  defp scan(params, opts) do
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    harnesses = Keyword.get(opts, :harnesses, Archive.harnesses())

    base = empty()

    case scope(params, harnesses) do
      {:ok, scope} ->
        # The budget starts once the scope is known, so a cold catalog's
        # first scan does not spend it.
        deadline =
          System.monotonic_time(:millisecond) + Keyword.get(opts, :budget_ms, @budget_ms)

        cap = Keyword.get(opts, :file_cap, @file_cap)

        # Each harness matches by cwd first and keeps its own newest, so
        # no harness and no other repo crowds out this repo's sessions.
        {hits, notes, capped?} =
          Enum.reduce(harnesses, {[], [], false}, fn harness, {hits, notes, capped?} ->
            {found, note} = hits(harness, scope, deadline)
            {kept, dropped} = found |> Enum.sort_by(& &1.mtime, :desc) |> Enum.split(cap)
            {hits ++ kept, notes ++ List.wrap(note), capped? or dropped != []}
          end)

        {sessions, cut?} = describe_all(hits, deadline)
        {ontic, sessions} = split_ontic(sessions)

        sessions =
          sessions
          |> Enum.map(&flags(&1, params.domain, now))
          |> Enum.sort_by(&(&1.last_at || &1.modified_at), {:desc, DateTime})

        %{
          base
          | sessions: sessions,
            skipped_ontic_sessions: ontic,
            notes: notes,
            truncated: capped? or cut? or past?(deadline)
        }
        |> Map.put(:status, :ok)

      {:error, status} ->
        Map.put(base, :status, status)
    end
  end

  defp empty do
    %{
      host: Instances.name(),
      sessions: [],
      skipped_ontic_sessions: 0,
      truncated: false,
      notes: []
    }
  end

  @doc """
  The one session `{harness, profile, session_id}` of the repo in
  `params` (harness `:claude` when left out), matched as `discover/2`
  matches: `{:ok, %{path:, size:, session:}}`, or `{:error, :not_found}`
  for anything the matcher would not list, a path that leaves the profile
  home included.
  """
  @spec locate(params(), map()) :: {:ok, map()} | {:error, :not_found}
  def locate(params, %{profile: profile, session_id: id} = session) do
    harness = Map.get(session, :harness) || :claude

    with true <- harness in Archive.harnesses(),
         true <- is_binary(profile) and Regex.match?(@profile, profile),
         true <- is_binary(id) and Regex.match?(@session_id, id),
         {:ok, scope} <- scope(params, [harness]),
         %{} = info <- Enum.find(scope.profiles[harness], &(&1.name == profile)),
         %{} = hit <- find_one(harness, info, id, scope),
         {[session], false} <- describe_all([hit], :infinity),
         {0, [session]} <- split_ontic([session]) do
      {:ok, %{path: hit.path, size: hit.size, session: session}}
    else
      _ -> {:error, :not_found}
    end
  end

  def locate(_params, _session), do: {:error, :not_found}

  defp find_one(:claude, info, id, scope) do
    with {:ok, path} <- Claude.locate(%{"home" => info.home, "id" => id}),
         dir = Path.dirname(path),
         true <- Path.dirname(dir) == Path.join(info.home, "projects"),
         true <- nominated?(Path.basename(dir), scope.encoded),
         {:ok, stat} <- walk(info.home, ["projects", Path.basename(dir), Path.basename(path)]) do
      claude_hit(file(info, dir, Path.basename(path), stat), scope)
    else
      _ -> nil
    end
  end

  defp find_one(harness, info, id, scope) do
    {found, _note} = hits(harness, %{scope | profiles: %{harness => [info]}}, :infinity)
    Enum.find(found, &(&1.session_id == id))
  end

  ## The repo, its roots and the profiles

  defp scope(%{repo_key: key}, _harnesses) when key in [nil, ""], do: {:error, :no_remote_key}

  defp scope(%{repo_key: key, domain: domain} = params, harnesses) do
    case entry(key) do
      nil ->
        {:error, absent_status(key)}

      %{domain: ^domain} = entry ->
        roots = roots(entry, params)
        snapshot = Domains.snapshot(nil)

        {:ok,
         %{
           key: key,
           domain: domain,
           roots: roots,
           encoded: Enum.map(roots, &Claude.project_dir/1),
           workers: worker_paths(entry, domain),
           state: Path.expand(Paths.state_dir()),
           profiles: Map.new(harnesses, &{&1, profiles(&1, domain, snapshot)})
         }}

      _other ->
        {:error, :domain_mismatch}
    end
  end

  defp scope(_params, _harnesses), do: {:error, :no_remote_key}

  defp absent_status("local:" <> _), do: :no_remote_key
  defp absent_status(key) when key in [nil, ""], do: :no_remote_key
  defp absent_status(_key), do: :repo_not_on_host

  # A cold catalog has not scanned yet, so a miss waits for its first scan
  # (catalog_wait_ms in this module's config, 5 seconds by default).
  defp entry(key) do
    wait = Keyword.get(Ontic.Env.get(__MODULE__, []), :catalog_wait_ms, 5_000)

    Catalog.by_key(key) ||
      case Catalog.ensure_loaded(wait) do
        :ok -> Catalog.by_key(key)
        {:error, :timeout} -> nil
      end
  end

  defp roots(entry, params) do
    paths = Enum.map([entry.path | Map.get(entry, :alternate_paths, [])], &Path.expand/1)

    workdir =
      case params[:workdir] do
        "/" <> _ = dir ->
          if Enum.any?(paths, &inside?(Path.expand(dir), &1)), do: [Path.expand(dir)], else: []

        _ ->
          []
      end

    worktrees = Enum.flat_map(paths, fn path -> Enum.map(Inventory.list(path), & &1.path) end)

    Enum.uniq(paths ++ workdir ++ worktrees ++ worker_paths(entry, nil))
  end

  defp worker_paths(entry, domain) do
    repos = Enum.map([entry.path | Map.get(entry, :alternate_paths, [])], &Path.expand/1)

    Repo.all(
      from w in Worker,
        where: w.repo in ^repos and not is_nil(w.worktree),
        where: is_nil(w.domain) or w.domain == ^(domain || entry.domain),
        select: w.worktree
    )
    |> Enum.map(&Path.expand/1)
  end

  # Each installed profile of `harness` with an explicit domain. An
  # unmapped profile is never scanned, and a personal project never scans
  # a work one.
  defp profiles(harness, domain, snapshot) do
    for name <- Profiles.list(harness),
        Regex.match?(@profile, name),
        profile_domain = mapped(snapshot, harness, name),
        profile_domain == domain or (domain == :work and profile_domain == :personal),
        {:ok, "/" <> _ = home} <- [home(harness, name)] do
      %{harness: harness, name: name, home: Path.expand(home), domain: profile_domain}
    end
  end

  defp mapped(snapshot, harness, name) do
    case Domains.mapped_domain(snapshot, {harness, name}) do
      nil -> if name == "default" and Instances.work_default?(), do: :work
      domain -> domain
    end
  end

  defp home(:antigravity, _name), do: {:ok, Antigravity.home()}

  defp home(harness, name) do
    case Profiles.fetch(harness, name) do
      {:ok, %{home: home}} when is_binary(home) -> {:ok, home}
      _ -> :error
    end
  end

  ## Matching: each harness's sessions whose cwd is the repo's

  # `{hits, note}`: each hit a session file whose cwd the matcher accepts,
  # with its first timestamp read from its head; a note when an index this
  # host has could not be read.
  defp hits(:claude, scope, deadline) do
    hits =
      for profile <- scope.profiles.claude,
          file <- claude_files(profile, scope, deadline),
          not past?(deadline),
          %{} = hit <- [claude_hit(file, scope)],
          do: hit

    {hits, nil}
  end

  defp hits(:codex, scope, deadline) do
    scope.profiles.codex
    |> Enum.map(&codex_hits(&1, scope, deadline))
    |> merge_hits()
  end

  defp hits(:antigravity, scope, deadline) do
    scope.profiles.antigravity
    |> Enum.map(&agy_hits(&1, scope, deadline))
    |> merge_hits()
  end

  defp hits(:grok, scope, deadline) do
    hits = for profile <- scope.profiles.grok, hit <- grok_hits(profile, scope, deadline), do: hit
    {hits, nil}
  end

  defp merge_hits(results) do
    {Enum.flat_map(results, &elem(&1, 0)),
     results |> Enum.map(&elem(&1, 1)) |> Enum.reject(&is_nil/1) |> Enum.uniq() |> join_notes()}
  end

  defp join_notes([]), do: nil
  defp join_notes(notes), do: notes

  defp hit(profile, session_id, path, stat, cwd, first_at, extra \\ %{}) do
    Map.merge(
      %{
        harness: profile.harness,
        profile: profile,
        session_id: session_id,
        path: path,
        size: stat.size,
        mtime: stat.mtime,
        cwd: cwd,
        first_at: first_at,
        last_at: nil,
        multi_repo?: false
      },
      extra
    )
  end

  ### Claude

  defp claude_files(profile, scope, deadline) do
    projects = Path.join(profile.home, "projects")

    with :ok <- directory(profile.home),
         :ok <- directory(projects),
         {:ok, dirs} <- Disk.ls(projects, @disk) do
      for dir <- dirs,
          nominated?(dir, scope.encoded),
          directory(Path.join(projects, dir)) == :ok,
          {:ok, names} <- [Disk.ls(Path.join(projects, dir), @disk)],
          name <- names,
          not past?(deadline),
          session_file?(name),
          {:ok, %File.Stat{type: :regular} = stat} <-
            [Disk.lstat(Path.join([projects, dir, name]), @disk)],
          do: file(profile, Path.join(projects, dir), name, stat)
    else
      _ -> []
    end
  end

  defp file(profile, dir, name, stat) do
    %{
      profile: profile,
      path: Path.join(dir, name),
      session_id: Path.rootname(name, ".jsonl"),
      stat: stat
    }
  end

  defp claude_hit(file, scope) do
    with {:ok, head} <- read_at(file.path, 0, @head_bytes),
         cwd when is_binary(cwd) <- first_cwd(head),
         true <- accept?(Path.expand(cwd), scope, file.profile) do
      hit(file.profile, file.session_id, file.path, file.stat, cwd, first_time(:claude, head))
    else
      _ -> nil
    end
  end

  defp session_file?(name) do
    Path.extname(name) == ".jsonl" and Path.basename(name) == name and
      Regex.match?(@session_id, Path.rootname(name, ".jsonl"))
  end

  # A dir name only nominates a folder; its files' cwd decides.
  defp nominated?(dir, encoded),
    do: Enum.any?(encoded, &(dir == &1 or String.starts_with?(dir, &1 <> "-")))

  ### Codex

  defp codex_hits(profile, scope, deadline) do
    case codex_index(profile.home) do
      {:ok, rows} -> {codex_rows(rows, profile, scope, deadline), nil}
      :none -> {codex_walk(profile, scope, deadline), nil}
      :error -> {codex_walk(profile, scope, deadline), nil}
    end
  end

  # The newest `state_<n>.sqlite` in the home, read only.
  defp codex_index(home) do
    with :ok <- directory(home),
         {:ok, names} <- Disk.ls(home, @disk),
         [_ | _] = indexes <-
           for(
             name <- names,
             [_, n] <- [Regex.run(~r/\Astate_(\d+)\.sqlite\z/, name)],
             do: {String.to_integer(n), name}
           ),
         {_n, name} = Enum.max(indexes),
         {:ok, _stat} <- walk(home, [name]) do
      case sqlite_rows(
             Path.join(home, name),
             "SELECT id, cwd, rollout_path, updated_at_ms, source, archived, originator FROM threads"
           ) do
        {:ok, rows} -> {:ok, rows}
        {:error, _why} -> :error
      end
    else
      [] -> :none
      _ -> :none
    end
  end

  # Every thread row filtered here, never in SQL: a plain id, no subagent,
  # a cwd of the repo, a rollout inside the home's sessions walked with
  # lstat, and that rollout's own head naming an accepted cwd.
  defp codex_rows(rows, profile, scope, deadline) do
    for %{} = row <- rows,
        not past?(deadline),
        id = row["id"],
        is_binary(id) and Regex.match?(@session_id, id),
        not subagent?(row["source"]),
        cwd = row["cwd"],
        is_binary(cwd) and String.starts_with?(cwd, "/"),
        accept?(Path.expand(cwd), scope, profile),
        {:ok, path, stat} <- [codex_rollout(profile.home, row["rollout_path"])],
        {:ok, head} <- [read_at(path, 0, @head_bytes)],
        head_cwd = first_cwd(head),
        is_binary(head_cwd) and accept?(Path.expand(head_cwd), scope, profile),
        do: hit(profile, id, path, stat, cwd, first_time(:codex, head))
  end

  defp subagent?(source) when is_binary(source), do: String.contains?(source, "subagent")
  defp subagent?(%{} = source), do: Map.has_key?(source, "subagent")
  defp subagent?(_source), do: false

  # A rollout path from the index, trusted only once it sits under
  # `<home>/sessions` or `<home>/archived_sessions` and every step down to
  # it is a real directory and the file a regular one.
  defp codex_rollout(home, "/" <> _ = path) do
    with true <- Path.expand(path) == path and String.ends_with?(path, ".jsonl"),
         [top | _] = parts <- Path.split(Path.relative_to(path, home)),
         true <- top in ["sessions", "archived_sessions"] and inside?(path, home),
         {:ok, stat} <- walk(home, parts) do
      {:ok, path, stat}
    else
      _ -> :error
    end
  end

  defp codex_rollout(_home, _path), do: :error

  # With no index: the dated rollout folders newest first, then the
  # archived ones. Only the first 4 KiB of each is read to find its
  # session_meta line, and a subagent's rollout is left out.
  defp codex_walk(profile, scope, deadline) do
    home = profile.home

    dated =
      for year <- dirs_desc(Path.join(home, "sessions")),
          month <- dirs_desc(Path.join([home, "sessions", year])),
          day <- dirs_desc(Path.join([home, "sessions", year, month])),
          do: ["sessions", year, month, day]

    for parts <- dated ++ [["archived_sessions"]],
        :ok == directory(Path.join([home | parts])),
        {:ok, names} <- [Disk.ls(Path.join([home | parts]), @disk)],
        name <- Enum.sort(names, :desc),
        not past?(deadline),
        String.starts_with?(name, "rollout-") and String.ends_with?(name, ".jsonl"),
        {:ok, stat} <- [walk(home, parts ++ [name])],
        %{} = hit <- [codex_walk_hit(profile, scope, Path.join([home | parts] ++ [name]), stat)],
        do: hit
  end

  defp codex_walk_hit(profile, scope, path, stat) do
    with {:ok, head} <- read_at(path, 0, @meta_bytes),
         line = head |> :binary.split("\n") |> hd(),
         true <- Regex.match?(~r/"type"\s*:\s*"session_meta"/, line),
         false <- Regex.match?(~r/"source"\s*:\s*\{\s*"subagent"/, line),
         [_, id] <- Regex.run(~r/"id"\s*:\s*"([A-Za-z0-9-]+)"/, line),
         true <- Regex.match?(@session_id, id) and String.ends_with?(path, "-#{id}.jsonl"),
         cwd when is_binary(cwd) <- first_cwd(line),
         true <- accept?(Path.expand(cwd), scope, profile) do
      hit(profile, id, path, stat, cwd, first_time(:codex, head))
    else
      _ -> nil
    end
  end

  defp dirs_desc(dir) do
    with :ok <- directory(dir),
         {:ok, names} <- Disk.ls(dir, @disk) do
      names
      |> Enum.filter(&Regex.match?(~r/\A\d+\z/, &1))
      |> Enum.filter(&(directory(Path.join(dir, &1)) == :ok))
      |> Enum.sort(:desc)
    else
      _ -> []
    end
  end

  ### Antigravity

  @agy_query "SELECT conversation_id, workspace_uris, last_modified_time FROM conversation_summaries WHERE parent_conversation_id = '' AND workspace_uris != '' ORDER BY last_modified_time DESC"

  @agy_unreadable "Antigravity index unreadable"

  defp agy_hits(profile, scope, deadline) do
    home = profile.home
    db = Path.join([home, "antigravity-cli", "conversation_summaries.db"])

    case walk(home, ["antigravity-cli", "conversation_summaries.db"]) do
      {:ok, _stat} ->
        case sqlite_rows(db, @agy_query) do
          {:ok, rows} -> {agy_rows(rows, profile, scope, deadline), nil}
          {:error, _why} -> {[], @agy_unreadable}
        end

      :error ->
        case Disk.lstat(db, @disk) do
          {:error, :enoent} -> {[], nil}
          _other -> {[], @agy_unreadable}
        end
    end
  end

  defp agy_rows(rows, profile, scope, deadline) do
    for %{} = row <- rows,
        not past?(deadline),
        id = row["conversation_id"],
        is_binary(id) and Regex.match?(@session_id, id),
        {:ok, paths} <- [workspace_paths(row["workspace_uris"])],
        entries = Enum.map(paths, &Catalog.by_path/1),
        # One folder of the other domain refuses the whole conversation.
        not Enum.any?(entries, &(&1 != nil and &1.domain != scope.domain)),
        cwd = Enum.find(paths, &accept?(&1, scope, profile)),
        cwd != nil,
        {:ok, stat} <-
          [
            walk(profile.home, [
              "antigravity-cli",
              "brain",
              id,
              ".system_generated",
              "logs",
              "transcript_full.jsonl"
            ])
          ],
        path =
          Path.join([
            profile.home,
            "antigravity-cli",
            "brain",
            id,
            ".system_generated",
            "logs",
            "transcript_full.jsonl"
          ]),
        {:ok, head} <- [read_at(path, 0, @head_bytes)] do
      multi? = Enum.any?(entries, &(&1 != nil and &1.repo_key != scope.key))
      hit(profile, id, path, stat, cwd, first_time(:antigravity, head), %{multi_repo?: multi?})
    end
  end

  # A conversation's workspace folders: each a `file:` URI on this host
  # with an absolute path, else the whole conversation is refused.
  defp workspace_paths(json) when is_binary(json) do
    with {:ok, [_ | _] = uris} <- Jason.decode(json),
         true <- Enum.all?(uris, &is_binary/1) do
      uris
      |> Enum.reduce_while({:ok, []}, fn uri, {:ok, acc} ->
        case file_path(uri) do
          {:ok, path} -> {:cont, {:ok, [path | acc]}}
          :error -> {:halt, :error}
        end
      end)
      |> case do
        {:ok, paths} -> {:ok, paths |> Enum.reverse() |> Enum.uniq()}
        :error -> :error
      end
    else
      _ -> :error
    end
  end

  defp workspace_paths(_json), do: :error

  defp file_path(uri) do
    with %URI{scheme: "file", host: host, path: "/" <> _ = raw}
         when host in [nil, "", "localhost"] <-
           URI.parse(uri),
         {:ok, path} <- decode(raw),
         "/" <> _ <- path,
         false <- String.contains?(path, <<0>>) do
      {:ok, Path.expand(path)}
    else
      _ -> :error
    end
  end

  defp decode(text) do
    {:ok, URI.decode(text)}
  rescue
    ArgumentError -> :error
  end

  ### Grok

  defp grok_hits(profile, scope, deadline) do
    sessions = Path.join(profile.home, "sessions")

    with :ok <- directory(profile.home),
         :ok <- directory(sessions),
         {:ok, folders} <- Disk.ls(sessions, @disk) do
      for folder <- folders,
          not past?(deadline),
          {:ok, "/" <> _ = cwd} <- [decode(folder)],
          not String.contains?(cwd, <<0>>),
          accept?(Path.expand(cwd), scope, profile),
          directory(Path.join(sessions, folder)) == :ok,
          {:ok, ids} <- [Disk.ls(Path.join(sessions, folder), @disk)],
          id <- ids,
          Regex.match?(@session_id, id),
          {:ok, stat} <- [walk(profile.home, ["sessions", folder, id, "updates.jsonl"])],
          {:ok, summary} <- [grok_summary(Path.join([sessions, folder, id, "summary.json"]), cwd)],
          path = Path.join([sessions, folder, id, "updates.jsonl"]),
          {:ok, head} <- [read_at(path, 0, @head_bytes)] do
        first = summary_time(summary, "created_at") || first_time(:grok, head)
        hit(profile, id, path, stat, cwd, first, %{last_at: summary_time(summary, "updated_at")})
      end
    else
      _ -> []
    end
  end

  # The session's summary.json: none, or one whose `info.cwd` is the
  # folder's own; one that names another cwd refuses the session.
  defp grok_summary(path, cwd) do
    case Disk.lstat(path, @disk) do
      {:error, :enoent} ->
        {:ok, nil}

      {:ok, %File.Stat{type: :regular, size: size}} when size <= @summary_bytes ->
        with {:ok, bytes} <- read_at(path, 0, @summary_bytes),
             {:ok, %{} = summary} <- Jason.decode(bytes) do
          case get_in(summary, ["info", "cwd"]) do
            other when is_binary(other) ->
              if Path.expand(other) == Path.expand(cwd), do: {:ok, summary}, else: :error

            _ ->
              {:ok, summary}
          end
        else
          _ -> {:ok, nil}
        end

      _ ->
        :error
    end
  end

  defp summary_time(nil, _key), do: nil

  defp summary_time(summary, key),
    do: any_time(get_in(summary, ["info", key]) || summary[key])

  defp any_time(text) when is_binary(text), do: time(text)
  defp any_time(n) when is_integer(n) and n > 100_000_000_000, do: unix(n, :millisecond)
  defp any_time(n) when is_integer(n) and n > 0, do: unix(n, :second)
  defp any_time(_value), do: nil

  defp unix(n, unit) do
    case DateTime.from_unix(n, unit) do
      {:ok, at} -> at
      _ -> nil
    end
  end

  ### Read-only SQLite

  # Another tool's index, opened read only through a URI, so this read
  # never writes it, checkpoints its WAL or removes its -wal and -shm:
  # `mode=ro` while both exist, `mode=ro&immutable=1` only with no -wal.
  defp sqlite_rows(db, query) do
    args = ["-batch", "-json", "-cmd", ".timeout 1000", sqlite_uri(db), query]
    opts = [timeout: to_timeout(second: 5), max_bytes: @index_bytes, stderr_to_stdout: true]

    case Cmd.run_leaf(sqlite3(), args, opts) do
      {:ok, {"", 0}} ->
        {:ok, []}

      {:ok, {out, 0}} ->
        case Jason.decode(out) do
          {:ok, rows} when is_list(rows) -> {:ok, rows}
          _ -> {:error, :not_json}
        end

      {:ok, {_out, _status}} ->
        {:error, :sqlite}

      {:error, why} ->
        {:error, why}
    end
  end

  @doc false
  # The read-only URI for `db`, as `sqlite_rows/2` opens it.
  def sqlite_uri(db) do
    encoded = URI.encode(db, &(URI.char_unreserved?(&1) or &1 == ?/))

    if File.exists?(db <> "-wal"),
      do: "file:#{encoded}?mode=ro",
      else: "file:#{encoded}?mode=ro&immutable=1"
  end

  defp sqlite3,
    do: Ontic.Env.get(Antigravity, []) |> Keyword.get(:sqlite3, "sqlite3")

  ## Paths

  # Every step from `home` down is a real directory, and the last a
  # regular file: `{:ok, stat}`, else `:error`.
  defp walk(home, parts) do
    {dirs, [name]} = Enum.split(parts, -1)

    with true <- Enum.all?(parts, &plain_part?/1),
         :ok <- directory(home),
         {:ok, dir} <-
           Enum.reduce_while(dirs, {:ok, home}, fn part, {:ok, at} ->
             next = Path.join(at, part)
             if directory(next) == :ok, do: {:cont, {:ok, next}}, else: {:halt, :error}
           end),
         {:ok, %File.Stat{type: :regular} = stat} <- Disk.lstat(Path.join(dir, name), @disk) do
      {:ok, stat}
    else
      _ -> :error
    end
  end

  defp plain_part?(part),
    do: part not in ["", ".", ".."] and not String.contains?(part, ["/", <<0>>])

  defp directory(path) do
    case Disk.lstat(path, @disk) do
      {:ok, %File.Stat{type: :directory}} -> :ok
      _ -> :error
    end
  end

  ## Reading a file's metadata

  defp past?(:infinity), do: false
  defp past?(deadline), do: System.monotonic_time(:millisecond) > deadline

  defp describe_all(hits, deadline) do
    Enum.reduce_while(hits, {[], false}, fn hit, {acc, _cut} ->
      if past?(deadline) do
        {:halt, {acc, true}}
      else
        {:cont, {[describe(hit) | acc], false}}
      end
    end)
    |> then(fn {acc, cut} -> {Enum.reverse(acc), cut} end)
  end

  defp describe(hit) do
    last_at =
      hit.last_at ||
        case read_at(hit.path, max(hit.size - @head_bytes, 0), @head_bytes) do
          {:ok, tail} -> last_time(hit.harness, tail)
          _ -> nil
        end

    %{
      host: Instances.name(),
      harness: hit.harness,
      profile: hit.profile.name,
      profile_domain: hit.profile.domain,
      session_id: hit.session_id,
      cwd: hit.cwd,
      worktree: Path.basename(hit.cwd),
      first_at: hit.first_at,
      last_at: last_at || hit.first_at,
      size: hit.size,
      modified_at: DateTime.from_unix!(hit.mtime),
      multi_repo?: hit.multi_repo?
    }
  end

  defp read_at(path, at, bytes) do
    with {:ok, io} <- :file.open(path, [:read, :raw, :binary]) do
      try do
        case :file.pread(io, at, bytes) do
          {:ok, data} -> {:ok, data}
          :eof -> {:ok, ""}
          error -> error
        end
      after
        :file.close(io)
      end
    end
  end

  defp first_cwd(head) do
    with [_, escaped] <- Regex.run(~r/"cwd"\s*:\s*"((?:[^"\\]|\\.)*)"/, head),
         {:ok, cwd} <- Jason.decode(~s("#{escaped}")) do
      cwd
    else
      _ -> nil
    end
  end

  # Claude and Codex stamp each line `"timestamp"` in ISO 8601,
  # Antigravity `"created_at"`, and Grok `agentTimestampMs` or a
  # `"timestamp"` in Unix seconds.
  @iso ~r/"timestamp"\s*:\s*"([0-9T:.+\-Z]+)"/
  @agy ~r/"created_at"\s*:\s*"([0-9T:.+\-Z]+)"/
  @grok ~r/"(?:agentTimestampMs|timestamp)"\s*:\s*(\d+)/

  defp first_time(harness, head) do
    case Regex.run(pattern(harness), head) do
      [_, ts] -> stamp(harness, ts)
      _ -> nil
    end
  end

  defp last_time(harness, tail) do
    case Regex.scan(pattern(harness), tail) do
      [] -> nil
      found -> found |> List.last() |> List.last() |> then(&stamp(harness, &1))
    end
  end

  defp pattern(:antigravity), do: @agy
  defp pattern(:grok), do: @grok
  defp pattern(_harness), do: @iso

  defp stamp(:grok, digits), do: any_time(String.to_integer(digits))
  defp stamp(_harness, ts), do: time(ts)

  defp time(ts) do
    case DateTime.from_iso8601(ts) do
      {:ok, at, _offset} -> at
      _ -> nil
    end
  end

  # A cwd is the repo's when it is a root or inside one, a worker's
  # worktree, or the catalog maps it to this repo, and never when the
  # catalog maps it to another repo or it lies under Ontic's state. A
  # personal profile's session joins a work repo only through its roots.
  defp accept?(cwd, scope, profile) do
    other = Catalog.by_path(cwd)

    cond do
      inside?(cwd, scope.state) -> false
      other != nil and other.repo_key != scope.key -> false
      Enum.any?(scope.roots, &inside?(cwd, &1)) -> true
      Enum.any?(scope.workers, &inside?(cwd, &1)) -> true
      other != nil and profile.domain == scope.domain -> true
      true -> false
    end
  end

  defp inside?(path, root), do: path == root or String.starts_with?(path, root <> "/")

  defp split_ontic([]), do: {0, []}

  defp split_ontic(sessions) do
    ids = Enum.map(sessions, & &1.session_id)

    ours =
      Repo.all(
        from s in Session, where: s.harness_session_id in ^ids, select: s.harness_session_id
      )
      |> MapSet.new()

    {kept, dropped} = Enum.split_with(sessions, &(not MapSet.member?(ours, &1.session_id)))
    {length(dropped), kept}
  end

  defp flags(session, domain, now) do
    live? = DateTime.diff(now, session.modified_at, :second) < @live_s
    over_cap? = session.size > @size_cap
    recent? = DateTime.diff(now, session.last_at || session.modified_at, :day) <= @recent_days

    Map.merge(session, %{
      live?: live?,
      over_cap?: over_cap?,
      recent?: recent?,
      checked?:
        recent? and not live? and not over_cap? and not session.multi_repo? and
          session.profile_domain == domain
    })
  end

  ## On the importing host

  @doc """
  Adds `import_state` and `imported_bytes` to each session for `project`.
  The archive's parts of each `{host, harness, profile, session_id}`, its
  base file and any tail parts (`Ontic.Archive.parse_session_span/1`),
  fold in offset order into the bytes they cover from 0
  (`Ontic.Backfill.Tail.covered/1`): `imported_bytes`. The state is
  `:new` with none, `{:grew, bytes}` when the session is larger than what
  they cover, else `:imported`. Only a new session stays pre-selected; a
  grown one can be picked, and its import reads only the new part.
  """
  @spec import_state(Project.t(), [map()]) :: [map()]
  def import_state(%Project{id: id}, sessions) do
    covered =
      Repo.all(from f in ArchiveFile, where: f.project_id == ^id, select: {f.name, f.size})
      |> Enum.flat_map(fn {name, size} ->
        case Archive.parse_session_span(name) do
          nil -> []
          {host, harness, profile, sid, offset} -> [{{host, harness, profile, sid}, offset, size}]
        end
      end)
      |> Enum.group_by(&elem(&1, 0), fn {_key, offset, size} ->
        %{offset: offset, size: size || 0}
      end)
      |> Map.new(fn {key, parts} -> {key, Tail.covered(parts)} end)

    for session <- sessions do
      harness = Map.get(session, :harness) || :claude
      bytes = covered[{session.host, harness, session.profile, session.session_id}]

      state =
        cond do
          bytes == nil -> :new
          session.size > bytes -> {:grew, session.size - bytes}
          true -> :imported
        end

      session
      |> Map.merge(%{import_state: state, imported_bytes: bytes || 0})
      |> Map.update!(:checked?, &(&1 and state == :new))
    end
  end

  ## JSON for the peer route

  @doc "A scan result as the peer route answers it."
  @spec to_json(map()) :: map()
  def to_json(result) do
    %{
      "host" => result.host,
      "status" => Atom.to_string(result.status),
      "skipped_ontic_sessions" => result.skipped_ontic_sessions,
      "truncated" => result.truncated,
      "notes" => Map.get(result, :notes, []),
      "sessions" =>
        Enum.map(result.sessions, fn s ->
          %{
            "host" => s.host,
            "harness" => Atom.to_string(s.harness),
            "profile" => s.profile,
            "profile_domain" => Atom.to_string(s.profile_domain),
            "session_id" => s.session_id,
            "cwd" => s.cwd,
            "worktree" => s.worktree,
            "first_at" => iso(s.first_at),
            "last_at" => iso(s.last_at),
            "modified_at" => iso(s.modified_at),
            "size" => s.size,
            "live" => s.live?,
            "over_cap" => s.over_cap?,
            "recent" => s.recent?,
            "multi_repo" => s.multi_repo?,
            "checked" => s.checked?
          }
        end)
    }
  end

  @statuses ~w(ok repo_not_on_host no_remote_key domain_mismatch)

  @doc """
  A peer's scan result read back. A session with a bad name or a harness
  this host does not know is dropped; one with no harness, from a peer
  before BF3, is a Claude session.
  """
  @spec from_json(map()) :: map()
  def from_json(json) do
    status =
      if json["status"] in @statuses, do: String.to_existing_atom(json["status"]), else: :ok

    %{
      host: json["host"],
      status: status,
      skipped_ontic_sessions: json["skipped_ontic_sessions"] || 0,
      truncated: json["truncated"] == true,
      notes: json["notes"] |> List.wrap() |> Enum.filter(&is_binary/1),
      sessions:
        json["sessions"]
        |> List.wrap()
        |> Enum.map(&session_from_json/1)
        |> Enum.filter(&Archive.valid_session?/1)
    }
  end

  defp session_from_json(%{} = s) do
    %{
      host: s["host"],
      harness: Archive.harness(s["harness"] || "claude"),
      profile: s["profile"],
      profile_domain: if(s["profile_domain"] == "personal", do: :personal, else: :work),
      session_id: s["session_id"],
      cwd: s["cwd"],
      worktree: s["worktree"],
      first_at: parse(s["first_at"]),
      last_at: parse(s["last_at"]),
      modified_at: parse(s["modified_at"]),
      size: if(is_integer(s["size"]), do: s["size"], else: 0),
      live?: s["live"] == true,
      over_cap?: s["over_cap"] == true,
      recent?: s["recent"] == true,
      multi_repo?: s["multi_repo"] == true,
      checked?: s["checked"] == true and s["multi_repo"] != true
    }
  end

  defp session_from_json(_s), do: nil

  defp iso(nil), do: nil
  defp iso(at), do: DateTime.to_iso8601(at)

  defp parse(nil), do: nil
  defp parse(text) when is_binary(text), do: time(text)
  defp parse(_other), do: nil
end
