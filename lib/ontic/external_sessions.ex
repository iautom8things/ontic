defmodule Ontic.ExternalSessions do
  @moduledoc """
  Fast discovery and manual inspection of external CLI transcripts across
  Claude (`.claude/projects/*/*.jsonl`), Codex (`.codex/sessions/**/*.jsonl`
  and `archived_sessions/`), Antigravity (`antigravity-cli/conversations/*.db`
  and `antigravity-cli/brain/*/transcript_full.jsonl`), and Grok
  (`sessions/<cwd>/<id>/updates.jsonl`) — plus standalone transcript files
  anywhere on disk (outside protected credential directories).

  Unlike repo-scoped backfill (`Ontic.Backfill.SessionDiscovery`), this module:

    * requires **no** git remote or repo catalog membership;
    * never hides recently active sessions (exposes `live?: boolean()` instead);
    * supports manual file path or session/conversation ID lookup (`inspect_source/2`
      and `find_manual/2`);
    * reads only bounded head/tail metadata plus cached `OffsetIndex` prompt
      counts (never copying multi-MB files).
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Domains, Instances, Paths, Projects, Repo}
  alias Ontic.Harness.ACP.AgyStore
  alias Ontic.Harness.Antigravity
  alias Ontic.Harness.History.OffsetIndex
  alias Ontic.Ops.{Cmd, Disk}
  alias Ontic.Projects.Project
  alias Ontic.Repos.Catalog
  alias Ontic.Runtime.Profiles
  alias Ontic.Sessions.Session
  alias Ontic.Threads.Thread

  @harnesses [:claude, :codex, :antigravity, :grok]
  @head_bytes 64 * 1024
  @meta_bytes 8 * 1024
  @disk [timeout: 1_000]
  @default_limit 50
  @default_budget_ms 1_500
  @default_live_s 120
  @snippet_max 160
  @turn_count_size_cap 32 * 1024 * 1024
  @context_block ~r/<ontic-context>.*?(<\/ontic-context>\n*|\z)/s
  @additional_meta ~r/\s*<ADDITIONAL_METADATA>.*?<\/ADDITIONAL_METADATA>\s*\z/s
  @plain_id ~r/\A[A-Za-z0-9][A-Za-z0-9_-]{1,127}\z/

  @codex_injected [
    "# AGENTS.md instructions",
    "<environment_context>",
    "<codex_internal_context",
    "<user_instructions>",
    "<permissions instructions>",
    "<app-context>",
    "<collaboration_mode>",
    "<turn_aborted>"
  ]

  @forbidden_segments [
    "/.config/ontic/",
    "/.config/mcpd/",
    "/.ssh/",
    "/.aws/",
    "/.gnupg/"
  ]

  @type entry :: %{
          harness: :claude | :codex | :antigravity | :grok,
          profile: String.t(),
          profile_home: Path.t() | nil,
          domain: :work | :personal,
          session_id: String.t(),
          path: Path.t(),
          fallback_path: Path.t() | nil,
          cwd: Path.t() | nil,
          first_prompt: String.t() | nil,
          turn_count: non_neg_integer() | nil,
          size_bytes: non_neg_integer(),
          started_at: DateTime.t() | nil,
          modified_at: DateTime.t(),
          live?: boolean(),
          resumable?: boolean(),
          project_guess: map() | nil,
          repo_guess: map() | nil,
          already_imported_thread_id: String.t() | nil,
          already_imported_thread_slug: String.t() | nil,
          already_imported_path: String.t() | nil,
          already_imported_session_id: String.t() | nil
        }

  @doc """
  Discovers external CLI sessions across Claude, Codex, Antigravity, and Grok
  stores on this host, sorted newest first.

  Options:
    * `:harnesses` — subset of `[:claude, :codex, :antigravity, :grok]`
    * `:domain` — `:work | :personal | nil` (work-only hosts enforce `:work`)
    * `:project_id` — optional project id to filter/boost matching repo/cwd
    * `:query` — optional case-insensitive substring filter over prompt/cwd/id/project
    * `:limit` — max results to return (default `#{@default_limit}`)
    * `:budget_ms` — wall-clock budget in ms (default `#{@default_budget_ms}`)
    * `:live_window_s` — seconds threshold for `live?: true` badge (default `#{@default_live_s}`)
    * `:count_turns` — whether to populate `:turn_count` via `OffsetIndex` (default `true`)
    * `:include_ontic` — include sessions originally created by Ontic (default `false`)
    * `:known` — only logins whose domain is known (`Ontic.Domains.known?/1`, default `false`)
    * `:keep` — optional function that says of an entry whether it belongs in the list
    * `:roots` — optional map `%{harness => [%{name:, home:, domain:}]}` (for testing)
  """
  @spec discover(keyword()) :: {:ok, [entry()]}
  def discover(opts \\ []) do
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    deadline = now_ms() + Keyword.get(opts, :budget_ms, @default_budget_ms)
    harnesses = Keyword.get(opts, :harnesses, @harnesses) |> Enum.filter(&(&1 in @harnesses))
    domain_filter = effective_domain_filter(Keyword.get(opts, :domain))
    limit = Keyword.get(opts, :limit, @default_limit)
    live_s = Keyword.get(opts, :live_window_s, @default_live_s)
    count_turns? = Keyword.get(opts, :count_turns, true)
    include_ontic? = Keyword.get(opts, :include_ontic, false)
    query = opts[:query] |> normalize_query()

    roots_by_harness = resolve_roots(harnesses, domain_filter, opts)
    existing_index = existing_sessions_index()
    projects = load_projects(domain_filter)

    raw_candidates =
      harnesses
      |> Enum.flat_map(fn harness ->
        roots = Map.get(roots_by_harness, harness, [])
        scan_harness(harness, roots, deadline, now, live_s)
      end)
      |> Enum.uniq_by(&{&1.harness, &1.session_id, &1.path})
      |> Enum.reject(fn cand ->
        not include_ontic? and native_ontic_session?(existing_index, cand)
      end)
      |> Enum.sort_by(& &1.modified_at, {:desc, DateTime})

    keep = Keyword.get(opts, :keep, fn _entry -> true end)

    # Describe slightly more than limit if a filter is active so
    # filtering still returns a full page within budget.
    narrowed? = query != nil or opts[:project_id] != nil or opts[:keep] != nil
    describe_cap = if narrowed?, do: limit * 4, else: limit

    entries =
      raw_candidates
      |> Enum.take(describe_cap)
      |> Enum.reduce_while([], fn cand, acc ->
        if length(acc) >= limit do
          {:halt, acc}
        else
          entry =
            describe_candidate(cand, existing_index, projects, count_turns?, deadline)

          if matches_filters?(entry, domain_filter, opts[:project_id], query) and keep.(entry) do
            {:cont, [entry | acc]}
          else
            {:cont, acc}
          end
        end
      end)
      |> Enum.reverse()
      |> Enum.take(limit)

    {:ok, entries}
  end

  @doc """
  Inspects a manually supplied transcript file path OR conversation/session ID
  and returns `{:ok, entry}` with the exact same metadata map as `discover/1`,
  or `{:error, reason}`.

  Accepts:
    * an absolute or `~`-prefixed file path to any `.jsonl` or `.db` transcript
      outside forbidden credential directories;
    * a plain session/conversation ID (looked up across all configured harness
      homes and default `.claude`, `.codex`, `.gemini`, `.grok` roots under `Ontic.Paths.home/0`).
  """
  @spec inspect_source(String.t(), keyword()) :: {:ok, entry()} | {:error, term()}
  def inspect_source(path_or_id, opts \\ [])

  def inspect_source(input, opts) when is_binary(input) do
    trimmed = String.trim(input)

    cond do
      trimmed == "" ->
        {:error, :empty_input}

      looks_like_path?(trimmed) ->
        inspect_file_path(trimmed, opts)

      Regex.match?(@plain_id, trimmed) ->
        find_by_id(trimmed, opts)

      true ->
        {:error, :invalid_input}
    end
  end

  def inspect_source(_other, _opts), do: {:error, :invalid_input}

  @doc """
  Every folder on this machine where `harness` keeps conversations, one for each login. `domain`
  is nil when Ontic does not know that of the login (`Ontic.Domains.known?/1`).
  """
  @spec homes(atom()) :: [%{home: Path.t(), domain: :work | :personal | nil}]
  def homes(harness) do
    for root <- [harness] |> resolve_roots(nil, []) |> Map.fetch!(harness),
        do: %{home: root.home, domain: if(known?(harness, root), do: root.domain)}
  end

  @doc "Alias for `inspect_source/2` for manual file path or conversation/session ID lookup."
  @spec find_manual(String.t(), keyword()) :: {:ok, entry()} | {:error, term()}
  def find_manual(path_or_id, opts \\ []), do: inspect_source(path_or_id, opts)

  @doc "Validates whether `path` is a safe, readable external transcript path."
  @spec valid_external_path?(Path.t()) :: boolean()
  def valid_external_path?(path) when is_binary(path) do
    match?({:ok, _}, validate_external_path(path))
  end

  def valid_external_path?(_), do: false

  ## Manual path and ID inspection

  defp looks_like_path?("/" <> _), do: true

  defp looks_like_path?(text) do
    String.contains?(text, "/") or String.ends_with?(text, [".jsonl", ".db"])
  end

  defp inspect_file_path(raw_path, opts) do
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    live_s = Keyword.get(opts, :live_window_s, @default_live_s)
    domain_filter = effective_domain_filter(Keyword.get(opts, :domain))

    with {:ok, path} <- validate_external_path(raw_path),
         {:ok, %File.Stat{type: :regular, size: size, mtime: mtime}} <-
           File.stat(path, time: :posix),
         {:ok, {harness, head_meta}} <- detect_harness_and_head(path) do
      roots = resolve_roots([harness], nil, opts) |> Map.get(harness, [])
      matched_root = Enum.find(roots, &inside?(path, &1.home))

      profile_home = matched_root && matched_root.home
      profile = (matched_root && matched_root.name) || default_profile_for(harness, domain_filter)

      domain =
        (matched_root && matched_root.domain) || infer_domain(harness, profile, domain_filter)

      if domain_filter == :work and domain == :personal and Instances.local_domains() == [:work] do
        {:error, :domain_refused}
      else
        session_id = extract_session_id(harness, path, head_meta)
        modified_at = posix_to_dt(mtime)

        fallback =
          if harness == :antigravity and String.ends_with?(path, ".db") and profile_home,
            do: AgyStore.transcript_jsonl_path(profile_home, session_id)

        cand = %{
          harness: harness,
          profile: profile,
          profile_home: profile_home,
          domain: domain,
          session_id: session_id,
          path: path,
          fallback_path: fallback,
          cwd: head_meta.cwd,
          first_prompt: head_meta.first_prompt,
          started_at: head_meta.started_at,
          size_bytes: size,
          modified_at: modified_at,
          live?: live_file?(harness, path, modified_at, now, live_s),
          resumable?: profile_home != nil and Regex.match?(@plain_id, session_id)
        }

        existing = existing_sessions_index()
        projects = load_projects(domain_filter)
        deadline = now_ms() + Keyword.get(opts, :budget_ms, @default_budget_ms)
        count_turns? = Keyword.get(opts, :count_turns, true)
        {:ok, describe_candidate(cand, existing, projects, count_turns?, deadline)}
      end
    end
  end

  defp find_by_id(id, opts) do
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    live_s = Keyword.get(opts, :live_window_s, @default_live_s)
    domain_filter = effective_domain_filter(Keyword.get(opts, :domain))
    harnesses = Keyword.get(opts, :harnesses, @harnesses) |> Enum.filter(&(&1 in @harnesses))
    roots_by_harness = resolve_roots(harnesses, domain_filter, opts)

    found =
      Enum.find_value(harnesses, fn harness ->
        roots = Map.get(roots_by_harness, harness, [])
        find_id_in_harness(harness, roots, id, now, live_s)
      end)

    case found do
      nil ->
        {:error, :not_found}

      cand ->
        existing = existing_sessions_index()
        projects = load_projects(domain_filter)
        deadline = now_ms() + Keyword.get(opts, :budget_ms, @default_budget_ms)
        count_turns? = Keyword.get(opts, :count_turns, true)
        {:ok, describe_candidate(cand, existing, projects, count_turns?, deadline)}
    end
  end

  defp find_id_in_harness(:claude, roots, id, now, live_s) do
    Enum.find_value(roots, fn root ->
      pattern = Path.join([root.home, "projects", "*", id <> ".jsonl"])

      case Path.wildcard(pattern) |> Enum.find(&File.regular?/1) do
        nil ->
          nil

        path ->
          case File.stat(path, time: :posix) do
            {:ok, stat} ->
              build_candidate(:claude, root, id, path, nil, stat, now, live_s)

            _ ->
              nil
          end
      end
    end)
  end

  defp find_id_in_harness(:codex, roots, id, now, live_s) do
    Enum.find_value(roots, fn root ->
      patterns = [
        Path.join([root.home, "sessions", "**", "rollout-*-#{id}.jsonl"]),
        Path.join([root.home, "archived_sessions", "rollout-*-#{id}.jsonl"])
      ]

      path =
        Enum.find_value(patterns, fn pat ->
          Path.wildcard(pat) |> Enum.find(&File.regular?/1)
        end)

      with path when is_binary(path) <- path,
           {:ok, stat} <- File.stat(path, time: :posix) do
        build_candidate(:codex, root, id, path, nil, stat, now, live_s)
      else
        _ -> nil
      end
    end)
  end

  defp find_id_in_harness(:antigravity, roots, id, now, live_s) do
    Enum.find_value(roots, fn root ->
      db = AgyStore.path(root.home, id)
      jsonl = AgyStore.transcript_jsonl_path(root.home, id)

      cond do
        File.regular?(db) ->
          with {:ok, stat} <- File.stat(db, time: :posix) do
            build_candidate(:antigravity, root, id, db, jsonl, stat, now, live_s)
          else
            _ -> nil
          end

        is_binary(jsonl) and File.regular?(jsonl) ->
          with {:ok, stat} <- File.stat(jsonl, time: :posix) do
            build_candidate(:antigravity, root, id, jsonl, nil, stat, now, live_s)
          else
            _ -> nil
          end

        true ->
          nil
      end
    end)
  end

  defp find_id_in_harness(:grok, roots, id, now, live_s) do
    Enum.find_value(roots, fn root ->
      pattern = Path.join([root.home, "sessions", "*", id, "updates.jsonl"])

      with path when is_binary(path) <- Path.wildcard(pattern) |> Enum.find(&File.regular?/1),
           {:ok, stat} <- File.stat(path, time: :posix) do
        cwd = decode_grok_folder(path)
        build_candidate(:grok, root, id, path, nil, stat, now, live_s, %{cwd: cwd})
      else
        _ -> nil
      end
    end)
  end

  defp validate_external_path(raw) when is_binary(raw) do
    cond do
      String.contains?(raw, <<0>>) ->
        {:error, :invalid_path}

      true ->
        expanded =
          case if(raw != "~", do: Paths.expand_home(raw, Paths.home()), else: raw) do
            "/" <> _ = abs -> Path.expand(abs)
            _ -> :relative
          end

        cond do
          expanded == :relative ->
            {:error, :invalid_path}

          Path.extname(expanded) not in [".jsonl", ".db"] ->
            {:error, :unsupported_extension}

          Path.basename(expanded) == "auth.json" ->
            {:error, :forbidden_path}

          Enum.any?(@forbidden_segments, &String.contains?(expanded, &1)) ->
            {:error, :forbidden_path}

          not File.regular?(expanded) ->
            {:error, :not_found}

          true ->
            {:ok, expanded}
        end
    end
  end

  ## Harness root resolution

  defp effective_domain_filter(requested) do
    if Instances.local_domains() == [:work], do: :work, else: requested
  end

  defp resolve_roots(harnesses, domain_filter, opts) do
    case opts[:roots] do
      %{} = custom ->
        Map.new(harnesses, fn h ->
          roots =
            custom
            |> Map.get(h, [])
            |> Enum.filter(&root_allowed?(&1, domain_filter))

          {h, roots}
        end)

      _ ->
        snapshot = Domains.snapshot(nil)

        Map.new(harnesses, fn harness ->
          roots = harness_roots(harness, snapshot, domain_filter)
          {harness, if(opts[:known], do: Enum.filter(roots, &known?(harness, &1)), else: roots)}
        end)
    end
  end

  defp known?(harness, root), do: Domains.known?({harness, root.name})

  defp harness_roots(:antigravity, snapshot, domain_filter) do
    home = Path.expand(Antigravity.home())
    domain = mapped_domain(snapshot, :antigravity, "default") || default_fallback_domain()
    root = %{name: "default", home: home, domain: domain}
    if root_allowed?(root, domain_filter) and File.dir?(home), do: [root], else: []
  end

  defp harness_roots(harness, snapshot, domain_filter) do
    profile_roots =
      for name <- Profiles.list(harness),
          {:ok, %{home: "/" <> _ = home}} <- [Profiles.fetch(harness, name)] do
        domain = mapped_domain(snapshot, harness, name) || infer_domain(harness, name, nil)
        %{name: name, home: Path.expand(home), domain: domain}
      end

    default_home = default_cli_home(harness)

    all_roots =
      if default_home != nil and File.dir?(default_home) and
           not Enum.any?(profile_roots, &(&1.home == default_home)) do
        domain = mapped_domain(snapshot, harness, "default") || default_fallback_domain()
        profile_roots ++ [%{name: "default", home: default_home, domain: domain}]
      else
        profile_roots
      end

    all_roots
    |> Enum.uniq_by(& &1.home)
    |> Enum.filter(&(root_allowed?(&1, domain_filter) and File.dir?(&1.home)))
  end

  defp default_cli_home(:claude), do: Path.join(cli_home(), ".claude") |> Path.expand()
  defp default_cli_home(:codex), do: Path.join(cli_home(), ".codex") |> Path.expand()
  defp default_cli_home(:grok), do: Path.join(cli_home(), ".grok") |> Path.expand()
  defp default_cli_home(_), do: nil

  # A test has a home of its own, so that it reads no session of who runs it.
  defp cli_home, do: Ontic.Env.get(__MODULE__, [])[:home] || Paths.home()

  defp mapped_domain(snapshot, harness, name) do
    case Domains.mapped_domain(snapshot, {harness, name}) do
      nil -> if name == "default" and Instances.work_default?(), do: :work
      domain -> domain
    end
  end

  defp default_fallback_domain do
    if Instances.local_domains() == [:work] or Instances.work_default?(),
      do: :work,
      else: :personal
  end

  defp root_allowed?(_root, nil), do: true
  defp root_allowed?(%{domain: domain}, filter), do: domain == filter

  defp default_profile_for(harness, domain_filter) do
    snapshot = Domains.snapshot(nil)
    profiles = Profiles.list(harness)

    Enum.find(profiles, fn name ->
      d = mapped_domain(snapshot, harness, name)
      domain_filter == nil or d == domain_filter
    end) || List.first(profiles) || "default"
  end

  defp infer_domain(harness, profile, domain_filter) do
    Domains.domain_of({harness, profile}) || domain_filter || default_fallback_domain()
  end

  ## Per-harness fast discovery

  defp scan_harness(:claude, roots, deadline, now, live_s) do
    for root <- roots,
        not past?(deadline),
        projects_dir = Path.join(root.home, "projects"),
        File.dir?(projects_dir),
        {:ok, dirs} <- [Disk.ls(projects_dir, @disk)],
        dir <- dirs,
        not past?(deadline),
        folder = Path.join(projects_dir, dir),
        File.dir?(folder),
        {:ok, names} <- [Disk.ls(folder, @disk)],
        name <- names,
        not past?(deadline),
        String.ends_with?(name, ".jsonl"),
        id = Path.rootname(name, ".jsonl"),
        Regex.match?(@plain_id, id),
        path = Path.join(folder, name),
        {:ok, %File.Stat{type: :regular} = stat} <- [Disk.lstat(path, @disk)] do
      build_candidate(:claude, root, id, path, nil, stat, now, live_s)
    end
  end

  defp scan_harness(:codex, roots, deadline, now, live_s) do
    for root <- roots,
        not past?(deadline),
        cand <- scan_codex_root(root, deadline, now, live_s) do
      cand
    end
  end

  defp scan_harness(:antigravity, roots, deadline, now, live_s) do
    for root <- roots,
        not past?(deadline),
        cand <- scan_agy_root(root, deadline, now, live_s) do
      cand
    end
  end

  defp scan_harness(:grok, roots, deadline, now, live_s) do
    for root <- roots,
        not past?(deadline),
        sessions_dir = Path.join(root.home, "sessions"),
        File.dir?(sessions_dir),
        {:ok, folders} <- [Disk.ls(sessions_dir, @disk)],
        folder <- folders,
        not past?(deadline),
        folder_path = Path.join(sessions_dir, folder),
        File.dir?(folder_path),
        {:ok, ids} <- [Disk.ls(folder_path, @disk)],
        id <- ids,
        not past?(deadline),
        Regex.match?(@plain_id, id),
        path = Path.join([folder_path, id, "updates.jsonl"]),
        {:ok, %File.Stat{type: :regular} = stat} <- [Disk.lstat(path, @disk)] do
      cwd = decode_uri_path(folder)
      build_candidate(:grok, root, id, path, nil, stat, now, live_s, %{cwd: cwd})
    end
  end

  defp scan_codex_root(root, deadline, now, live_s) do
    case codex_index_rows(root.home) do
      {:ok, rows} ->
        for %{} = row <- rows,
            not past?(deadline),
            id = row["id"],
            is_binary(id) and Regex.match?(@plain_id, id),
            not codex_subagent?(row["source"]),
            path = row["rollout_path"],
            is_binary(path) and inside?(path, root.home),
            {:ok, %File.Stat{type: :regular} = stat} <- [Disk.lstat(path, @disk)] do
          build_candidate(:codex, root, id, path, nil, stat, now, live_s, %{cwd: row["cwd"]})
        end

      :none ->
        walk_codex_sessions(root, deadline, now, live_s)
    end
  end

  defp codex_index_rows(home) do
    with {:ok, names} <- Disk.ls(home, @disk),
         [_ | _] = indexes <-
           for(
             name <- names,
             [_, n] <- [Regex.run(~r/\Astate_(\d+)\.sqlite\z/, name)],
             do: {String.to_integer(n), name}
           ),
         {_n, name} = Enum.max(indexes),
         db = Path.join(home, name),
         true <- File.regular?(db),
         {:ok, rows} <-
           sqlite_ro_rows(
             db,
             "SELECT id, cwd, rollout_path, updated_at_ms, source FROM threads ORDER BY updated_at_ms DESC LIMIT 400"
           ) do
      {:ok, rows}
    else
      _ -> :none
    end
  end

  defp walk_codex_sessions(root, deadline, now, live_s) do
    sessions_dir = Path.join(root.home, "sessions")
    archived_dir = Path.join(root.home, "archived_sessions")

    dated_dirs =
      for year <- numeric_dirs_desc(sessions_dir),
          month <- numeric_dirs_desc(Path.join(sessions_dir, year)),
          day <- numeric_dirs_desc(Path.join([sessions_dir, year, month])) do
        Path.join([sessions_dir, year, month, day])
      end

    dirs =
      dated_dirs ++
        if(File.dir?(sessions_dir), do: [sessions_dir], else: []) ++
        if(File.dir?(archived_dir), do: [archived_dir], else: [])

    for dir <- Enum.uniq(dirs),
        not past?(deadline),
        {:ok, names} <- [Disk.ls(dir, @disk)],
        name <- Enum.sort(names, :desc),
        not past?(deadline),
        String.starts_with?(name, "rollout-") and String.ends_with?(name, ".jsonl"),
        path = Path.join(dir, name),
        {:ok, %File.Stat{type: :regular} = stat} <- [Disk.lstat(path, @disk)],
        {:ok, id, cwd} <- [codex_head_id_and_cwd(path, name)] do
      build_candidate(:codex, root, id, path, nil, stat, now, live_s, %{cwd: cwd})
    end
  end

  defp codex_head_id_and_cwd(path, filename) do
    case read_at(path, 0, @meta_bytes) do
      {:ok, head} ->
        first_line = head |> :binary.split("\n") |> hd()

        cond do
          Regex.match?(~r/"source"\s*:\s*\{\s*"subagent"/, first_line) ->
            :skip

          true ->
            id =
              case Regex.run(~r/"id"\s*:\s*"([A-Za-z0-9_-]+)"/, first_line) do
                [_, id] -> id
                _ -> codex_id_from_filename(filename)
              end

            if is_binary(id) and Regex.match?(@plain_id, id) do
              {:ok, id, first_cwd(head)}
            else
              :skip
            end
        end

      _ ->
        :skip
    end
  end

  defp codex_id_from_filename(name) do
    stem = Path.rootname(name, ".jsonl")

    case Regex.run(
           ~r/([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})\z/,
           stem
         ) do
      [_, uuid] ->
        uuid

      _ ->
        case String.split(stem, "-") |> List.last() do
          part when is_binary(part) and part != "" -> part
          _ -> nil
        end
    end
  end

  defp codex_subagent?(source) when is_binary(source), do: String.contains?(source, "subagent")
  defp codex_subagent?(%{} = source), do: Map.has_key?(source, "subagent")
  defp codex_subagent?(_), do: false

  defp numeric_dirs_desc(dir) do
    with true <- File.dir?(dir),
         {:ok, names} <- Disk.ls(dir, @disk) do
      names
      |> Enum.filter(&(Regex.match?(~r/\A\d+\z/, &1) and File.dir?(Path.join(dir, &1))))
      |> Enum.sort(:desc)
    else
      _ -> []
    end
  end

  defp scan_agy_root(root, deadline, now, live_s) do
    summaries = agy_summaries_map(root.home)
    conv_dir = Path.join([root.home, "antigravity-cli", "conversations"])
    brain_dir = Path.join([root.home, "antigravity-cli", "brain"])

    db_entries =
      if File.dir?(conv_dir) do
        case Disk.ls(conv_dir, @disk) do
          {:ok, names} ->
            for name <- names,
                not past?(deadline),
                String.ends_with?(name, ".db"),
                id = Path.rootname(name, ".db"),
                Regex.match?(@plain_id, id),
                not agy_subagent?(summaries, id),
                path = Path.join(conv_dir, name),
                {:ok, %File.Stat{type: :regular} = stat} <- [Disk.lstat(path, @disk)] do
              jsonl = AgyStore.transcript_jsonl_path(root.home, id)
              summary = Map.get(summaries, id)
              stat = effective_agy_stat(path, stat)

              build_candidate(:antigravity, root, id, path, jsonl, stat, now, live_s, %{
                cwd: summary && summary.cwd,
                resumable?: true
              })
            end

          _ ->
            []
        end
      else
        []
      end

    seen_ids = MapSet.new(db_entries, & &1.session_id)

    brain_entries =
      if File.dir?(brain_dir) and not past?(deadline) do
        case Disk.ls(brain_dir, @disk) do
          {:ok, ids} ->
            for id <- ids,
                not past?(deadline),
                Regex.match?(@plain_id, id),
                not MapSet.member?(seen_ids, id),
                not agy_subagent?(summaries, id),
                jsonl = AgyStore.transcript_jsonl_path(root.home, id),
                is_binary(jsonl),
                {:ok, %File.Stat{type: :regular} = stat} <- [Disk.lstat(jsonl, @disk)] do
              summary = Map.get(summaries, id)

              build_candidate(:antigravity, root, id, jsonl, nil, stat, now, live_s, %{
                cwd: summary && summary.cwd,
                resumable?: false
              })
            end

          _ ->
            []
        end
      else
        []
      end

    db_entries ++ brain_entries
  end

  defp agy_summaries_map(home) do
    db = Path.join([home, "antigravity-cli", "conversation_summaries.db"])

    if File.regular?(db) do
      query =
        "SELECT conversation_id, workspace_uris, parent_conversation_id FROM conversation_summaries ORDER BY last_modified_time DESC LIMIT 500"

      case sqlite_ro_rows(db, query) do
        {:ok, rows} ->
          Map.new(rows, fn row ->
            id = row["conversation_id"]
            parent = row["parent_conversation_id"]
            cwd = first_workspace_path(row["workspace_uris"])
            {id, %{cwd: cwd, subagent?: is_binary(parent) and parent != ""}}
          end)

        _ ->
          %{}
      end
    else
      %{}
    end
  end

  defp agy_subagent?(summaries, id) do
    case Map.get(summaries, id) do
      %{subagent?: true} -> true
      _ -> false
    end
  end

  defp effective_agy_stat(db_path, stat) do
    case Disk.lstat(db_path <> "-wal", @disk) do
      {:ok, %File.Stat{mtime: wal_mtime, size: wal_size}} when wal_mtime > stat.mtime ->
        %{stat | mtime: wal_mtime, size: stat.size + wal_size}

      _ ->
        stat
    end
  end

  defp first_workspace_path(json) when is_binary(json) and json != "" do
    with {:ok, [uri | _]} <- Jason.decode(json),
         %URI{scheme: "file", path: "/" <> _ = raw} <- URI.parse(uri) do
      URI.decode(raw) |> Path.expand()
    else
      _ -> nil
    end
  rescue
    ArgumentError -> nil
  end

  defp first_workspace_path(_), do: nil

  defp build_candidate(harness, root, id, path, fallback_path, stat, now, live_s, extra \\ %{}) do
    modified_at = posix_to_dt(stat.mtime)

    Map.merge(
      %{
        harness: harness,
        profile: root.name,
        profile_home: root.home,
        domain: root.domain,
        session_id: id,
        path: path,
        fallback_path: fallback_path,
        cwd: nil,
        first_prompt: nil,
        started_at: nil,
        size_bytes: stat.size,
        modified_at: modified_at,
        live?: live_file?(harness, path, modified_at, now, live_s),
        resumable?: true
      },
      extra
    )
  end

  defp live_file?(:antigravity, path, modified_at, now, live_s) do
    recently_modified?(modified_at, now, live_s) or
      (String.ends_with?(path, ".db") and
         File.exists?(path <> "-shm") and
         wal_recent?(path <> "-wal", now, live_s * 5))
  end

  defp live_file?(_harness, _path, modified_at, now, live_s),
    do: recently_modified?(modified_at, now, live_s)

  defp recently_modified?(modified_at, now, live_s) do
    DateTime.diff(now, modified_at, :second) <= live_s
  end

  defp wal_recent?(wal_path, now, window_s) do
    case File.stat(wal_path, time: :posix) do
      {:ok, %{size: size, mtime: mtime}} when size > 0 ->
        DateTime.diff(now, posix_to_dt(mtime), :second) <= window_s

      _ ->
        false
    end
  end

  ## Metadata extraction & enrichment

  defp describe_candidate(cand, existing_index, projects, count_turns?, deadline) do
    meta = extract_head_metadata(cand)
    cwd = cand.cwd || meta.cwd
    first_prompt = cand.first_prompt || meta.first_prompt
    started_at = cand.started_at || meta.started_at

    turn_count =
      if count_turns? and not past?(deadline) and cand.size_bytes <= @turn_count_size_cap do
        count_turns(cand.harness, cand.path)
      end

    {repo_guess, project_guess} = guess_repo_and_project(cwd, projects)
    imported = lookup_imported(existing_index, cand)

    %{
      harness: cand.harness,
      profile: cand.profile,
      profile_home: cand.profile_home,
      domain: cand.domain,
      session_id: cand.session_id,
      path: cand.path,
      fallback_path: cand.fallback_path,
      cwd: cwd,
      first_prompt: first_prompt && clip_snippet(first_prompt),
      turn_count: turn_count,
      size_bytes: cand.size_bytes,
      started_at: started_at,
      modified_at: cand.modified_at,
      live?: cand.live?,
      resumable?: cand.resumable?,
      project_guess: project_guess,
      repo_guess: repo_guess,
      already_imported_thread_id: imported && imported.thread_id,
      already_imported_thread_slug: imported && imported.thread_id,
      already_imported_path: imported && imported.thread_id && "/chat/" <> imported.thread_id,
      already_imported_session_id: imported && imported.session_id
    }
  end

  defp count_turns(harness, path) do
    case OffsetIndex.prompts(harness, path) do
      {:ok, _size, tuple} -> tuple_size(tuple)
      _ -> nil
    end
  end

  defp extract_head_metadata(%{harness: :antigravity, path: path} = cand) do
    if String.ends_with?(path, ".db") do
      pointer =
        %{
          "harness" => "antigravity",
          "id" => cand.session_id,
          "home" => cand.profile_home,
          "external_path" => path,
          "fallback_path" => cand.fallback_path
        }
        |> Enum.reject(fn {_k, v} -> is_nil(v) end)
        |> Map.new()

      first_prompt =
        case AgyStore.head_prompt(pointer) do
          {:ok, text} when is_binary(text) and text != "" -> clean_prompt(text)
          _ -> nil
        end

      %{cwd: cand.cwd, first_prompt: first_prompt, started_at: nil}
    else
      extract_jsonl_head(:antigravity, path)
    end
  end

  defp extract_head_metadata(%{harness: harness, path: path}) do
    extract_jsonl_head(harness, path)
  end

  defp extract_jsonl_head(harness, path) do
    case read_at(path, 0, @head_bytes) do
      {:ok, head} ->
        lines = :binary.split(head, "\n", [:global])

        %{
          cwd: first_cwd(head) || if(harness == :grok, do: decode_grok_folder(path)),
          first_prompt: first_prompt_from_lines(harness, lines),
          started_at: first_timestamp(lines)
        }

      _ ->
        %{cwd: nil, first_prompt: nil, started_at: nil}
    end
  end

  defp detect_harness_and_head(path) do
    if String.ends_with?(path, ".db") do
      pointer = %{
        "harness" => "antigravity",
        "id" => Path.rootname(Path.basename(path)),
        "external_path" => path
      }

      first_prompt =
        case AgyStore.head_prompt(pointer) do
          {:ok, text} -> text && clean_prompt(text)
          _ -> nil
        end

      {:ok,
       {:antigravity, %{cwd: nil, first_prompt: first_prompt, started_at: nil, session_id: nil}}}
    else
      case read_at(path, 0, @head_bytes) do
        {:ok, head} ->
          lines = :binary.split(head, "\n", [:global])

          case detect_jsonl_harness(path, head, lines) do
            nil ->
              {:error, :unrecognized_format}

            harness ->
              {:ok,
               {harness,
                %{
                  cwd: first_cwd(head) || if(harness == :grok, do: decode_grok_folder(path)),
                  first_prompt: first_prompt_from_lines(harness, lines),
                  started_at: first_timestamp(lines),
                  session_id: extract_head_session_id(harness, lines)
                }}}
          end

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp detect_jsonl_harness(path, head, lines) do
    cond do
      String.contains?(head, ~s("sessionUpdate")) or
          String.ends_with?(path, "/updates.jsonl") ->
        :grok

      String.contains?(head, ~s("session_meta")) or
        String.contains?(head, ~s("response_item")) or
        String.contains?(head, ~s("item_completed")) or
          String.starts_with?(Path.basename(path), "rollout-") ->
        :codex

      String.contains?(head, ~s("USER_INPUT")) or
        String.contains?(head, ~s("PLANNER_RESPONSE")) or
          Path.basename(path) == "transcript_full.jsonl" ->
        :antigravity

      Enum.any?(lines, fn line ->
        case Jason.decode(line) do
          {:ok, %{"type" => type}}
          when type in ["user", "assistant", "system", "summary", "progress"] ->
            true

          _ ->
            false
        end
      end) ->
        :claude

      true ->
        nil
    end
  end

  defp extract_head_session_id(:codex, lines) do
    Enum.find_value(lines, fn line ->
      case Jason.decode(line) do
        {:ok, %{"type" => "session_meta", "payload" => %{"id" => id}}} when is_binary(id) ->
          id

        {:ok, %{"type" => "event_msg", "payload" => %{"thread_id" => id}}} when is_binary(id) ->
          id

        _ ->
          nil
      end
    end)
  end

  defp extract_head_session_id(:claude, lines) do
    Enum.find_value(lines, fn line ->
      case Jason.decode(line) do
        {:ok, %{"sessionId" => id}} when is_binary(id) -> id
        _ -> nil
      end
    end)
  end

  defp extract_head_session_id(_harness, _lines), do: nil

  defp extract_session_id(harness, path, head_meta) do
    candidate =
      head_meta[:session_id] ||
        case harness do
          :codex ->
            codex_id_from_filename(Path.basename(path))

          :grok ->
            Path.basename(Path.dirname(path))

          :antigravity ->
            if Path.basename(path) == "transcript_full.jsonl" do
              # .../<id>/.system_generated/logs/transcript_full.jsonl or .../<id>/transcript_full.jsonl
              parent = Path.dirname(path)

              if Path.basename(parent) == "logs" do
                parent |> Path.dirname() |> Path.dirname() |> Path.basename()
              else
                Path.basename(parent)
              end
            else
              Path.rootname(Path.basename(path))
            end

          :claude ->
            Path.rootname(Path.basename(path), ".jsonl")
        end

    if is_binary(candidate) and Regex.match?(@plain_id, candidate) do
      candidate
    else
      hash = :crypto.hash(:sha256, path) |> Base.encode16(case: :lower) |> binary_part(0, 16)
      "ext-" <> hash
    end
  end

  defp first_prompt_from_lines(:claude, lines) do
    Enum.find_value(lines, fn line ->
      with true <- :binary.match(line, ~s("user")) != :nomatch,
           {:ok, %{"type" => "user", "message" => %{"content" => content}} = rec} <-
             Jason.decode(line),
           false <- Enum.any?(~w(isSidechain isMeta isCompactSummary), &(rec[&1] == true)) do
        text =
          case content do
            t when is_binary(t) ->
              clean_prompt(t)

            blocks when is_list(blocks) ->
              blocks
              |> Enum.flat_map(fn
                %{"type" => "text", "text" => t} when is_binary(t) -> [t]
                _ -> []
              end)
              |> Enum.join("\n")
              |> clean_prompt()

            _ ->
              ""
          end

        if text != "", do: text
      else
        _ -> nil
      end
    end)
  end

  defp first_prompt_from_lines(:codex, lines) do
    Enum.find_value(lines, fn line ->
      cond do
        :binary.match(line, ~s("UserMessage")) != :nomatch ->
          with {:ok,
                %{
                  "type" => "event_msg",
                  "payload" => %{
                    "type" => "item_completed",
                    "item" => %{"type" => "UserMessage", "content" => content}
                  }
                }} <- Jason.decode(line) do
            text = codex_content_text(content) |> clean_prompt()
            if text != "", do: text
          else
            _ -> nil
          end

        :binary.match(line, ~s("response_item")) != :nomatch and
            :binary.match(line, ~s("user")) != :nomatch ->
          with {:ok,
                %{
                  "type" => "response_item",
                  "payload" => %{"type" => "message", "role" => "user", "content" => content}
                }} <- Jason.decode(line) do
            text = codex_content_text(content) |> clean_prompt()
            if text != "" and not String.starts_with?(text, @codex_injected), do: text
          else
            _ -> nil
          end

        true ->
          nil
      end
    end)
  end

  defp first_prompt_from_lines(:antigravity, lines) do
    Enum.find_value(lines, fn line ->
      with true <- :binary.match(line, ~s("USER_INPUT")) != :nomatch,
           {:ok, %{"type" => "USER_INPUT", "content" => content} = map} <- Jason.decode(line),
           false <- map["source"] == "SYSTEM_SDK" do
        text =
          content
          |> plain_text()
          |> then(&Regex.replace(@additional_meta, &1, ""))
          |> clean_prompt()

        if text != "", do: text
      else
        _ -> nil
      end
    end)
  end

  defp first_prompt_from_lines(:grok, lines) do
    # Collect contiguous chunks of the first user prompt (promptIndex 0 or first seen).
    {chunks, _idx} =
      Enum.reduce_while(lines, {[], nil}, fn line, {acc, prompt_idx} ->
        if :binary.match(line, ~s("user_message_chunk")) != :nomatch do
          case Jason.decode(line) do
            {:ok,
             %{
               "params" => %{
                 "update" =>
                   %{"sessionUpdate" => "user_message_chunk", "content" => %{"text" => t}} = u
               }
             }}
            when is_binary(t) ->
              idx = get_in(u, ["_meta", "promptIndex"])

              cond do
                prompt_idx == nil -> {:cont, {[t | acc], idx || :first}}
                idx == prompt_idx -> {:cont, {[t | acc], prompt_idx}}
                true -> {:halt, {acc, prompt_idx}}
              end

            _ ->
              {:cont, {acc, prompt_idx}}
          end
        else
          if acc != [] and :binary.match(line, ~s("agent_")) != :nomatch do
            {:halt, {acc, prompt_idx}}
          else
            {:cont, {acc, prompt_idx}}
          end
        end
      end)

    text = chunks |> Enum.reverse() |> IO.iodata_to_binary() |> clean_prompt()
    if text != "", do: text
  end

  defp codex_content_text(text) when is_binary(text), do: text

  defp codex_content_text(blocks) when is_list(blocks) do
    blocks
    |> Enum.flat_map(fn
      %{"text" => t} when is_binary(t) -> [t]
      _ -> []
    end)
    |> Enum.join("\n")
  end

  defp codex_content_text(_), do: ""

  defp plain_text(text) when is_binary(text), do: text

  defp plain_text(blocks) when is_list(blocks) do
    blocks
    |> Enum.flat_map(fn
      %{"text" => t} when is_binary(t) -> [t]
      _ -> []
    end)
    |> Enum.join("\n")
  end

  defp plain_text(_), do: ""

  defp clean_prompt(text) when is_binary(text) do
    text
    |> String.replace(@context_block, "")
    |> String.replace(~r/\s+/u, " ")
    |> String.trim()
  end

  defp clip_snippet(text) do
    if String.length(text) <= @snippet_max do
      text
    else
      String.slice(text, 0, @snippet_max - 1) |> String.trim_trailing() |> Kernel.<>("…")
    end
  end

  defp first_cwd(head) do
    case Regex.run(~r/"cwd"\s*:\s*"((?:[^"\\]|\\.)+)"/, head) do
      [_, raw] ->
        case Jason.decode(~s("#{raw}")) do
          {:ok, "/" <> _ = cwd} -> Path.expand(cwd)
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp first_timestamp(lines) do
    Enum.find_value(lines, fn line ->
      case Regex.run(~r/"(?:timestamp|created_at)"\s*:\s*"([^"]+)"/, line) do
        [_, iso] ->
          case DateTime.from_iso8601(iso) do
            {:ok, dt, _} -> usec(dt)
            _ -> nil
          end

        _ ->
          case Regex.run(~r/"timestamp"\s*:\s*(\d{9,13})/, line) do
            [_, digits] ->
              n = String.to_integer(digits)
              unit = if n > 100_000_000_000, do: :millisecond, else: :second

              case DateTime.from_unix(n, unit) do
                {:ok, dt} -> usec(dt)
                _ -> nil
              end

            _ ->
              nil
          end
      end
    end)
  end

  ## Project/repo guessing & existing session lookup

  defp existing_sessions_index do
    rows =
      Repo.all(
        from s in Session,
          left_join: t in Thread,
          on: t.id == s.thread_id,
          where: not is_nil(s.harness_session_id) or not is_nil(s.external_path),
          order_by: [desc: s.inserted_at],
          select: %{
            session_id: s.id,
            harness: s.harness,
            harness_session_id: s.harness_session_id,
            external_path: s.external_path,
            source: s.source,
            thread_id: s.thread_id,
            thread_archived_at: t.archived_at
          }
      )

    by_key =
      Enum.reduce(rows, %{}, fn row, acc ->
        if is_binary(row.harness_session_id) do
          Map.put_new(acc, {row.harness, row.harness_session_id}, row)
        else
          acc
        end
      end)

    by_path =
      Enum.reduce(rows, %{}, fn row, acc ->
        if is_binary(row.external_path) do
          Map.put_new(acc, row.external_path, row)
        else
          acc
        end
      end)

    %{by_key: by_key, by_path: by_path}
  end

  defp native_ontic_session?(existing_index, cand) do
    case Map.get(existing_index.by_key, {cand.harness, cand.session_id}) do
      %{source: "external"} -> false
      %{source: _} -> true
      nil -> false
    end
  end

  defp lookup_imported(existing_index, cand) do
    row =
      Map.get(existing_index.by_key, {cand.harness, cand.session_id}) ||
        Map.get(existing_index.by_path, cand.path)

    case row do
      %{thread_id: tid, thread_archived_at: nil} = found when is_binary(tid) -> found
      _ -> nil
    end
  end

  defp load_projects(domain_filter) do
    scope = if domain_filter == :work, do: {:agent, :work}, else: :owner

    Projects.list(as: scope)
    |> Enum.filter(&is_nil(&1.archived_at))
  rescue
    _ -> []
  end

  defp guess_repo_and_project(nil, _projects), do: {nil, nil}

  defp guess_repo_and_project("/" <> _ = cwd, projects) do
    expanded = Path.expand(cwd)
    catalog_entry = safe_catalog_by_path(expanded)

    repo_guess =
      cond do
        catalog_entry != nil ->
          %{
            repo_key: catalog_entry.repo_key,
            path: catalog_entry.path,
            name: Path.basename(catalog_entry.path)
          }

        true ->
          %{repo_key: nil, path: expanded, name: Path.basename(expanded)}
      end

    project =
      Enum.find(projects, fn %Project{} = p ->
        (catalog_entry != nil and p.repo_key != nil and p.repo_key == catalog_entry.repo_key) or
          (is_binary(p.workdir) and same_or_inside?(expanded, Path.expand(p.workdir)))
      end)

    project_guess =
      if project do
        %{id: project.id, slug: project.slug, name: project.name, domain: project.domain}
      end

    {repo_guess, project_guess}
  end

  defp guess_repo_and_project(_cwd, _projects), do: {nil, nil}

  defp safe_catalog_by_path(path) do
    Catalog.by_path(path)
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp matches_filters?(entry, domain_filter, project_id, query) do
    domain_ok? = domain_filter == nil or entry.domain == domain_filter

    project_ok? =
      project_id == nil or
        (entry.project_guess != nil and entry.project_guess.id == project_id)

    query_ok? =
      query == nil or
        Enum.any?(
          [
            entry.first_prompt,
            entry.cwd,
            entry.session_id,
            entry.project_guess && entry.project_guess.name,
            entry.repo_guess && entry.repo_guess.name
          ],
          fn field -> is_binary(field) and String.contains?(String.downcase(field), query) end
        )

    domain_ok? and project_ok? and query_ok?
  end

  ## Helpers

  defp decode_grok_folder(path) do
    # <home>/sessions/<URL-encoded cwd>/<id>/updates.jsonl
    folder = path |> Path.dirname() |> Path.dirname() |> Path.basename()
    decode_uri_path(folder)
  end

  defp decode_uri_path(folder) do
    case URI.decode(folder) do
      "/" <> _ = cwd -> if String.contains?(cwd, <<0>>), do: nil, else: Path.expand(cwd)
      _ -> nil
    end
  rescue
    ArgumentError -> nil
  end

  defp sqlite_ro_rows(db, query) do
    encoded = URI.encode(db, &(URI.char_unreserved?(&1) or &1 == ?/))

    uri =
      if File.exists?(db <> "-wal"),
        do: "file:#{encoded}?mode=ro",
        else: "file:#{encoded}?mode=ro&immutable=1"

    sqlite = Ontic.Env.get(Antigravity, []) |> Keyword.get(:sqlite3, "sqlite3")
    args = ["-batch", "-json", "-cmd", ".timeout 1000", uri, query]
    opts = [timeout: to_timeout(second: 3), max_bytes: 16 * 1024 * 1024, stderr_to_stdout: true]

    case Cmd.run_leaf(sqlite, args, opts) do
      {:ok, {"", 0}} ->
        {:ok, []}

      {:ok, {out, 0}} ->
        case Jason.decode(out) do
          {:ok, rows} when is_list(rows) -> {:ok, rows}
          _ -> {:error, :not_json}
        end

      _ ->
        {:error, :sqlite}
    end
  end

  defp read_at(path, offset, bytes) do
    with {:ok, file} <- :file.open(path, [:read, :raw, :binary]) do
      try do
        case :file.pread(file, offset, bytes) do
          {:ok, data} -> {:ok, data}
          :eof -> {:ok, ""}
          {:error, reason} -> {:error, reason}
        end
      after
        :file.close(file)
      end
    end
  end

  defp normalize_query(nil), do: nil

  defp normalize_query(q) when is_binary(q) do
    case String.trim(q) do
      "" -> nil
      trimmed -> String.downcase(trimmed)
    end
  end

  defp normalize_query(_), do: nil

  defp inside?(path, dir) do
    expanded_dir = Path.expand(dir)
    String.starts_with?(Path.expand(path), expanded_dir <> "/")
  end

  defp same_or_inside?(path, dir), do: path == dir or String.starts_with?(path, dir <> "/")

  defp posix_to_dt(sec) when is_integer(sec) do
    sec |> DateTime.from_unix!() |> usec()
  end

  defp usec(%DateTime{microsecond: {us, _}} = dt), do: %{dt | microsecond: {us, 6}}

  defp now_ms, do: System.monotonic_time(:millisecond)
  defp past?(:infinity), do: false
  defp past?(deadline), do: now_ms() >= deadline
end
