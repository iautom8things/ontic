defmodule OnticWeb.PrWatchView do
  @moduledoc """
  Centralized view model for Ontic pull request watching across `/prs`,
  Thread Inspector, Thread ledger bar, inline thread receipts, Project Work,
  Workers, Agent pages, and Home.

  Responsibilities:
    * Deduplicates watches by `{repo_slug, pr_number}` after domain and space
      authorization, preserving every target's own status, failure and `wake_on`
      settings so a healthy watcher never hides another watcher's failure.
    * Applies one unified project membership rule (project repo, project lead,
      open project threads, and project workers) shared by `/prs?project=<slug>`
      and Project Work (`#project-prs`).
    * Computes mutually exclusive attention bands (`:attention`, `:in_progress`,
      `:ready`, `:draft`, `:ended`), strict merge-readiness, stable sorting
      (severity -> `state_changed_at` -> `{repo_slug, pr_number}`, never
      `updated_at`), check strip glyphs, and honest copy.
    * Keeps database queries strictly out of render functions.
  """

  import Ecto.Query, only: [from: 2, dynamic: 2, subquery: 1, where: 3]
  import Ontic.Repo.Dialect, only: [json_drop: 2]

  alias Ontic.{Diagnose, Instances, PrWatcher, Repo, Workers}
  alias Ontic.Agents.{Agent, Icon, Version}
  alias Ontic.Domains.ProfileDomain
  alias Ontic.Fleet.{Remote, Store}
  alias Ontic.PrWatcher.{RateLimit, Watch}
  alias Ontic.Projects.Project
  alias Ontic.Threads.Thread
  alias Ontic.Workers.Worker
  alias OnticWeb.{AskPage, DomainFocus}

  @default_filters %{
    "q" => "",
    "project" => "",
    "state" => "",
    "watcher" => "",
    "target" => "",
    "instance" => ""
  }
  @valid_states ~w(attention in_progress ready draft ended)
  @ended_window_seconds 7 * 86_400
  @strip_limit 12

  @wake_options [
    %{
      value: "checks_failed",
      label: "Checks fail",
      description: "Wake when a check fails."
    },
    %{
      value: "checks_passed",
      label: "Checks pass",
      description: "Wake when checks pass."
    },
    %{
      value: "changes_requested",
      label: "A reviewer requests changes",
      description: "Wake when a reviewer requests changes."
    },
    %{
      value: "approved",
      label: "A reviewer approves",
      description: "Wake when a reviewer approves."
    },
    %{
      value: "merge_conflict",
      label: "A merge conflict appears",
      description: "Wake when the branch conflicts with base."
    }
  ]

  @wake_words %{
    "checks_failed" => "failing checks",
    "checks_passed" => "passing checks",
    "changes_requested" => "changes requested",
    "approved" => "approval",
    "merge_conflict" => "merge conflicts"
  }

  @doc "Default filter map for `/prs`."
  @spec default_filters() :: map()
  def default_filters, do: @default_filters

  @doc "Parses `/prs` URL query params into normalized filters."
  @spec parse_filters(map()) :: map()
  def parse_filters(params) when is_map(params) do
    raw_state = Map.get(params, "state", "")

    state =
      case raw_state do
        "running" -> "in_progress"
        s when s in @valid_states -> s
        _ -> ""
      end

    %{
      "q" => params |> Map.get("q", "") |> to_string(),
      "project" => params |> Map.get("project", "") |> to_string(),
      "state" => state,
      "watcher" => params |> Map.get("watcher", "") |> to_string(),
      "target" => params |> Map.get("target", "") |> to_string(),
      "instance" => params |> Map.get("instance", "") |> to_string()
    }
  end

  def parse_filters(_), do: @default_filters

  @doc "Whether any filter is active on `/prs`."
  @spec filters_active?(map()) :: boolean()
  def filters_active?(filters), do: filters != @default_filters

  @doc "The five configurable `wake_on` triggers for sheets."
  @spec wake_options() :: [map()]
  def wake_options, do: @wake_options

  @doc "Default `wake_on` triggers from `Watch.default_wake_on/0`."
  @spec default_wake_on() :: [String.t()]
  def default_wake_on, do: Watch.default_wake_on()

  ## Page loaders

  @doc """
  Loads the `/prs` board under `focus` and `filters` in parallel read batches.

  Backwards-compatible with `load_board/1,2,3` (`now` as a `%DateTime{}`), and
  also accepts keyword options either as the 3rd argument (`load_board(focus, filters, opts)`)
  or 4th argument (`load_board(focus, filters, now, opts)`):

    * `:include_details` — when `false`, strips the heavy `details["checks"]`
      JSONB array in SQL (`coalesce(details, '{}'::jsonb) - 'checks'`) while
      preserving scalar PR summary counts/metadata (`title`, `is_draft`,
      `merge_state`, check counts) so bands and lamps stay accurate. Call
      `load_detail/1` lazily when opening a PR drawer. Defaults to `true` for
      backwards compatibility.
    * `:include_ended` — when `false` (and `filters["state"] != "ended"`),
      queries only live (`active`, `paused`, `errored`) watches via the partial
      index. Defaults to `true` (bounded to the 7-day ended window in SQL unless
      `filters["state"] == "ended"`).
    * `:limit` — optional maximum number of PR groups returned (enables cursor
      pagination via `has_more?` and `next_cursor`).
    * `:cursor` — opaque cursor from a previous page's `next_cursor`.
    * `:keep` — the id of a watch whose pull request shows under every focus,
      as the owner opened the page on it.
    * `:said` — what `OnticWeb.LinkedPullRequests` read for the owner's page. Without it, as for
      an agent, a linked pull request has no title, no branch and no names of its checks.
  """
  @spec load_board(DomainFocus.focus(), map(), DateTime.t() | keyword(), keyword()) :: map()
  def load_board(
        focus,
        filters \\ @default_filters,
        now_or_opts \\ DateTime.utc_now(),
        opts \\ []
      )

  def load_board(focus, filters, opts, []) when is_list(opts) do
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    load_board(focus, filters, now, opts)
  end

  def load_board(focus, filters, %DateTime{} = now, opts) when is_list(opts) do
    include_details? = Keyword.get(opts, :include_details, true)
    include_ended? = Keyword.get(opts, :include_ended, true) or filters["state"] == "ended"
    all_ended? = filters["state"] == "ended"
    page_limit = normalize_limit(opts[:limit])
    cursor = opts[:cursor]

    ended_cutoff = DateTime.add(now, -@ended_window_seconds, :second)

    {watches, projects} =
      Repo.read_many([
        fn ->
          load_board_watches(include_details?, include_ended?, all_ended?, ended_cutoff)
        end,
        fn ->
          Repo.all(
            from p in Project,
              order_by: [asc: p.name, asc: p.slug],
              select: %{
                id: p.id,
                slug: p.slug,
                name: p.name,
                domain: p.domain,
                space_id: p.space_id,
                repo_key: p.repo_key,
                lead_agent_id: p.lead_agent_id
              }
          )
        end
      ])

    {extra_thread_ids, extra_agent_ids, extra_worker_refs} = target_filter_refs(filters["target"])

    thread_ids =
      (for(w <- watches, w.target_kind == :thread, do: w.target_ref) ++ extra_thread_ids)
      |> Enum.uniq()

    worker_refs =
      (for(w <- watches, w.target_kind == :worker, do: w.target_ref) ++ extra_worker_refs)
      |> Enum.uniq()

    direct_agent_ids =
      (for(w <- watches, w.target_kind == :agent, do: w.target_ref) ++ extra_agent_ids)
      |> Enum.uniq()

    {threads, workers} =
      Repo.read_many([
        fn ->
          if thread_ids == [] do
            []
          else
            Repo.all(
              from t in Thread,
                where: t.id in ^thread_ids,
                select: %{
                  id: t.id,
                  title: t.title,
                  agent_id: t.agent_id,
                  project_id: t.project_id,
                  archived_at: t.archived_at
                }
            )
          end
        end,
        fn ->
          if worker_refs == [] do
            []
          else
            Repo.all(
              from w in Worker,
                where: w.ticket_ref in ^worker_refs,
                select: %{
                  ticket_ref: w.ticket_ref,
                  title: w.title,
                  project_id: w.project_id,
                  domain: w.domain,
                  started_by_agent_id: w.started_by_agent_id,
                  icon_shape: w.icon_shape,
                  icon_hue: w.icon_hue,
                  stopped_at: w.stopped_at,
                  merged_at: w.merged_at
                }
            )
          end
        end
      ])

    all_agent_ids =
      (direct_agent_ids ++ for(t <- threads, is_binary(t.agent_id), do: t.agent_id))
      |> Enum.uniq()

    agents =
      if all_agent_ids == [] do
        []
      else
        Repo.all(
          from a in Agent,
            where: a.id in ^all_agent_ids,
            select: %{
              id: a.id,
              slug: a.slug,
              name: a.name,
              kind: a.kind,
              project_id: a.project_id,
              icon_shape: a.icon_shape,
              icon_hue: a.icon_hue
            }
        )
      end

    ctx = build_context(projects, threads, workers, agents, focus)

    local_instance = Instances.name()
    peers = Store.list()
    enabled_peers = Enum.filter(peers, & &1.enabled)
    peer_instances = Enum.map(enabled_peers, & &1.name)

    keep = opts[:keep]
    visible_watches = Enum.filter(watches, &(&1.id == keep or watch_visible?(&1, ctx, focus)))

    local_groups =
      visible_watches
      |> group_watches(ctx, now, local_instance)
      |> Enum.map(&Map.put(&1, :details_loaded?, include_details?))

    remote_groups =
      peers
      |> Remote.pr_watches()
      |> Enum.filter(fn group ->
        Remote.in_focus?(group.domain, focus) or Enum.any?(group.watches, &(&1.id == keep))
      end)
      |> Enum.map(
        &(&1
          |> from_remote_group(now, opts[:said] || %{})
          |> Map.put(:details_loaded?, true))
      )

    all_groups =
      (local_groups ++ remote_groups) |> join_machines(now) |> Enum.sort_by(&sort_key/1)

    {ended_all, live_all} = Enum.split_with(all_groups, &(&1.band == :ended))

    ended_recent =
      if include_ended? do
        Enum.filter(ended_all, fn g ->
          ended_at =
            g.state_changed_at || g.primary_watch.updated_at || g.primary_watch.inserted_at

          is_nil(ended_at) or DateTime.diff(now, ended_at, :second) <= @ended_window_seconds
        end)
      else
        []
      end

    # Filter groups
    filtered_live = Enum.filter(live_all, &group_matches?(&1, filters, local_instance))

    filtered_ended =
      cond do
        not include_ended? ->
          []

        all_ended? ->
          Enum.filter(ended_all, &group_matches?(&1, filters, local_instance))

        true ->
          Enum.filter(ended_recent, &group_matches?(&1, filters, local_instance))
      end

    {paged_live, paged_ended, has_more?, next_cursor} =
      paginate_board_groups(filtered_live, filtered_ended, cursor, page_limit)

    bands = partition_bands(paged_live)

    # Available filter options derived from visible projects and watchers
    visible_projects =
      projects
      |> Enum.filter(fn p ->
        DomainFocus.matches?(DomainFocus.project_domain(p.domain, p.space_id, focus), focus)
      end)
      |> Enum.filter(fn p ->
        (is_binary(p.repo_key) and String.trim(p.repo_key) != "") or
          Enum.any?(all_groups, &(p.slug in &1.project_slugs))
      end)
      |> Enum.sort_by(&String.downcase(&1.name))

    watcher_options =
      all_groups
      |> Enum.flat_map(& &1.watchers)
      |> Enum.uniq_by(& &1.target_key)
      |> Enum.sort_by(&String.downcase(&1.name))
      |> Enum.map(&{&1.name, &1.target_key})

    target_scope_label =
      case filters["target"] do
        "" -> nil
        "peer:" <> _ = key -> linked_target_label(key, watcher_options)
        key -> target_label_for_key(key, ctx)
      end

    freshness = build_freshness(live_all, now)

    machine_options =
      if peer_instances == [] do
        []
      else
        [%{value: "all", label: "All"}, %{value: "local", label: "Local"}] ++
          Enum.map(peer_instances, &%{value: &1, label: &1})
      end

    %{
      bands: bands,
      ended: paged_ended,
      all_groups: live_all ++ ended_all,
      by_watch_id: build_watch_index(live_all ++ ended_all),
      active_pr_count: length(live_all),
      total_unfiltered: length(live_all) + length(ended_recent),
      visible_count:
        length(bands.attention) + length(bands.in_progress) + length(bands.ready) +
          length(bands.draft) + length(paged_ended),
      has_more?: has_more?,
      next_cursor: next_cursor,
      details_loaded?: include_details?,
      projects: visible_projects,
      repos: tracked_repos_for_focus(projects, focus),
      watcher_options: watcher_options,
      target_scope_label: target_scope_label,
      freshness: freshness,
      rate_limits: rate_limits(focus),
      local_instance: local_instance,
      peer_instances: peer_instances,
      machine_options: machine_options,
      left_out: Remote.left_out(enabled_peers),
      not_current: Enum.flat_map(enabled_peers, &not_current(&1, focus))
    }
  end

  # A linked machine whose pull requests here are old or missing, and why.
  defp not_current(peer, focus) do
    why = not_current_why(Remote.down?(peer), peer[:snapshot])

    if why && Remote.in_focus?(Remote.domain(peer), focus),
      do: [%{machine: peer.name, why: why, last_heard_at: peer[:last_seen_at]}],
      else: []
  end

  defp not_current_why(false, %{"pr_watches" => _}), do: nil
  defp not_current_why(false, %{}), do: "Its Ontic is too old to send its pull requests."
  defp not_current_why(false, _none), do: "It has not sent its pull requests yet."

  defp not_current_why(true, %{"pr_watches" => _}),
    do: "Out of reach. Its rows are from when it was last heard."

  defp not_current_why(true, _none), do: "Out of reach. Its pull requests are not known here."

  @doc """
  Lazily fetches full `details` JSONB (including the individual CI check runs)
  for a single PR watch by ID when the user opens a PR detail drawer.

  Returns `{:ok, %{watch:, details:, checks:, review:, merge:, group:}}` or
  `{:error, :not_found}`.
  """
  @spec load_detail(String.t(), keyword()) :: {:ok, map()} | {:error, :not_found}
  def load_detail(watch_id, opts \\ [])

  def load_detail(watch_id, opts) when is_binary(watch_id) do
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)

    with {:ok, uuid} <- Ecto.UUID.cast(watch_id),
         %Watch{} = watch <- Repo.get(Watch, uuid) do
      siblings =
        Repo.all(
          from w in Watch,
            where:
              fragment("lower(?)", w.repo_slug) == ^String.downcase(watch.repo_slug) and
                w.pr_number == ^watch.pr_number,
            order_by: [desc: w.inserted_at]
        )

      watches =
        if Enum.any?(siblings, &(&1.id == watch.id)), do: siblings, else: [watch | siblings]

      [group] =
        group_for_surface(watches,
          now: now,
          resolve_targets: Keyword.get(opts, :resolve_targets, true)
        )

      group = Map.put(group, :details_loaded?, true)

      {:ok,
       %{
         watch: watch,
         details: details(watch),
         checks: group.checks,
         review: group.review,
         merge: group.merge,
         group: group
       }}
    else
      _ -> {:error, :not_found}
    end
  end

  def load_detail(_, _opts), do: {:error, :not_found}

  @doc "Alias for `load_detail/2`."
  @spec load_watch_detail(String.t(), keyword()) :: {:ok, map()} | {:error, :not_found}
  def load_watch_detail(watch_id, opts \\ []), do: load_detail(watch_id, opts)

  defp load_board_watches(include_details?, include_ended?, all_ended?, ended_cutoff) do
    base =
      from w in Watch,
        order_by: [desc: w.inserted_at]

    filtered =
      cond do
        not include_ended? ->
          where(base, [w], w.status in [:active, :paused, :errored])

        all_ended? ->
          base

        true ->
          where(
            base,
            [w],
            w.status in [:active, :paused, :errored] or
              coalesce(w.state_changed_at, coalesce(w.updated_at, w.inserted_at)) >= ^ended_cutoff
          )
      end

    filtered
    |> project_watch_columns(include_details?)
    |> Repo.all()
  end

  defp project_watch_columns(query, true) do
    from w in query,
      select: %{
        id: w.id,
        repo_slug: w.repo_slug,
        pr_number: w.pr_number,
        domain: w.domain,
        target_kind: w.target_kind,
        target_ref: w.target_ref,
        status: w.status,
        checks_state: w.checks_state,
        review_state: w.review_state,
        mergeable: w.mergeable,
        head_sha: w.head_sha,
        wake_on: w.wake_on,
        events: w.events,
        details: w.details,
        last_checked_at: w.last_checked_at,
        last_succeeded_at: w.last_succeeded_at,
        state_changed_at: w.state_changed_at,
        next_check_at: w.next_check_at,
        expires_at: w.expires_at,
        error: w.error,
        inserted_at: w.inserted_at,
        updated_at: w.updated_at
      }
  end

  defp project_watch_columns(query, false) do
    from w in query,
      select: %{
        id: w.id,
        repo_slug: w.repo_slug,
        pr_number: w.pr_number,
        domain: w.domain,
        target_kind: w.target_kind,
        target_ref: w.target_ref,
        status: w.status,
        checks_state: w.checks_state,
        review_state: w.review_state,
        mergeable: w.mergeable,
        head_sha: w.head_sha,
        wake_on: w.wake_on,
        events: w.events,
        details: type(json_drop(coalesce(w.details, type(^%{}, :map)), "checks"), :map),
        last_checked_at: w.last_checked_at,
        last_succeeded_at: w.last_succeeded_at,
        state_changed_at: w.state_changed_at,
        next_check_at: w.next_check_at,
        expires_at: w.expires_at,
        error: w.error,
        inserted_at: w.inserted_at,
        updated_at: w.updated_at
      }
  end

  defp target_filter_refs("thread:" <> id) when id != "", do: {[id], [], []}
  defp target_filter_refs("agent:" <> id) when id != "", do: {[], [id], []}
  defp target_filter_refs("worker:" <> ref) when ref != "", do: {[], [], [ref]}
  defp target_filter_refs(_), do: {[], [], []}

  defp normalize_limit(n) when is_integer(n) and n > 0, do: n
  defp normalize_limit(_), do: nil

  defp paginate_board_groups(filtered_live, filtered_ended, nil, nil) do
    {filtered_live, filtered_ended, false, nil}
  end

  defp paginate_board_groups(filtered_live, filtered_ended, cursor, limit) do
    combined = filtered_live ++ filtered_ended

    after_cursor =
      case cursor do
        nil -> combined
        cursor_key -> Enum.drop_while(combined, &(sort_key(&1) <= cursor_key))
      end

    {taken, has_more?} =
      case limit do
        nil ->
          {after_cursor, false}

        n ->
          chunk = Enum.take(after_cursor, n + 1)
          {Enum.take(chunk, n), length(chunk) > n}
      end

    next_cursor =
      if has_more? and taken != [] do
        taken |> List.last() |> sort_key()
      else
        nil
      end

    {ended, live} = Enum.split_with(taken, &(&1.band == :ended))
    {live, ended, has_more?, next_cursor}
  end

  @doc """
  Groups a list of watches (e.g. from Thread Inspector or Project Work) using
  the same model as `/prs`, resolving target metadata in at most one batch.
  """
  @spec group_for_surface([Watch.t()], keyword()) :: [map()]
  def group_for_surface(watches, opts \\ [])

  def group_for_surface([], _opts), do: []

  def group_for_surface(watches, opts) do
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    project = Keyword.get(opts, :project)

    ctx =
      if Keyword.get(opts, :resolve_targets, true) do
        load_minimal_context(watches, project)
      else
        empty_context(project)
      end

    group_watches(watches, ctx, now)
  end

  @doc """
  The pull requests that the linked machine `instance` watches, from its snapshot, as its own
  threads name them: by that machine's id of the watch, and what needs a hand first.
  """
  @spec linked(String.t(), DomainFocus.focus()) :: [map()]
  def linked(instance, focus) do
    now = DateTime.utc_now()

    groups =
      for group <- instance |> Ontic.Fleet.Store.get() |> List.wrap() |> Remote.pr_watches(),
          Remote.in_focus?(group.domain, focus) do
        group = from_remote_group(group, now)
        %{group | id: group.primary_watch.remote_id}
      end

    Enum.sort_by(groups, &sort_key/1)
  end

  @doc """
  The pull requests that linked machines watch for a project, from their snapshots, without the
  ended ones. `places` says what the project is called there (`Remote.places/2`), and a watch
  with no project counts by the project's repository.
  """
  @spec linked_project([{String.t(), String.t()}], String.t() | nil) :: [map()]
  def linked_project([], _repo), do: []

  def linked_project(places, repo) do
    now = DateTime.utc_now()
    machines = for {machine, _slug} <- places, do: machine
    repo = String.downcase(repo || "")

    for group <- Remote.pr_watches(),
        {group.instance, group.project} in places or
          (group.project == nil and group.instance in machines and
             String.downcase(group.repo_slug) == repo),
        %{band: band} = group when band != :ended <- [from_remote_group(group, now)],
        do: group
  end

  @doc "Groups of pull requests as /prs orders them: what needs the owner first."
  @spec in_order([map()]) :: [map()]
  def in_order(groups), do: Enum.sort_by(groups, &sort_key/1)

  @doc """
  Loads unified active/paused/errored PR watch rows for a single project:
  watches on the project's repository, its lead agent, its open threads,
  and its workers, grouped and deduplicated by unique PR.

  Options:
    * `:limit` — optional maximum number of PR groups returned.
    * `:include_details` — when `false`, strips `details["checks"]` in SQL
      (default `true` for backwards compatibility).
  """
  @spec for_project(Project.t(), Agent.t() | nil, [map()], keyword()) :: [map()]
  def for_project(%Project{} = project, lead \\ nil, workers \\ [], opts \\ []) do
    include_details? = Keyword.get(opts, :include_details, true)
    group_limit = normalize_limit(opts[:limit])

    worker_refs =
      workers
      |> Enum.map(fn
        %{worker: %{ticket_ref: ref}} -> ref
        %{ticket_ref: ref} -> ref
        ref when is_binary(ref) -> ref
      end)
      |> Enum.uniq()

    open_thread_ids =
      Repo.all(
        from t in Thread,
          where: t.project_id == ^project.id and is_nil(t.archived_at),
          select: t.id
      )

    lead_id = (lead && lead.id) || project.lead_agent_id

    repo_slug =
      case project.repo_key do
        key when is_binary(key) ->
          trimmed = key |> String.trim() |> String.downcase()
          if trimmed == "", do: nil, else: trimmed

        _ ->
          nil
      end

    clauses =
      []
      |> then(fn acc ->
        if worker_refs != [],
          do: [dynamic([w], w.target_kind == :worker and w.target_ref in ^worker_refs) | acc],
          else: acc
      end)
      |> then(fn acc ->
        if is_binary(lead_id),
          do: [dynamic([w], w.target_kind == :agent and w.target_ref == ^lead_id) | acc],
          else: acc
      end)
      |> then(fn acc ->
        if open_thread_ids != [],
          do: [dynamic([w], w.target_kind == :thread and w.target_ref in ^open_thread_ids) | acc],
          else: acc
      end)
      |> then(fn acc ->
        if is_binary(repo_slug),
          do: [dynamic([w], fragment("lower(?)", w.repo_slug) == ^repo_slug) | acc],
          else: acc
      end)

    case clauses do
      [] ->
        []

      [first | rest] ->
        filter_dyn = Enum.reduce(rest, first, fn dyn, acc -> dynamic([w], ^acc or ^dyn) end)

        matching =
          from(w in Watch,
            where: w.status in [:active, :paused, :errored],
            where: ^filter_dyn,
            order_by: [desc: w.inserted_at]
          )
          |> project_watch_columns(include_details?)
          |> Repo.all()

        groups =
          matching
          |> group_for_surface(project: project)
          |> Enum.map(&Map.put(&1, :details_loaded?, include_details?))

        if group_limit, do: Enum.take(groups, group_limit), else: groups
    end
  end

  @doc """
  Active PR watch count scoped to one agent (for the Agent page discovery link).
  """
  @spec count_for_agent(String.t()) :: non_neg_integer()
  def count_for_agent(agent_id) when is_binary(agent_id) do
    prs =
      from w in Watch,
        where:
          w.target_kind == :agent and w.target_ref == ^agent_id and
            w.status in [:active, :paused, :errored],
        distinct: true,
        select: %{repo: w.repo_slug, number: w.pr_number}

    Repo.one(from pr in subquery(prs), select: count())
  end

  def count_for_agent(_), do: 0

  @doc """
  Whether `target` currently has any watch on `repo_key` (used by `ProjectLive`
  to avoid reloading unrelated project tabs on `{:pr_watch, target}` polls).
  """
  @spec target_watches_repo?({atom(), String.t()}, String.t() | nil) :: boolean()
  def target_watches_repo?({kind, ref}, repo_key)
      when kind in [:agent, :thread, :worker] and is_binary(ref) and is_binary(repo_key) do
    slug = repo_key |> String.trim() |> String.downcase()

    if slug == "" do
      false
    else
      Repo.exists?(
        from w in Watch,
          where:
            w.target_kind == ^kind and w.target_ref == ^ref and
              fragment("lower(?)", w.repo_slug) == ^slug
      )
    end
  end

  def target_watches_repo?(_, _), do: false

  @default_max_eligible_agents 25
  @default_max_eligible_threads 30
  @default_max_eligible_workers 20

  @doc """
  Loads a bounded, projected set of eligible wake targets (active chat agents,
  top recent open threads, and top active workers) matching `domain` and `focus`,
  filtering by domain/focus before applying per-kind caps so domain filters are
  never starved and keeping any explicitly requested `:selected_target` when
  eligible.
  """
  @spec load_eligible_targets(
          :work | :personal | nil,
          DomainFocus.focus(),
          String.t() | nil,
          keyword()
        ) :: [map()]
  def load_eligible_targets(repo_domain, focus, repo_slug \\ nil, opts \\ []) do
    max_agents = Keyword.get(opts, :max_agents, @default_max_eligible_agents)
    max_threads = Keyword.get(opts, :max_threads, @default_max_eligible_threads)
    max_workers = Keyword.get(opts, :max_workers, @default_max_eligible_workers)
    selected_target = opts |> Keyword.get(:selected_target, "") |> to_string() |> String.trim()
    normalized_repo = repo_slug && String.downcase(String.trim(repo_slug))

    {selected_thread_id, selected_worker_ref} =
      case selected_target do
        "thread:" <> id when id != "" ->
          case Ecto.UUID.cast(id) do
            {:ok, uuid} -> {uuid, nil}
            :error -> {nil, nil}
          end

        "worker:" <> ref when ref != "" ->
          {nil, ref}

        _ ->
          {nil, nil}
      end

    thread_fetch_limit =
      if focus == :all and is_nil(repo_domain), do: max_threads, else: max_threads * 4

    worker_fetch_limit =
      if focus == :all and is_nil(repo_domain) and
           (is_nil(normalized_repo) or normalized_repo == ""),
         do: max_workers,
         else: max_workers * 4

    {agents, versions, projects, threads, workers, profile_domains} =
      Repo.read_many([
        fn ->
          Repo.all(
            from a in Agent,
              where: a.kind == :chat and is_nil(a.archived_at),
              order_by: [asc: a.name],
              select: %{
                id: a.id,
                slug: a.slug,
                name: a.name,
                kind: a.kind,
                version: a.version,
                project_id: a.project_id,
                icon_shape: a.icon_shape,
                icon_hue: a.icon_hue
              }
          )
        end,
        fn ->
          Repo.all(
            from v in Version,
              select: {{v.agent_id, v.n}, {v.harness, v.profile}}
          )
          |> Map.new()
        end,
        fn ->
          Repo.all(
            from p in Project,
              where: is_nil(p.archived_at),
              select: %{
                id: p.id,
                domain: p.domain,
                space_id: p.space_id,
                name: p.name,
                slug: p.slug,
                repo_key: p.repo_key,
                lead_agent_id: p.lead_agent_id
              }
          )
        end,
        fn ->
          recent =
            Repo.all(
              from t in Thread,
                where: is_nil(t.archived_at),
                order_by: [desc: t.updated_at],
                limit: ^thread_fetch_limit,
                select: %{
                  id: t.id,
                  title: t.title,
                  agent_id: t.agent_id,
                  project_id: t.project_id,
                  domain: t.domain,
                  harness: t.harness,
                  profile: t.profile
                }
            )

          if is_binary(selected_thread_id) and
               not Enum.any?(recent, &(&1.id == selected_thread_id)) do
            case Repo.one(
                   from t in Thread,
                     where: t.id == ^selected_thread_id and is_nil(t.archived_at),
                     select: %{
                       id: t.id,
                       title: t.title,
                       agent_id: t.agent_id,
                       project_id: t.project_id,
                       domain: t.domain,
                       harness: t.harness,
                       profile: t.profile
                     }
                 ) do
              nil -> recent
              extra -> [extra | recent]
            end
          else
            recent
          end
        end,
        fn ->
          recent =
            Repo.all(
              from w in Worker,
                where: is_nil(w.stopped_at),
                where: is_nil(w.merged_at) or w.ticket_ref in subquery(live_workers()),
                order_by: [desc: w.inserted_at],
                limit: ^worker_fetch_limit,
                select: %{
                  ticket_ref: w.ticket_ref,
                  title: w.title,
                  project_id: w.project_id,
                  domain: w.domain,
                  icon_shape: w.icon_shape,
                  icon_hue: w.icon_hue
                }
            )

          if is_binary(selected_worker_ref) and
               not Enum.any?(recent, &(&1.ticket_ref == selected_worker_ref)) do
            case Repo.one(
                   from w in Worker,
                     where: w.ticket_ref == ^selected_worker_ref and is_nil(w.stopped_at),
                     select: %{
                       ticket_ref: w.ticket_ref,
                       title: w.title,
                       project_id: w.project_id,
                       domain: w.domain,
                       icon_shape: w.icon_shape,
                       icon_hue: w.icon_hue
                     }
                 ) do
              nil -> recent
              extra -> [extra | recent]
            end
          else
            recent
          end
        end,
        fn ->
          Repo.all(from d in ProfileDomain, select: {{d.harness, d.profile}, d.domain})
          |> Map.new()
        end
      ])

    projects_by_id = Map.new(projects, &{&1.id, &1})

    projects_by_lead =
      for p <- projects, is_binary(p.lead_agent_id), into: %{}, do: {p.lead_agent_id, p}

    agent_by_id = Map.new(agents, &{&1.id, &1})

    target_domain_ok? = fn target_dom, proj ->
      focus_ok =
        if proj do
          DomainFocus.matches?(
            DomainFocus.project_domain(proj.domain, proj.space_id, focus),
            focus
          )
        else
          DomainFocus.matches?(target_dom, focus)
        end

      repo_ok =
        case repo_domain do
          :personal -> target_dom != :work
          :work -> target_dom in [:work, :personal, nil]
          nil -> true
        end

      focus_ok and repo_ok
    end

    agent_opts =
      for a <- agents,
          proj = (a.project_id && projects_by_id[a.project_id]) || projects_by_lead[a.id],
          ver_pair = versions[{a.id, a.version}],
          dom =
            (cond do
               proj -> proj.domain
               a.slug in DomainFocus.own_agents() -> nil
               ver_pair -> Map.get(profile_domains, ver_pair, :work)
               true -> nil
             end),
          target_domain_ok?.(dom, proj) do
        proj_slug = proj && proj.repo_key && String.downcase(String.trim(proj.repo_key))

        priority =
          cond do
            is_binary(normalized_repo) and normalized_repo != "" and proj_slug == normalized_repo ->
              0

            proj != nil ->
              1

            true ->
              2
          end

        {priority,
         %{
           value: "agent:" <> a.id,
           label: a.name,
           kind_label: if(proj, do: proj.name, else: "Agent"),
           mark: Icon.mark_for(a),
           target_kind: :agent
         }}
      end
      |> Enum.sort_by(fn {priority, opt} -> {priority, String.downcase(opt.label)} end)
      |> Enum.map(&elem(&1, 1))
      |> cap_eligible_options(max_agents, selected_target)

    thread_opts =
      for t <- threads,
          agent = agent_by_id[t.agent_id],
          proj = t.project_id && projects_by_id[t.project_id],
          dom = (proj && proj.domain) || own_domain(t, profile_domains),
          target_domain_ok?.(dom, proj) do
        label = Thread.display_title(t.title) || (agent && agent.name) || "Thread"

        %{
          value: "thread:" <> t.id,
          label: label,
          kind_label: if(proj, do: proj.name, else: "Thread"),
          mark: (agent && Icon.mark_for(agent)) || :unknown,
          target_kind: :thread
        }
      end
      |> cap_eligible_options(max_threads, selected_target)

    worker_opts =
      for w <- workers,
          proj = w.project_id && projects_by_id[w.project_id],
          dom = w.domain || (proj && proj.domain),
          proj_slug = proj && proj.repo_key && String.downcase(String.trim(proj.repo_key)),
          # When a repo is chosen, workers may only watch their own project repo.
          is_nil(normalized_repo) or normalized_repo == "" or proj_slug == normalized_repo,
          target_domain_ok?.(dom, proj) do
        label = w.title || w.ticket_ref

        %{
          value: "worker:" <> w.ticket_ref,
          label: label,
          kind_label: "Worker",
          mark: Icon.mark_for(w),
          target_kind: :worker
        }
      end
      |> cap_eligible_options(max_workers, selected_target)

    agent_opts ++ thread_opts ++ worker_opts
  end

  defp cap_eligible_options(options, limit, selected_target) do
    capped = Enum.take(options, limit)

    if selected_target != "" and not Enum.any?(capped, &(&1.value == selected_target)) do
      case Enum.find(options, &(&1.value == selected_target)) do
        nil -> capped
        selected -> [selected | Enum.take(capped, max(limit - 1, 0))]
      end
    else
      capped
    end
  end

  @doc """
  Rate-limit telemetry strictly filtered by `focus`.
  An empty allowed-account set returns `[]` so cached telemetry never leaks.
  """
  @spec rate_limits(DomainFocus.focus()) :: [{String.t(), map()}]
  def rate_limits(focus) do
    allowed_accounts =
      [:work, :personal]
      |> Enum.filter(&DomainFocus.matches?(&1, focus))
      |> Enum.map(&PrWatcher.account/1)
      |> Enum.reject(&is_nil/1)
      |> MapSet.new()

    if MapSet.size(allowed_accounts) == 0 do
      []
    else
      RateLimit.all()
      |> Enum.filter(fn {account, _info} -> MapSet.member?(allowed_accounts, account) end)
      |> Enum.sort_by(&elem(&1, 0))
    end
  end

  @doc """
  Checks whether `account` has an exhausted GitHub rate-limit budget whose reset
  time is still in the future. Returns `{true, reset_at}` or `false`.
  """
  @spec account_exhausted?(String.t() | nil, DateTime.t()) :: {true, DateTime.t()} | false
  def account_exhausted?(account, now \\ DateTime.utc_now())

  def account_exhausted?(account, now) when is_binary(account) do
    case RateLimit.get(account) do
      %{remaining: rem, reset_at: %DateTime{} = reset_at} when rem <= 0 ->
        if DateTime.compare(reset_at, now) == :gt, do: {true, reset_at}, else: false

      _ ->
        false
    end
  end

  def account_exhausted?(_, _), do: false

  ## Ledger bar & receipt helpers

  @doc """
  Summarizes a thread's PR watches for the sticky `#thread-ledger-prs` button
  using the exact same deduplication and state-ranking rules as `/prs`.
  """
  @spec ledger_summary([Watch.t()]) :: map()
  def ledger_summary([]), do: %{count: 0, state: nil}

  def ledger_summary(watches) when is_list(watches) do
    active = Enum.filter(watches, &(&1.status in [:active, :paused, :errored]))

    if active == [] do
      %{count: 0, state: nil}
    else
      groups = group_watches(active, empty_context(nil), DateTime.utc_now())
      codes = Enum.map(groups, & &1.lamp.code)

      state =
        cond do
          (n = Enum.count(codes, &(&1 == :paused))) > 0 ->
            %{kind: "stuck", words: "#{n} paused", code: :paused}

          (n = Enum.count(codes, &(&1 in [:errored, :poll_error]))) > 0 ->
            %{
              kind: "stuck",
              words: if(n == 1, do: "Access error", else: "#{n} errors"),
              code: :errored
            }

          Enum.any?(codes, &(&1 == :wake_failed)) ->
            %{kind: "stuck", words: "Wake failed", code: :wake_failed}

          (n = Enum.count(codes, &(&1 == :conflict))) > 0 ->
            %{
              kind: "stuck",
              words: if(n == 1, do: "1 conflict", else: "#{n} conflicts"),
              code: :conflict
            }

          (n = Enum.count(codes, &(&1 == :checks_failed))) > 0 ->
            %{kind: "stuck", words: "#{n} failing", code: :checks_failed}

          (n = Enum.count(codes, &(&1 == :changes_requested))) > 0 ->
            %{
              kind: "turn",
              words: if(n == 1, do: "Changes requested", else: "#{n} changes requested"),
              code: :changes_requested
            }

          (n = Enum.count(codes, &(&1 == :unresolved))) > 0 ->
            %{kind: "turn", words: "#{n} unresolved", code: :unresolved}

          (n = Enum.count(codes, &(&1 == :running))) > 0 ->
            %{kind: "quiet", words: "#{n} running", code: :running}

          (n = Enum.count(codes, &(&1 == :ready))) > 0 ->
            %{kind: "live", words: "#{n} ready to merge", code: :ready}

          true ->
            nil
        end

      %{count: length(groups), state: state}
    end
  end

  @doc """
  Builds a single grouped PR view from one `Watch` (for inline thread receipts
  or worker cards when only that watch is loaded).
  """
  @spec single_watch(Watch.t(), DateTime.t()) :: map()
  def single_watch(%Watch{} = watch, now \\ DateTime.utc_now()) do
    [group] = group_watches([watch], empty_context(nil), now)
    group
  end

  @doc """
  Resolves the gate states (`checks_state`, `review_state`, `merge_state`) for a
  grouped PR view, driving both the branching mini-flowchart (`mini_flow/2`) and
  the expanded vertical pipeline (`expanded_pipeline/1`).
  """
  @spec gate_states(map()) :: %{
          checks_state: :fail | :run | :pass | :empty,
          review_state: :approved | :changes | :needed | :none,
          merge_state: :merged | :closed | :conflict | :clean | :blocked
        }
  def gate_states(group) when is_map(group) do
    snapshot = group.snapshot
    checks = group.checks
    review = group.review
    merge = group.merge
    merged? = snapshot.status == :merged
    closed? = snapshot.status == :closed
    ended_terminal? = merged? or closed?

    checks_state =
      cond do
        checks.failed_count > 0 or snapshot.checks_state == :failure ->
          :fail

        not ended_terminal? and (checks.running_count > 0 or snapshot.checks_state == :pending) ->
          :run

        checks.passed_count > 0 or snapshot.checks_state == :success ->
          :pass

        merged? ->
          :pass

        true ->
          :empty
      end

    review_state =
      cond do
        merged? -> :approved
        snapshot.review_state == :changes_requested or review.unresolved > 0 -> :changes
        snapshot.review_state == :approved -> :approved
        snapshot.review_state == :review_required -> :needed
        true -> :none
      end

    merge_state =
      cond do
        merged? ->
          :merged

        closed? ->
          :closed

        merge.mergeable == :conflicting or merge.merge_state == "dirty" ->
          :conflict

        group.band == :ready ->
          :clean

        merge.merge_state == "clean" and checks_state == :pass and
            review_state in [:approved, :none] ->
          :clean

        true ->
          :blocked
      end

    %{
      checks_state: checks_state,
      review_state: review_state,
      merge_state: merge_state
    }
  end

  @doc """
  Computes the exact SVG geometry, active check lanes, optional non-blocking
  advisory side-track, Review/Merge gates, watch edge, and accessible summary
  for the signed-off v2 Branching Hairline Mini-Flowchart.
  """
  @spec mini_flow(map(), keyword()) :: map()
  def mini_flow(group, opts \\ []) when is_map(group) do
    show_watch_edge? =
      Keyword.get(opts, :show_watch_edge, false) and group.watchers != [] and group.band != :ended

    checks = group.checks
    gates = gate_states(group)
    ended_terminal? = group.snapshot.status in [:merged, :closed]
    lanes = build_mini_lanes(checks, gates.checks_state, ended_terminal?)

    n = length(lanes)
    pitch = 22
    top_y = 12
    lane_ys = Enum.map(0..(n - 1), fn i -> top_y + i * pitch end)

    main_y =
      case n do
        1 -> Enum.at(lane_ys, 0)
        2 -> div(Enum.at(lane_ys, 0) + Enum.at(lane_ys, 1), 2)
        _ -> Enum.at(lane_ys, 1)
      end

    last_y = List.last(lane_ys)
    gate_label_y = max(main_y + 21, last_y + 9)

    has_advisory? = checks.advisory_total > 0

    adv_label =
      cond do
        not has_advisory? -> nil
        checks.advisory_failed > 0 -> "#{checks.advisory_failed} adv failed"
        true -> "#{checks.advisory_total} advisory"
      end

    adv_y = if has_advisory?, do: max(last_y + 20, gate_label_y + 13), else: 0
    base_h = max(last_y + 13, gate_label_y + 6)
    height = if has_advisory?, do: adv_y + 10, else: base_h
    width = if show_watch_edge?, do: 298, else: 246

    x_commit = 9
    x_fork_start = 13
    x_pill_l = 48
    pill_w = 58
    pill_h = 18
    x_pill_r = x_pill_l + pill_w
    x_conv_end = 152
    x_rev = 162
    x_mrg = 220

    lanes_positioned =
      Enum.zip(lanes, lane_ys)
      |> Enum.map(fn {lane, y} ->
        fork_path =
          if y == main_y,
            do: "M #{x_fork_start},#{main_y} L #{x_pill_l},#{y}",
            else: "M #{x_fork_start},#{main_y} C 31,#{main_y} 31,#{y} #{x_pill_l},#{y}"

        conv_path =
          if y == main_y,
            do: "M #{x_pill_r},#{y} L #{x_conv_end},#{main_y}",
            else: "M #{x_pill_r},#{y} C 129,#{y} 129,#{main_y} #{x_conv_end},#{main_y}"

        Map.merge(lane, %{
          y: y,
          pill_y: y - div(pill_h, 2),
          fork_path: fork_path,
          conv_path: conv_path
        })
      end)

    {rev_to_mrg_stroke, rev_to_mrg_dash} =
      connector_tone(gates.checks_state, gates.review_state, gates.merge_state)

    adv_path =
      if has_advisory? do
        corner_r = 9

        "M #{x_commit},#{main_y + 4} L #{x_commit},#{adv_y - corner_r} Q #{x_commit},#{adv_y} #{x_commit + corner_r},#{adv_y} L #{x_pill_l - 2},#{adv_y}"
      end

    merge_label =
      case gates.merge_state do
        :merged -> "Merged"
        :closed -> "Closed"
        _ -> "Merge"
      end

    draft_or_empty? =
      group.band == :draft or (gates.checks_state == :empty and group.band != :ended)

    aria_label = mini_flow_aria_label(group, gates)

    %{
      width: width,
      height: height,
      main_y: main_y,
      lane_count: n,
      lanes: lanes_positioned,
      curves_order: Enum.reverse(lanes_positioned),
      gates: gates,
      x_commit: x_commit,
      x_pill_l: x_pill_l,
      pill_w: pill_w,
      pill_h: pill_h,
      x_rev: x_rev,
      x_mrg: x_mrg,
      gate_label_y: gate_label_y,
      merge_label: merge_label,
      draft_or_empty?: draft_or_empty?,
      rev_to_mrg_stroke: rev_to_mrg_stroke,
      rev_to_mrg_dash: rev_to_mrg_dash,
      has_advisory?: has_advisory?,
      adv_y: adv_y,
      adv_label: adv_label,
      adv_path: adv_path,
      show_watch_edge?: show_watch_edge?,
      aria_label: aria_label
    }
  end

  @doc """
  Computes the vertical DAG geometry and branch nodes for the Expanded PR
  Pipeline Flowchart rendered inside the Check Details drawer and Thread
  Inspector (`PrComponents.pr_pipeline/1`).
  """
  @spec expanded_pipeline(map()) :: map()
  def expanded_pipeline(group) when is_map(group) do
    checks = group.checks
    gates = gate_states(group)
    ended_terminal? = group.snapshot.status in [:merged, :closed]
    branch_nodes = build_pipeline_nodes(checks, gates.checks_state, ended_terminal?)

    row_h = 30
    row_gap = 6
    pitch = row_h + row_gap
    pad_top = 8
    pad_bot = 10
    n = length(branch_nodes)
    total_h = pad_top + n * row_h + max(0, n - 1) * row_gap + pad_bot

    rail_paths =
      branch_nodes
      |> Enum.with_index()
      |> Enum.reverse()
      |> Enum.map(fn {node, i} ->
        cy = pad_top + i * pitch + div(row_h, 2)
        l_bend = max(0, cy - 12)
        r_bend = min(total_h, cy + 12)

        %{
          stroke: node.stroke,
          dash: node.dash,
          left_d: "M 12,0 L 12,#{l_bend} C 12,#{cy} 16,#{cy} 28,#{cy}",
          right_d: "M 0,#{cy} C 10,#{cy} 14,#{cy} 14,#{r_bend} L 14,#{total_h}"
        }
      end)

    {bridge_stroke, bridge_dashed?} =
      case gates.checks_state do
        :fail -> {"var(--o-stuck-ink)", false}
        :run -> {"var(--o-graphite)", true}
        :pass -> {"var(--o-live-ink)", false}
        _ -> {"var(--o-line-strong)", true}
      end

    bridge_dash = if bridge_dashed?, do: "3.5 2.5", else: nil

    {rev_down_stroke, rev_down_dash} =
      connector_tone(gates.checks_state, gates.review_state, gates.merge_state)

    origin_node = List.first(branch_nodes)
    origin_stroke = (origin_node && origin_node.stroke) || "var(--o-line-strong)"
    origin_dash = origin_node && origin_node.dash

    advisory = build_pipeline_advisory(checks)

    review_label =
      group.review.label ||
        case gates.review_state do
          :approved -> "Approved"
          :changes -> "Changes requested"
          :needed -> "Review required"
          _ -> "No review required"
        end

    review_sub =
      cond do
        group.review.unresolved <= 0 -> nil
        group.review.truncated? -> "#{group.review.unresolved}+ unresolved threads"
        group.review.unresolved == 1 -> "1 unresolved thread"
        true -> "#{group.review.unresolved} unresolved threads"
      end

    merge_label =
      group.merge.label ||
        case gates.merge_state do
          :merged -> "Merged"
          :closed -> "Closed"
          :conflict -> "Merge conflict"
          :clean -> "Clean"
          _ -> "Waiting"
        end

    merge_sub = if group.auto_merge?, do: "Auto-merge enabled", else: nil

    %{
      branch: group.head_ref || group.repo_slug,
      pr_number: group.pr_number,
      draft?: group.band == :draft,
      ended?: group.band == :ended,
      origin_stroke: origin_stroke,
      origin_dash: origin_dash,
      nodes: branch_nodes,
      total_h: total_h,
      rail_paths: rail_paths,
      bridge_stroke: bridge_stroke,
      bridge_dashed?: bridge_dashed?,
      bridge_dash: bridge_dash,
      advisory: advisory,
      gates: gates,
      rev_down_stroke: rev_down_stroke,
      rev_down_dash: rev_down_dash,
      review_label: review_label,
      review_sub: review_sub,
      merge_label: merge_label,
      merge_sub: merge_sub,
      watchers: group.watchers
    }
  end

  defp build_mini_lanes(checks, checks_state, ended_terminal?) do
    lanes =
      []
      |> maybe_append_lane(checks.failed_count > 0, %{
        kind: :fail,
        count: Integer.to_string(checks.failed_count),
        stroke: "var(--o-stuck-ink)",
        fill: "var(--o-stuck-wash)",
        pill_stroke: "var(--o-stuck-ink)",
        pill_stroke_op: "0.42",
        text_color: "var(--o-stuck-ink)",
        dash: nil
      })
      |> maybe_append_lane(not ended_terminal? and checks.running_count > 0, %{
        kind: :run,
        count: Integer.to_string(checks.running_count),
        stroke: "var(--o-graphite)",
        fill: "var(--o-well)",
        pill_stroke: "var(--o-edge)",
        pill_stroke_op: "0.75",
        text_color: "var(--o-ink-2)",
        dash: "3.5 2.5"
      })
      |> maybe_append_lane(checks.passed_count > 0, %{
        kind: :pass,
        count:
          if(checks.truncated? or checks.capped?,
            do: "#{checks.passed_count}…",
            else: Integer.to_string(checks.passed_count)
          ),
        stroke: "var(--o-live-ink)",
        fill: "var(--o-live-wash)",
        pill_stroke: "var(--o-live-ink)",
        pill_stroke_op: "0.40",
        text_color: "var(--o-live-ink)",
        dash: nil
      })

    case {lanes, checks_state} do
      {[], :fail} ->
        [
          %{
            kind: :fail,
            count: "fail",
            stroke: "var(--o-stuck-ink)",
            fill: "var(--o-stuck-wash)",
            pill_stroke: "var(--o-stuck-ink)",
            pill_stroke_op: "0.42",
            text_color: "var(--o-stuck-ink)",
            dash: nil
          }
        ]

      {[], :run} ->
        [
          %{
            kind: :run,
            count: "…",
            stroke: "var(--o-graphite)",
            fill: "var(--o-well)",
            pill_stroke: "var(--o-edge)",
            pill_stroke_op: "0.75",
            text_color: "var(--o-ink-2)",
            dash: "3.5 2.5"
          }
        ]

      {[], :pass} ->
        [
          %{
            kind: :pass,
            count: "ok",
            stroke: "var(--o-live-ink)",
            fill: "var(--o-live-wash)",
            pill_stroke: "var(--o-live-ink)",
            pill_stroke_op: "0.40",
            text_color: "var(--o-live-ink)",
            dash: nil
          }
        ]

      {[], _} ->
        [
          %{
            kind: :empty,
            count: "0",
            stroke: "var(--o-line-strong)",
            fill: "var(--o-well)",
            pill_stroke: "var(--o-line-strong)",
            pill_stroke_op: "0.95",
            text_color: "var(--o-graphite)",
            dash: "3 2.5"
          }
        ]

      {non_empty, _} ->
        non_empty
    end
  end

  defp maybe_append_lane(list, true, item), do: list ++ [item]
  defp maybe_append_lane(list, false, _item), do: list

  defp build_pipeline_nodes(checks, checks_state, ended_terminal?) do
    max_fail = 4
    max_run = 3

    fail_nodes =
      cond do
        checks.failed != [] ->
          shown =
            checks.failed
            |> Enum.take(max_fail)
            |> Enum.map(fn chk ->
              %{
                kind: :fail,
                name: chk.name,
                mono?: true,
                tag: "failed",
                url: safe_github_url(chk.url),
                toggle_passed?: false,
                stroke: "var(--o-stuck-ink)",
                dash: nil
              }
            end)

          extra = length(checks.failed) - max_fail

          if extra > 0 do
            shown ++
              [
                %{
                  kind: :fail,
                  name: "+#{extra} more failed",
                  mono?: false,
                  tag: "failed",
                  url: nil,
                  toggle_passed?: false,
                  stroke: "var(--o-stuck-ink)",
                  dash: nil
                }
              ]
          else
            shown
          end

        checks.failed_count > 0 or checks_state == :fail ->
          label =
            if checks.failed_count > 0,
              do: "#{checks.failed_count} failed",
              else: "Checks failing"

          [
            %{
              kind: :fail,
              name: label,
              mono?: false,
              tag: "failed",
              url: nil,
              toggle_passed?: false,
              stroke: "var(--o-stuck-ink)",
              dash: nil
            }
          ]

        true ->
          []
      end

    run_nodes =
      cond do
        ended_terminal? ->
          []

        checks.running != [] ->
          shown =
            checks.running
            |> Enum.take(max_run)
            |> Enum.map(fn chk ->
              %{
                kind: :run,
                name: chk.name,
                mono?: true,
                tag: "running",
                url: safe_github_url(chk.url),
                toggle_passed?: false,
                stroke: "var(--o-graphite)",
                dash: "3.5 2.5"
              }
            end)

          extra = length(checks.running) - max_run

          if extra > 0 do
            shown ++
              [
                %{
                  kind: :run,
                  name: "+#{extra} more running",
                  mono?: false,
                  tag: "running",
                  url: nil,
                  toggle_passed?: false,
                  stroke: "var(--o-graphite)",
                  dash: "3.5 2.5"
                }
              ]
          else
            shown
          end

        checks.running_count > 0 or checks_state == :run ->
          label =
            if checks.running_count > 0,
              do: "#{checks.running_count} running",
              else: "Checks running"

          [
            %{
              kind: :run,
              name: label,
              mono?: false,
              tag: "running",
              url: nil,
              toggle_passed?: false,
              stroke: "var(--o-graphite)",
              dash: "3.5 2.5"
            }
          ]

        true ->
          []
      end

    pass_nodes =
      cond do
        checks.passed_count > 0 ->
          pass_text =
            if checks.truncated? or checks.capped? do
              "#{checks.passed_count} of #{checks.total} visible passed"
            else
              "#{checks.passed_count} #{if checks.passed_count == 1, do: "check", else: "checks"} passed"
            end

          [
            %{
              kind: :pass,
              name: pass_text,
              mono?: false,
              tag: if(checks.passed != [], do: "Show", else: nil),
              url: nil,
              toggle_passed?: checks.passed != [],
              stroke: "var(--o-live-ink)",
              dash: nil
            }
          ]

        checks_state == :pass ->
          [
            %{
              kind: :pass,
              name: "Checks passed",
              mono?: false,
              tag: nil,
              url: nil,
              toggle_passed?: false,
              stroke: "var(--o-live-ink)",
              dash: nil
            }
          ]

        true ->
          []
      end

    case fail_nodes ++ run_nodes ++ pass_nodes do
      [] ->
        [
          %{
            kind: :empty,
            name: "No checks reported",
            mono?: false,
            tag: nil,
            url: nil,
            toggle_passed?: false,
            stroke: "var(--o-line-strong)",
            dash: "3 2.5"
          }
        ]

      list ->
        list
    end
  end

  defp build_pipeline_advisory(checks) do
    if checks.advisory_total > 0 do
      failed_items = Enum.filter(checks.advisory, &(&1.state == "failure"))
      passed_count = max(checks.advisory_total - checks.advisory_failed, 0)

      headline =
        case failed_items do
          [first | _] ->
            first.name

          [] ->
            "#{checks.advisory_total} advisory #{if checks.advisory_total == 1, do: "check", else: "checks"}"
        end

      parts =
        []
        |> maybe_append_lane(checks.advisory_failed > 0, "#{checks.advisory_failed} failed")
        |> maybe_append_lane(passed_count > 0, "#{passed_count} passed")

      detail =
        case parts do
          [] -> "Does not block merge"
          list -> "Does not block merge (#{Enum.join(list, ", ")})"
        end

      %{
        headline: headline,
        mono?: failed_items != [],
        detail: detail,
        toggle?: checks.advisory != []
      }
    end
  end

  defp connector_tone(checks_state, review_state, merge_state) do
    cond do
      merge_state == :conflict -> {"var(--o-stuck-ink)", nil}
      merge_state == :merged -> {"var(--o-ink)", nil}
      review_state == :approved and checks_state == :pass -> {"var(--o-live-ink)", nil}
      review_state == :changes -> {"var(--o-turn-ink)", "3 2.5"}
      true -> {"var(--o-line-strong)", "3 2.5"}
    end
  end

  defp mini_flow_aria_label(group, gates) do
    review_words =
      group.review.label ||
        case gates.review_state do
          :approved -> "Approved"
          :changes -> "Changes requested"
          :needed -> "Review required"
          _ -> "No review required"
        end

    merge_words =
      group.merge.label ||
        case gates.merge_state do
          :merged -> "Merged"
          :closed -> "Closed"
          :conflict -> "Merge conflict"
          :clean -> "Clean"
          _ -> "Waiting"
        end

    trunc_note = if group.checks.incomplete?, do: " More checks on GitHub.", else: ""
    checks_part = if group.checks.words != "", do: " #{group.checks.words}.", else: ""

    "Open pipeline and check details for #{group.ref}.#{checks_part} Review #{review_words}. Merge #{merge_words}.#{trunc_note}"
  end

  @doc """
  Builds the 4-stop PR lifecycle flow (`Checks -> Review -> Merge -> Watcher`)
  echoing `WorkerComponents.track/1` so the Check Details drawer, `/prs` rows,
  Project Work rows, and inline thread receipts share one honest pipeline model.

  Each stop carries `%{key, label, state, current?}` where `state` is:
    * `:done` — cleared or completed
    * `:live` — running, ready to merge, or actively watching
    * `:turn` — waiting on review, unresolved threads, draft, or worker slot
    * `:stuck` — failing checks, merge conflict, or paused/errored watcher
    * `:pending` — not yet reached
  """
  @spec flow(map()) :: %{
          stops: [%{key: atom(), label: String.t(), state: atom(), current?: boolean()}],
          gates: [%{key: atom(), label: String.t(), state: atom(), current?: boolean()}],
          connectors: [boolean()],
          watcher_label: String.t(),
          watcher_state: atom(),
          aria_label: String.t()
        }
  def flow(group) when is_map(group) do
    snapshot = group.snapshot
    checks = group.checks
    review = group.review
    merge = group.merge
    ended? = group.band == :ended
    merged? = snapshot.status == :merged

    checks_state =
      cond do
        merged? -> :done
        checks.failed_count > 0 or snapshot.checks_state == :failure -> :stuck
        checks.running_count > 0 or snapshot.checks_state == :pending -> :live
        checks.passed_count > 0 or snapshot.checks_state == :success -> :done
        true -> :pending
      end

    review_state =
      cond do
        merged? -> :done
        snapshot.review_state == :changes_requested or review.unresolved > 0 -> :turn
        snapshot.review_state == :approved -> :done
        snapshot.review_state == :review_required -> :turn
        true -> :pending
      end

    merge_state =
      cond do
        merged? ->
          :done

        merge.mergeable == :conflicting or merge.merge_state == "dirty" ->
          :stuck

        group.band == :ready ->
          :live

        group.is_draft? or merge.merge_state in ["behind", "blocked", "unstable", "has_hooks"] ->
          :turn

        merge.merge_state == "clean" and checks_state == :done and
            review_state in [:done, :pending] ->
          :live

        true ->
          :pending
      end

    {watcher_state, watcher_label} =
      cond do
        Enum.any?(group.failing_watchers, &(not &1.deferred?)) -> {:stuck, "Watcher"}
        Enum.any?(group.failing_watchers, & &1.deferred?) -> {:turn, "Watcher"}
        ended? -> {:done, ended_watcher_label(snapshot.status)}
        true -> {:live, "Watching"}
      end

    current_key =
      cond do
        checks_state in [:stuck, :live] -> :checks
        review_state == :turn -> :review
        merge_state in [:stuck, :turn, :live] -> :merge
        watcher_state in [:stuck, :turn, :live] -> :watcher
        true -> :merge
      end

    gates = [
      %{key: :checks, label: "Checks", state: checks_state, current?: current_key == :checks},
      %{key: :review, label: "Review", state: review_state, current?: current_key == :review},
      %{key: :merge, label: "Merge", state: merge_state, current?: current_key == :merge}
    ]

    stops =
      gates ++
        [
          %{
            key: :watcher,
            label: watcher_label,
            state: watcher_state,
            current?: current_key == :watcher
          }
        ]

    connectors = [
      checks_state == :done,
      checks_state == :done and (review_state == :done or merge_state in [:done, :live]),
      merge_state in [:done, :live]
    ]

    aria_label =
      "Pull request flow: " <>
        Enum.map_join(stops, ", ", fn s -> "#{s.label} #{flow_state_words(s.key, s.state)}" end)

    %{
      stops: stops,
      gates: gates,
      connectors: connectors,
      watcher_label: watcher_label,
      watcher_state: watcher_state,
      aria_label: aria_label
    }
  end

  defp ended_watcher_label(:merged), do: "Merged"
  defp ended_watcher_label(:closed), do: "Closed"
  defp ended_watcher_label(_), do: "Stopped"

  defp flow_state_words(:checks, :done), do: "passed"
  defp flow_state_words(:checks, :stuck), do: "failing"
  defp flow_state_words(:checks, :live), do: "running"
  defp flow_state_words(:checks, _), do: "pending"

  defp flow_state_words(:review, :done), do: "approved"
  defp flow_state_words(:review, :turn), do: "waiting"
  defp flow_state_words(:review, _), do: "pending"

  defp flow_state_words(:merge, :done), do: "merged"
  defp flow_state_words(:merge, :live), do: "ready to merge"
  defp flow_state_words(:merge, :stuck), do: "conflict"
  defp flow_state_words(:merge, :turn), do: "blocked"
  defp flow_state_words(:merge, _), do: "waiting"

  defp flow_state_words(:watcher, :live), do: "active"
  defp flow_state_words(:watcher, :stuck), do: "needs attention"
  defp flow_state_words(:watcher, :turn), do: "waiting for slot"
  defp flow_state_words(:watcher, :done), do: "ended"
  defp flow_state_words(_, _), do: "pending"

  ## Safe data & copy helpers (also used directly by components)

  @doc "Safe map read for `watch.details`, defaulting to `%{}`."
  @spec details(map()) :: map()
  def details(watch) when is_map(watch) do
    case Map.get(watch, :details) do
      %{} = map -> map
      _ -> %{}
    end
  end

  def details(_), do: %{}

  @doc "Display title for a PR watch, falling back to `owner/repo #N`."
  @spec pr_title(map()) :: String.t()
  def pr_title(watch) do
    case details(watch)["title"] do
      title when is_binary(title) ->
        case String.trim(title) do
          "" -> pr_ref(watch)
          trimmed -> trimmed
        end

      _ ->
        pr_ref(watch)
    end
  end

  @doc "Whether `watch` has a distinct GitHub PR title."
  @spec has_title?(map()) :: boolean()
  def has_title?(watch) do
    case details(watch)["title"] do
      title when is_binary(title) -> String.trim(title) != ""
      _ -> false
    end
  end

  @doc "`owner/repo #N` reference."
  @spec pr_ref(map()) :: String.t()
  def pr_ref(watch), do: "#{watch.repo_slug} ##{watch.pr_number}"

  @doc "Canonical GitHub PR URL."
  @spec pr_href(map()) :: String.t()
  def pr_href(watch), do: "https://github.com/#{watch.repo_slug}/pull/#{watch.pr_number}"

  @doc "A row of `/prs` as one line of text, for a question about the page."
  @spec row_text(map()) :: String.t()
  def row_text(group) do
    owner = group.primary_watcher

    AskPage.line(
      [
        group.ref,
        if(group.has_title?, do: String.slice(group.title, 0, 100)),
        "Project: " <> (group.project_name || group.project_slug || "none")
      ] ++
        Enum.reject(ask_facts(group), &String.starts_with?(&1, "Commit: ")) ++
        [owner && "Owner: " <> owner.name, "Machine: " <> machines(group)]
    )
  end

  @doc "The machines that watch it, by name."
  @spec machines(map()) :: String.t()
  def machines(%{machines: [_ | _] = names}), do: Enum.join(names, ", ")
  def machines(_group), do: Instances.name()

  @doc """
  What `OnticWeb.AskSheet` asks the owner of the pull request about. A title that only a linked
  machine told is for the page alone, so no agent gets it.
  """
  @spec ask_subject(map()) :: map()
  def ask_subject(group) do
    owner = group.primary_watcher

    %{
      about: "pull request " <> group.ref,
      title: if(group.has_title? and not group.title_there?, do: group.title),
      link: group.href,
      hint: ask_hint(group.lamp.code),
      facts: ask_facts(group),
      to: %{name: owner.name, slug: owner.slug, instance: owner[:instance]},
      worker: owner[:ref] && %{ref: owner.ref, instance: owner[:instance]},
      project: group.project_slug,
      domain: group.domain,
      checks: ask_checks(group)
    }
  end

  # The pill follows checks that still run (`OnticWeb.AskChecks`). Right after a push GitHub
  # says that they run and counts none yet.
  defp ask_checks(%{band: band, checks: checks, snapshot: snapshot} = group)
       when band != :ended and (checks.running_count > 0 or snapshot.checks_state == :pending),
       do: %{
         repo: group.repo_slug,
         number: group.pr_number,
         instance: if(group[:remote?], do: group.instance),
         sha: Map.get(snapshot, :head_sha)
       }

  defp ask_checks(_group), do: nil

  defp ask_hint(code) when code in [:changes_requested, :unresolved],
    do: "What does the review ask for?"

  defp ask_hint(code) when code in [:running, :waiting, :deferred, :draft, :watching],
    do: "How is this going?"

  defp ask_hint(code) when code in [:ready, :passing, :review_required],
    do: "Is this ready to merge?"

  defp ask_hint(:conflict), do: "Can you solve the merge conflict?"
  defp ask_hint(:merged), do: "What did this change?"
  defp ask_hint(:closed), do: "Why was this closed?"
  defp ask_hint(_stuck), do: "What is holding this up?"

  defp ask_facts(%{checks: checks} = group) do
    commit = Map.get(group.snapshot, :head_sha)

    counts =
      for {count, word} <- [
            {checks.failed_count, "failed"},
            {checks.running_count, "running"},
            {checks.passed_count, "passed"}
          ],
          count > 0,
          do: "#{count} #{word}"

    [
      "State: " <> group.lamp.words,
      if(commit, do: "Commit: " <> String.slice(commit, 0, 12)),
      if(counts != [], do: "Checks: " <> Enum.join(counts, ", ")),
      if(group.review.label, do: "Review: " <> group.review.label),
      # GitHub works it out again after each push, and never for one that ended.
      if(group.merge.label && group.band != :ended && group.snapshot.mergeable != :unknown,
        do: "Merge: " <> group.merge.label
      )
    ]
    |> Enum.reject(&is_nil/1)
  end

  @doc "Returns `url` only when it is a safe `https://github.com/...` URL, else `nil`."
  @spec safe_github_url(term()) :: String.t() | nil
  def safe_github_url(url) when is_binary(url) do
    if String.starts_with?(url, "https://github.com/"), do: url, else: nil
  end

  def safe_github_url(_), do: nil

  @doc "Timestamp of the newest successful GitHub read on `watch`, or `nil`."
  @spec last_succeeded_at(map()) :: DateTime.t() | nil
  def last_succeeded_at(watch) when is_map(watch) do
    if Map.has_key?(watch, :last_succeeded_at) do
      watch.last_succeeded_at
    else
      if is_nil(watch.error) and watch.status not in [:paused, :errored],
        do: watch.last_checked_at
    end
  end

  @doc "Meaningful state-change time for stable row ordering (never `updated_at`)."
  @spec state_changed_at(map()) :: DateTime.t()
  def state_changed_at(watch) when is_map(watch) do
    Map.get(watch, :state_changed_at) || watch.inserted_at || ~U[1970-01-01 00:00:00Z]
  end

  @doc "Whether `watch` has a polling error, delivery error, or paused access."
  @spec errored?(map()) :: boolean()
  def errored?(watch) do
    watch.status in [:paused, :errored] or (is_binary(watch.error) and watch.error != "")
  end

  @doc "Whether `watch` is in a terminal state."
  @spec ended?(map()) :: boolean()
  def ended?(watch), do: watch.status in [:merged, :closed, :stopped]

  @doc "Whether `watch` has a deferred worker-slot delivery note rather than a hard failure."
  @spec delivery_deferred?(map()) :: boolean()
  def delivery_deferred?(%{status: :active, error: err}) when is_binary(err) and err != "" do
    down = String.downcase(err)

    String.contains?(down, "slot") or String.contains?(down, "busy") or
      String.contains?(down, "capacity")
  end

  def delivery_deferred?(_), do: false

  @doc "Whether `watch` has a wake delivery error on an otherwise active watch."
  @spec wake_failed?(map()) :: boolean()
  def wake_failed?(%{status: :active, error: err} = watch) when is_binary(err) and err != "" do
    not delivery_deferred?(watch) and
      (String.contains?(String.downcase(err), "deliver") or
         String.contains?(String.downcase(err), "session") or
         String.contains?(String.downcase(err), "wake"))
  end

  def wake_failed?(_), do: false

  @doc """
  Strict merge-readiness rule: active, succeeded read, `mergeable == :mergeable`,
  `merge_state == "clean"`, explicitly non-draft, no failing/pending relevant
  checks, no requested changes or required review, zero unresolved threads, and
  complete upstream check & review data.
  """
  @spec merge_ready?(map(), [map()]) :: boolean()
  def merge_ready?(snapshot, watchers \\ []) do
    d = details(snapshot)
    any_errored? = errored?(snapshot) or Enum.any?(watchers, &errored?/1)

    snapshot.status == :active and
      not any_errored? and
      not is_nil(last_succeeded_at(snapshot)) and
      snapshot.mergeable == :mergeable and
      d["merge_state"] == "clean" and
      d["is_draft"] == false and
      snapshot.checks_state not in [:failure, :pending] and
      int_val(d["required_failed"]) == 0 and
      int_val(d["required_pending"]) == 0 and
      snapshot.review_state not in [:changes_requested, :review_required] and
      int_val(d["unresolved_threads"]) == 0 and
      d["checks_truncated"] != true and
      d["review_threads_truncated"] != true
  end

  @doc "Human-readable error text for a paused/errored watch."
  @spec pr_error_words(map()) :: String.t()
  def pr_error_words(%{status: :paused}),
    do: "GitHub could not find this pull request or access was lost."

  def pr_error_words(%{error: err} = w) when is_binary(err) and err != "" do
    cond do
      delivery_deferred?(w) ->
        "Waiting for a free worker slot."

      String.contains?(String.downcase(err), "timeout") or
          String.contains?(String.downcase(err), "github") ->
        "GitHub didn't answer. Ontic will try again."

      true ->
        err
    end
  end

  def pr_error_words(_), do: "GitHub didn't answer. Ontic will try again."

  @doc """
  Diagnose payload for a PR watch failure.

  Security boundary: NEVER includes GitHub-authored display strings
  (`title`, `head_ref`, check names, or check URLs).
  """
  @spec pr_failure(map(), String.t()) :: map()
  def pr_failure(watch, page \\ "/prs") do
    Diagnose.failure(
      what: "Polling pull request #{watch.repo_slug} ##{watch.pr_number}",
      error: raw_error_for_diagnose(watch),
      at: watch.last_checked_at || watch.updated_at || DateTime.utc_now(),
      records: [{"pr_watch", Map.get(watch, :remote_id) || watch.id}],
      modules: ["Ontic.PrWatcher", "Ontic.PrWatcher.Poller", "Ontic.Jobs.PrWatchPoll"],
      page: page
    )
  end

  defp raw_error_for_diagnose(%{error: err}) when is_binary(err) and err != "", do: err
  defp raw_error_for_diagnose(%{status: :paused}), do: "GitHub returned not found or access lost."
  defp raw_error_for_diagnose(_), do: "GitHub did not answer."

  @doc "Concise comma list of active wake triggers for a watcher row."
  @spec wakes_short([String.t()] | nil, atom()) :: String.t()
  def wakes_short(wake_on, target_kind \\ :agent)

  def wakes_short(wake_on, target_kind) when is_list(wake_on) do
    words =
      wake_on
      |> Enum.map(&Map.get(@wake_words, &1))
      |> Enum.reject(&is_nil/1)

    case words do
      [] ->
        if target_kind == :worker,
          do: "Merge or close only, if not its own",
          else: "Merge or close only"

      list ->
        list
        |> Enum.join(", ")
        |> capitalize_first()
    end
  end

  def wakes_short(_, target_kind), do: wakes_short([], target_kind)

  @doc """
  Honest helper sentence explaining terminal wake behavior in Watch PR and
  Edit triggers sheets.
  """
  @spec terminal_wake_copy(atom() | nil, String.t() | nil, [String.t()]) :: String.t()
  def terminal_wake_copy(:worker, _name, []) do
    "Only a merge or close will wake this worker, and not of its own PR."
  end

  def terminal_wake_copy(:worker, _name, _wake_on) do
    "This worker also hears when this PR merges or closes, unless it is its own."
  end

  def terminal_wake_copy(_kind, name, []) do
    who = non_empty(name) || "This target"
    "Only a merge or close will wake #{who}."
  end

  def terminal_wake_copy(_kind, name, _wake_on) do
    who = non_empty(name) || "This target"
    "#{who} also hears when this PR merges or closes."
  end

  @doc "Builds check strip glyphs, grouped lists, counts, words, and aria label."
  @spec build_checks(map(), DateTime.t() | nil) :: map()
  def build_checks(watch, succeeded_at \\ nil) do
    d = details(watch)
    succeeded = succeeded_at || last_succeeded_at(watch)
    normalized = normalize_checks(d["checks"])
    {relevant_items, advisory_items} = Enum.split_with(normalized, &(not &1.advisory))

    failed_items = relevant_items |> Enum.filter(&(&1.state == "failure")) |> sort_by_name()
    running_items = relevant_items |> Enum.filter(&(&1.state == "pending")) |> sort_by_name()
    passed_items = relevant_items |> Enum.filter(&(&1.state == "success")) |> sort_by_name()
    advisory_sorted = sort_checks(advisory_items)

    failed_count = max(int_val(d["required_failed"]), length(failed_items))
    running_count = max(int_val(d["required_pending"]), length(running_items))
    passed_count = max(int_val(d["required_passed"]), length(passed_items))
    relevant_total = failed_count + running_count + passed_count

    advisory_total = max(int_val(d["advisory_total"]), length(advisory_sorted))

    advisory_failed =
      max(
        int_val(d["advisory_failed"]),
        Enum.count(advisory_sorted, &(&1.state == "failure"))
      )

    checks_total = int_val(d["checks_total"])
    checks_shown = int_val(d["checks_shown"], length(normalized))
    truncated? = d["checks_truncated"] == true

    capped? =
      d["checks_capped"] == true or
        (checks_total > 0 and checks_shown > 0 and checks_total > checks_shown)

    ordered_relevant = failed_items ++ running_items ++ passed_items

    {strip, overflow_label} =
      build_strip(
        ordered_relevant,
        failed_count,
        running_count,
        passed_count,
        watch.checks_state,
        truncated?,
        capped?,
        checks_total
      )

    incomplete? = truncated? or capped?
    ended_terminal? = Map.get(watch, :status) in [:merged, :closed]
    effective_running = if ended_terminal?, do: 0, else: running_count
    effective_total = failed_count + effective_running + passed_count

    words =
      check_words(
        failed_count,
        effective_running,
        passed_count,
        effective_total,
        watch.checks_state,
        succeeded,
        incomplete?,
        ended_terminal?
      )

    aria_label =
      check_aria_label(
        passed_count,
        failed_count,
        effective_running,
        effective_total,
        watch.checks_state,
        succeeded,
        truncated?,
        capped?,
        ended_terminal?
      )

    %{
      items: normalized,
      failed: failed_items,
      running: running_items,
      passed: passed_items,
      advisory: advisory_sorted,
      strip: strip,
      overflow_label: overflow_label,
      truncated?: truncated?,
      capped?: capped?,
      incomplete?: incomplete?,
      total: if(checks_total > 0, do: checks_total, else: relevant_total + advisory_total),
      shown: checks_shown,
      relevant_total: relevant_total,
      failed_count: failed_count,
      running_count: running_count,
      passed_count: passed_count,
      advisory_total: advisory_total,
      advisory_failed: advisory_failed,
      basis: non_empty(d["check_basis"]),
      words: words,
      aria_label: aria_label
    }
  end

  ## Internal grouping & context

  # As `Ontic.Threads.domain/3` has it.
  defp own_domain(%{domain: :personal}, _logins), do: :personal
  defp own_domain(thread, logins), do: Map.get(logins, {thread.harness, thread.profile}, :work)

  defp build_context(projects, threads, workers, agents, focus) do
    projects_by_id = Map.new(projects, &{&1.id, &1})

    projects_by_repo =
      for p <- projects,
          is_binary(p.repo_key),
          slug = p.repo_key |> String.trim() |> String.downcase(),
          slug != "",
          into: %{} do
        {slug, p}
      end

    projects_by_lead =
      for p <- projects, is_binary(p.lead_agent_id), into: %{} do
        {p.lead_agent_id, p}
      end

    %{
      focus: focus,
      projects: projects,
      projects_by_id: projects_by_id,
      projects_by_repo: projects_by_repo,
      projects_by_lead: projects_by_lead,
      threads_by_id: Map.new(threads, &{&1.id, &1}),
      workers_by_ref: Map.new(workers, &{&1.ticket_ref, &1}),
      agents_by_id: Map.new(agents, &{&1.id, &1})
    }
  end

  defp empty_context(project) do
    projects = List.wrap(project)
    build_context(projects, [], [], [], :all)
  end

  defp load_minimal_context(watches, project) do
    thread_ids = for w <- watches, w.target_kind == :thread, uniq: true, do: w.target_ref
    agent_ids = for w <- watches, w.target_kind == :agent, uniq: true, do: w.target_ref
    worker_refs = for w <- watches, w.target_kind == :worker, uniq: true, do: w.target_ref

    threads =
      if thread_ids == [] do
        []
      else
        Repo.all(
          from t in Thread,
            where: t.id in ^thread_ids,
            select: %{
              id: t.id,
              title: t.title,
              agent_id: t.agent_id,
              project_id: t.project_id,
              archived_at: t.archived_at
            }
        )
      end

    all_agent_ids = Enum.uniq(agent_ids ++ Enum.map(threads, & &1.agent_id))

    agents =
      if all_agent_ids == [] do
        []
      else
        Repo.all(
          from a in Agent,
            where: a.id in ^all_agent_ids,
            select: %{
              id: a.id,
              slug: a.slug,
              name: a.name,
              kind: a.kind,
              project_id: a.project_id,
              icon_shape: a.icon_shape,
              icon_hue: a.icon_hue
            }
        )
      end

    workers =
      if worker_refs == [] do
        []
      else
        Repo.all(
          from w in Worker,
            where: w.ticket_ref in ^worker_refs,
            select: %{
              ticket_ref: w.ticket_ref,
              title: w.title,
              project_id: w.project_id,
              domain: w.domain,
              started_by_agent_id: w.started_by_agent_id,
              icon_shape: w.icon_shape,
              icon_hue: w.icon_hue,
              stopped_at: w.stopped_at,
              merged_at: w.merged_at
            }
        )
      end

    projects =
      case project do
        %Project{} = p ->
          [
            %{
              id: p.id,
              slug: p.slug,
              name: p.name,
              domain: p.domain,
              space_id: p.space_id,
              repo_key: p.repo_key,
              lead_agent_id: p.lead_agent_id
            }
          ]

        _ ->
          []
      end

    build_context(projects, threads, workers, agents, :all)
  end

  defp watch_visible?(watch, ctx, focus) do
    repo_project = ctx.projects_by_repo[String.downcase(watch.repo_slug)]

    domain_for_focus =
      if repo_project do
        DomainFocus.project_domain(repo_project.domain, repo_project.space_id, focus)
      else
        watch.domain
      end

    DomainFocus.matches?(domain_for_focus, focus)
  end

  defp group_watches(watches, ctx, now, instance \\ nil) do
    watches
    |> Enum.group_by(fn w -> {String.downcase(w.repo_slug), w.pr_number} end)
    |> Enum.map(fn {_key, pr_watches} ->
      {ended_ws, live_ws} = Enum.split_with(pr_watches, &ended?/1)
      selected = if live_ws != [], do: live_ws, else: ended_ws
      build_group(selected, ctx, now, instance)
    end)
    |> Enum.sort_by(&sort_key/1)
  end

  defp build_group(watches, ctx, now, instance) do
    watchers = watches |> Enum.map(&build_watcher(&1, ctx)) |> by_need()
    snapshot = pick_snapshot(watches)
    repo_project = ctx.projects_by_repo[String.downcase(snapshot.repo_slug)]

    project_slugs =
      (List.wrap(repo_project && repo_project.slug) ++
         Enum.flat_map(watchers, &List.wrap(&1.project_slug)))
      |> Enum.uniq()

    assemble(
      watchers,
      %{
        remote?: false,
        instance: instance,
        machines: List.wrap(instance),
        down: false,
        domain: snapshot.domain,
        project_slug: (repo_project && repo_project.slug) || List.first(project_slugs),
        project_name: repo_project && repo_project.name,
        project_slugs: project_slugs
      },
      now
    )
  end

  defp by_need(watchers),
    do: Enum.sort_by(watchers, &{watcher_severity(&1.watch), String.downcase(&1.name)})

  # One pull request as the pages draw it, from those who watch it, what needs a hand first.
  # `place` says on which machines and of which project it is.
  defp assemble([primary | _] = watchers, place, now) do
    watches = Enum.map(watchers, & &1.watch)
    snapshot = pick_snapshot(watches)
    # The machine that read it last may not have sent the title yet.
    titled = Enum.find([snapshot | watches], snapshot, &has_title?/1)
    d = details(snapshot)
    succeeded_at = newest_datetime(Enum.map(watches, &last_succeeded_at/1))
    checks = build_checks(snapshot, succeeded_at)
    band = compute_band(snapshot, watchers, checks, d)
    lamp = primary_lamp(snapshot, watchers, checks, d, band)
    active = Enum.filter(watches, &(&1.status == :active))

    changed_at =
      watches
      |> Enum.map(&state_changed_at/1)
      |> newest_datetime() || ~U[1970-01-01 00:00:00Z]

    group =
      Map.merge(place, %{
        id: primary.watch_id,
        key: {String.downcase(snapshot.repo_slug), snapshot.pr_number},
        repo_slug: snapshot.repo_slug,
        pr_number: snapshot.pr_number,
        title: pr_title(titled),
        has_title?: has_title?(titled),
        ref: pr_ref(snapshot),
        href: pr_href(snapshot),
        title_there?: is_map_key(titled, :remote_id),
        head_ref: non_empty(details(titled)["head_ref"]),
        is_draft?: d["is_draft"] == true,
        auto_merge?: d["auto_merge"] == true,
        snapshot: snapshot,
        primary_watch: primary.watch,
        primary_watcher: primary,
        extra_watchers_count: length(watchers) - 1,
        watchers: watchers,
        watch_ids: Enum.map(watches, & &1.id),
        failing_watchers: Enum.filter(watchers, &errored?(&1.watch)),
        band: band,
        severity: group_severity(band, lamp.code),
        state_changed_at: changed_at,
        lamp: lamp,
        checks: checks,
        review: build_review(snapshot, d),
        merge: build_merge(snapshot, d),
        last_succeeded_at: succeeded_at,
        last_checked_at: newest_datetime(Enum.map(watches, & &1.last_checked_at)),
        next_check_at: earliest_datetime(Enum.map(active, & &1.next_check_at)),
        expires_at: newest_datetime(Enum.map(active, & &1.expires_at)),
        stale?: poll_overdue?(watches, now)
      })

    Map.put(group, :flow, flow(group))
  end

  @doc """
  One group for each pull request, also when several machines watch it. As on one machine, those
  who still watch it count before those whose watch ended.
  """
  @spec join_machines([map()], DateTime.t()) :: [map()]
  def join_machines(groups, now) do
    groups |> Enum.group_by(& &1.key) |> Enum.map(fn {_key, same} -> join(same, now) end)
  end

  defp join([one], _now), do: one

  defp join(same, now) do
    {ended, live} = Enum.split_with(same, &(&1.band == :ended))

    case Enum.sort_by(if(live == [], do: ended, else: live), &{&1.remote?, &1.instance}) do
      [one] ->
        one

      # This machine's own row comes first, and says what the project is called here.
      [first | _] = several ->
        named = Enum.find(several, first, & &1.project_slug)

        several
        |> Enum.flat_map(& &1.watchers)
        |> by_need()
        |> assemble(
          %{
            remote?: first.remote?,
            instance: first.instance,
            machines: Enum.map(several, &(&1.instance || Instances.name())),
            down: Enum.all?(several, & &1.down),
            domain: first.domain,
            project_slug: named.project_slug,
            project_name: named.project_name,
            project_slugs: several |> Enum.flat_map(& &1.project_slugs) |> Enum.uniq()
          },
          now
        )
        |> Map.put(:details_loaded?, Enum.all?(several, &(&1[:details_loaded?] == true)))
    end
  end

  @doc "Whether the owner can change from here what wakes the `watcher`."
  @spec editable?(map()) :: boolean()
  def editable?(watcher), do: watcher[:remote?] != true or watcher.can_edit_wake?

  @doc """
  The `group` of the board with every check of this machine's watches. A linked machine sent all
  that it tells already.
  """
  @spec whole(map(), DateTime.t()) :: map()
  def whole(group, now \\ DateTime.utc_now()) do
    {there, here} = Enum.split_with(group.watchers, &(&1[:remote?] == true))

    with false <- group[:details_loaded?] == true,
         [%{watch_id: id} | _] <- here,
         {:ok, %{group: full}} <- load_detail(id, now: now) do
      join_there(full, group, there, now)
    else
      _whole_or_gone -> group
    end
  end

  defp join_there(full, _group, [], _now), do: full

  defp join_there(full, group, there, now) do
    machines = group.machines -- [Instances.name()]

    assemble(
      by_need(full.watchers ++ there),
      %{
        remote?: false,
        instance: group.instance,
        machines: [Instances.name() | machines],
        down: false,
        domain: group.domain,
        project_slug: group.project_slug,
        project_name: group.project_name,
        project_slugs: group.project_slugs
      },
      now
    )
    |> Map.put(:details_loaded?, true)
  end

  # `said` holds what the page asked that machine for, by the id of a watch here.
  defp from_remote_group(remote, now, said \\ %{}) do
    synthetic_watches =
      Enum.map(remote.watches, fn w ->
        %{
          id: w.id,
          remote_id: w.remote_id,
          instance: remote.instance,
          down: remote.down,
          repo_slug: w.repo_slug,
          pr_number: w.pr_number,
          domain: w.domain,
          target_kind: w.target_kind,
          target_ref: w.target_ref,
          target_name: w.target_name,
          target_mark: w.target_mark,
          target_path: w.target_path,
          target_slug: w.target_slug,
          project: w.project,
          status: w.status,
          checks_state: w.checks_state,
          review_state: w.review_state,
          mergeable: w.mergeable,
          head_sha: w.head_sha,
          wake_on: w.wake_on,
          can_edit_wake?: w.can_edit_wake?,
          error:
            if(w.has_error,
              do: said[w.id][:error] || "Remote watch reported an error.",
              else: nil
            ),
          details:
            Map.merge(told(said[w.id], w), %{
              "is_draft" => w.is_draft,
              "merge_state" => w.merge_state,
              "required_failed" => w.required_failed,
              "required_pending" => w.required_pending,
              "required_passed" => w.required_passed,
              "advisory_total" => w.advisory_total,
              "advisory_failed" => w.advisory_failed,
              "unresolved_threads" => w.unresolved_threads,
              "checks_total" => w.checks_total,
              "checks_shown" => w.checks_shown,
              "checks_truncated" => w.checks_truncated,
              "checks_capped" => w.checks_capped,
              "review_threads_truncated" => w.review_threads_truncated
            }),
          last_checked_at: w.last_checked_at,
          last_succeeded_at: w.last_succeeded_at,
          state_changed_at: w.state_changed_at,
          next_check_at: w.next_check_at,
          expires_at: w.expires_at,
          inserted_at: w.inserted_at,
          updated_at: w.updated_at
        }
      end)

    watchers =
      synthetic_watches
      |> Enum.map(fn w ->
        %{
          watch: w,
          watch_id: w.id,
          remote?: true,
          remote_id: w.remote_id,
          instance: remote.instance,
          down: remote.down,
          target_kind: w.target_kind,
          target_ref: w.target_ref,
          target_key: "peer:#{remote.instance}:#{w.target_kind}:#{w.target_ref}",
          name: w.target_name,
          ref: if(w.target_kind == :worker, do: w.target_ref),
          mark: w.target_mark,
          path: w.target_path,
          slug: w.target_slug,
          available?: not remote.down,
          project_slug: w.project,
          wake_on: w.wake_on || [],
          can_edit_wake?: w.can_edit_wake?,
          wakes_short: wakes_short(w.wake_on, w.target_kind),
          errored?: errored?(w),
          deferred?: false,
          wake_failed?: false,
          error_words: if(errored?(w), do: pr_error_words(w), else: nil)
        }
      end)
      |> by_need()

    project_slugs =
      (List.wrap(remote.project) ++ Enum.flat_map(watchers, &List.wrap(&1.project_slug)))
      |> Enum.uniq()

    assemble(
      watchers,
      %{
        remote?: true,
        instance: remote.instance,
        machines: [remote.instance],
        down: remote.down,
        domain: remote.domain,
        project_slug: remote.project || List.first(project_slugs),
        project_name: remote.project,
        project_slugs: project_slugs
      },
      now
    )
  end

  # Failed checks count only for the commit and the result that its row shows now.
  defp told(nil, _watch), do: %{}

  defp told(said, watch) do
    failed =
      if {said.head_sha, said.checks_state} == {watch.head_sha, watch.checks_state},
        do: said.failed,
        else: []

    Map.merge(said.details, %{"checks" => failed})
  end

  defp pick_snapshot(watches) do
    succeeded = Enum.filter(watches, &(not is_nil(last_succeeded_at(&1))))

    case succeeded do
      [] ->
        Enum.max_by(
          watches,
          &((&1.last_checked_at || &1.inserted_at || ~U[1970-01-01 00:00:00Z])
            |> DateTime.to_unix(:microsecond))
        )

      list ->
        Enum.max_by(list, &DateTime.to_unix(last_succeeded_at(&1), :microsecond))
    end
  end

  defp build_watcher(watch, ctx) do
    target = resolve_target({watch.target_kind, watch.target_ref}, ctx)

    %{
      watch: watch,
      watch_id: watch.id,
      target_kind: watch.target_kind,
      target_ref: watch.target_ref,
      target_key: "#{watch.target_kind}:#{watch.target_ref}",
      name: target.name,
      ref: target[:ref],
      mark: target.mark,
      path: target.path,
      slug: target.slug,
      available?: target.available?,
      project_slug: target[:project_slug],
      wake_on: watch.wake_on || [],
      wakes_short: wakes_short(watch.wake_on, watch.target_kind),
      errored?: errored?(watch),
      deferred?: delivery_deferred?(watch),
      wake_failed?: wake_failed?(watch),
      error_words: if(errored?(watch), do: pr_error_words(watch), else: nil)
    }
  end

  defp resolve_target({:agent, id}, ctx) do
    case ctx.agents_by_id[id] do
      %{} = agent ->
        proj =
          (agent.project_id && ctx.projects_by_id[agent.project_id]) ||
            ctx.projects_by_lead[agent.id]

        %{
          name: agent.name,
          mark: Icon.mark_for(agent),
          path: "/chat/" <> agent.slug,
          slug: agent.slug,
          available?: true,
          project_slug: proj && proj.slug
        }

      nil ->
        gone(:agent, id)
    end
  end

  defp resolve_target({:thread, id}, ctx) do
    case ctx.threads_by_id[id] do
      %{} = thread ->
        agent = ctx.agents_by_id[thread.agent_id]
        proj = thread.project_id && ctx.projects_by_id[thread.project_id]
        name = Thread.display_title(thread.title) || (agent && agent.name) || "Thread"

        %{
          name: name,
          mark: if(agent, do: Icon.mark_for(agent), else: :harness),
          path: "/chat/" <> thread.id,
          slug: thread.id,
          available?: is_nil(thread.archived_at),
          project_slug: proj && proj.slug
        }

      nil ->
        gone(:thread, id)
    end
  end

  defp resolve_target({:worker, ref}, ctx) do
    case ctx.workers_by_ref[ref] do
      %{} = worker ->
        proj = worker.project_id && ctx.projects_by_id[worker.project_id]
        available? = is_nil(worker.stopped_at)

        %{
          name: worker.title || Workers.subject(ref),
          ref: ref,
          mark: Icon.mark_for(worker),
          path: "/chat/" <> ref,
          slug: ref,
          available?: available?,
          project_slug: proj && proj.slug
        }

      nil ->
        :worker |> gone(ref) |> Map.put(:ref, ref)
    end
  end

  defp gone(kind, ref),
    do: %{name: PrWatcher.gone(kind, ref), mark: nil, path: nil, slug: nil, available?: false}

  # A worker whose change merged can still watch while its session is live.
  defp live_workers do
    from s in Ontic.Sessions.Session,
      where: s.kind == :worker and s.status != :ended and not is_nil(s.ticket_ref),
      select: s.ticket_ref
  end

  # A thread of a linked machine goes by the name its watches came with.
  defp linked_target_label(key, options) do
    case {List.keyfind(options, key, 1), String.split(key, ":", parts: 4)} do
      {{name, _key}, _parts} -> name
      {nil, ["peer", instance, _kind, _ref]} -> "a thread on #{instance}"
      _other -> nil
    end
  end

  defp target_label_for_key("agent:" <> id, ctx), do: resolve_target({:agent, id}, ctx).name
  defp target_label_for_key("thread:" <> id, ctx), do: resolve_target({:thread, id}, ctx).name
  defp target_label_for_key("worker:" <> ref, ctx), do: resolve_target({:worker, ref}, ctx).name
  defp target_label_for_key(_, _ctx), do: nil

  defp compute_band(snapshot, watchers, checks, d) do
    cond do
      Enum.all?(watchers, &ended?(&1.watch)) ->
        :ended

      Enum.any?(watchers, &(errored?(&1.watch) and not delivery_deferred?(&1.watch))) ->
        :attention

      snapshot.mergeable == :conflicting or d["merge_state"] == "dirty" ->
        :attention

      snapshot.checks_state == :failure or checks.failed_count > 0 ->
        :attention

      snapshot.review_state == :changes_requested ->
        :attention

      int_val(d["unresolved_threads"]) > 0 ->
        :attention

      d["is_draft"] == true ->
        :draft

      merge_ready?(snapshot, Enum.map(watchers, & &1.watch)) ->
        :ready

      true ->
        :in_progress
    end
  end

  defp primary_lamp(snapshot, watchers, checks, d, band) do
    watch_list = Enum.map(watchers, & &1.watch)

    cond do
      band == :ended ->
        case snapshot.status do
          :merged -> %{kind: "done", words: "Merged", code: :merged}
          :closed -> %{kind: "quiet", words: "Closed", code: :closed}
          _ -> %{kind: "quiet", words: "Stopped", code: :stopped}
        end

      Enum.any?(watch_list, &(&1.status == :paused)) ->
        %{kind: "stuck", words: "Paused", code: :paused}

      Enum.any?(watch_list, &(&1.status == :errored)) ->
        %{kind: "stuck", words: "Access error", code: :errored}

      Enum.any?(watch_list, &wake_failed?/1) ->
        %{kind: "stuck", words: "Wake failed", code: :wake_failed}

      Enum.any?(watch_list, &(errored?(&1) and not delivery_deferred?(&1))) ->
        %{kind: "stuck", words: "Check failed", code: :poll_error}

      snapshot.mergeable == :conflicting or d["merge_state"] == "dirty" ->
        %{kind: "stuck", words: "Merge conflict", code: :conflict}

      snapshot.checks_state == :failure or checks.failed_count > 0 ->
        %{kind: "stuck", words: "Checks failing", code: :checks_failed}

      snapshot.review_state == :changes_requested ->
        %{kind: "turn", words: "Changes requested", code: :changes_requested}

      int_val(d["unresolved_threads"]) > 0 ->
        n = int_val(d["unresolved_threads"])
        suffix = if d["review_threads_truncated"] == true, do: "+", else: ""
        %{kind: "turn", words: "#{n}#{suffix} unresolved", code: :unresolved}

      band == :draft ->
        %{kind: "quiet", words: "Draft", code: :draft}

      band == :ready ->
        %{kind: "live", words: "Ready to merge", code: :ready}

      Enum.any?(watch_list, &delivery_deferred?/1) ->
        %{kind: "quiet", words: "Waiting for worker slot", code: :deferred}

      is_nil(last_succeeded_at(snapshot)) and is_nil(snapshot.checks_state) ->
        %{kind: "quiet", words: "Waiting for first check", code: :waiting}

      snapshot.checks_state == :pending or checks.running_count > 0 ->
        %{kind: "quiet", words: "Checks running", code: :running}

      d["merge_state"] == "behind" ->
        %{kind: "quiet", words: "Behind base", code: :behind}

      d["merge_state"] == "blocked" ->
        %{kind: "quiet", words: "Blocked", code: :blocked}

      snapshot.review_state == :review_required ->
        %{kind: "quiet", words: "Review required", code: :review_required}

      snapshot.checks_state == :success ->
        %{kind: "live", words: "Checks passing", code: :passing}

      true ->
        %{kind: "quiet", words: "Watching", code: :watching}
    end
  end

  defp watcher_severity(watch) do
    cond do
      watch.status == :paused -> 0
      watch.status == :errored -> 1
      wake_failed?(watch) -> 2
      errored?(watch) and not delivery_deferred?(watch) -> 3
      delivery_deferred?(watch) -> 4
      watch.status == :active -> 5
      true -> 6
    end
  end

  defp group_severity(:attention, :paused), do: 0
  defp group_severity(:attention, :errored), do: 1
  defp group_severity(:attention, :wake_failed), do: 2
  defp group_severity(:attention, :poll_error), do: 3
  defp group_severity(:attention, :conflict), do: 4
  defp group_severity(:attention, :checks_failed), do: 5
  defp group_severity(:attention, :changes_requested), do: 6
  defp group_severity(:attention, :unresolved), do: 7
  defp group_severity(:in_progress, :running), do: 10
  defp group_severity(:in_progress, :waiting), do: 11
  defp group_severity(:in_progress, :deferred), do: 12
  defp group_severity(:in_progress, :behind), do: 13
  defp group_severity(:in_progress, :blocked), do: 14
  defp group_severity(:in_progress, :review_required), do: 15
  defp group_severity(:in_progress, :passing), do: 16
  defp group_severity(:in_progress, _), do: 17
  defp group_severity(:ready, _), do: 20
  defp group_severity(:draft, _), do: 30
  defp group_severity(:ended, _), do: 40
  defp group_severity(_, _), do: 50

  defp sort_key(group) do
    ts =
      if group.band == :ended do
        group.primary_watch.updated_at || group.state_changed_at
      else
        group.state_changed_at
      end

    unix = DateTime.to_unix(ts || ~U[1970-01-01 00:00:00Z], :microsecond)
    {group.severity, -unix, String.downcase(group.repo_slug), group.pr_number}
  end

  defp partition_bands(groups) do
    %{
      attention: Enum.filter(groups, &(&1.band == :attention)),
      in_progress: Enum.filter(groups, &(&1.band == :in_progress)),
      ready: Enum.filter(groups, &(&1.band == :ready)),
      draft: Enum.filter(groups, &(&1.band == :draft))
    }
  end

  defp group_matches?(group, filters, local_instance) do
    instance_ok? =
      case filters["instance"] do
        v when v in ["", "all", nil] -> true
        "local" -> not Map.get(group, :remote?, false)
        ^local_instance -> not Map.get(group, :remote?, false)
        peer -> peer in group.machines
      end

    project_ok? =
      case filters["project"] do
        "" ->
          true

        slug ->
          slug in group.project_slugs or
            String.downcase(group.repo_slug) == String.downcase(slug)
      end

    state_ok? =
      case filters["state"] do
        "" -> true
        "attention" -> group.band == :attention
        "in_progress" -> group.band == :in_progress
        "ready" -> group.band == :ready
        "draft" -> group.band == :draft
        "ended" -> group.band == :ended
        _ -> true
      end

    watcher_ok? =
      case filters["watcher"] do
        "" -> true
        key -> Enum.any?(group.watchers, &(&1.target_key == key))
      end

    target_ok? =
      case filters["target"] do
        "" -> true
        key -> Enum.any?(group.watchers, &(&1.target_key == key))
      end

    query_ok? =
      case String.trim(filters["q"] || "") do
        "" ->
          true

        q ->
          needle = String.downcase(q)

          haystack =
            ([
               group.repo_slug,
               "##{group.pr_number}",
               Integer.to_string(group.pr_number),
               group.title,
               group.head_ref,
               group.project_name
             ] ++ Enum.map(group.watchers, & &1.name))
            |> Enum.reject(&is_nil/1)
            |> Enum.join(" ")
            |> String.downcase()

          String.contains?(haystack, needle)
      end

    instance_ok? and project_ok? and state_ok? and watcher_ok? and target_ok? and query_ok?
  end

  defp build_watch_index(groups) do
    for g <- groups, id <- g.watch_ids, into: %{}, do: {id, g}
  end

  defp tracked_repos_for_focus(projects, focus) do
    for p <- projects,
        is_binary(p.repo_key),
        slug = p.repo_key |> String.trim() |> String.downcase(),
        slug != "",
        DomainFocus.matches?(DomainFocus.project_domain(p.domain, p.space_id, focus), focus) do
      %{
        slug: slug,
        project_id: p.id,
        project_slug: p.slug,
        project_name: p.name,
        domain: p.domain
      }
    end
    |> Enum.uniq_by(& &1.slug)
  end

  defp build_freshness(live_groups, now) do
    count = length(live_groups)
    last_succeeded = newest_datetime(Enum.map(live_groups, & &1.last_succeeded_at))
    any_stale? = Enum.any?(live_groups, & &1.stale?)

    %{
      count: count,
      last_checked_at: last_succeeded,
      stale?: any_stale?,
      waiting_first?: count > 0 and is_nil(last_succeeded),
      now: now
    }
  end

  defp poll_overdue?(watches, now) do
    Enum.any?(watches, fn w ->
      w.status == :active and
        match?(%DateTime{}, w.next_check_at) and
        DateTime.diff(now, w.next_check_at, :second) > 120
    end)
  end

  defp build_review(snapshot, d) do
    unresolved = int_val(d["unresolved_threads"])
    truncated? = d["review_threads_truncated"] == true

    label =
      case snapshot.review_state do
        :approved -> "Approved"
        :changes_requested -> "Changes requested"
        :review_required -> "Review required"
        _ -> nil
      end

    %{
      state: snapshot.review_state,
      label: label,
      unresolved: unresolved,
      truncated?: truncated?
    }
  end

  defp build_merge(snapshot, d) do
    merge_state = non_empty(d["merge_state"])

    label =
      cond do
        snapshot.mergeable == :conflicting or merge_state == "dirty" -> "Merge conflict"
        merge_state == "clean" -> "Clean"
        merge_state == "behind" -> "Behind base"
        merge_state == "blocked" -> "Blocked"
        merge_state == "has_hooks" -> "Blocked by repository hooks"
        merge_state == "unstable" -> "Checks not green"
        merge_state == "draft" -> "Draft"
        snapshot.mergeable == :mergeable -> "Mergeable"
        snapshot.mergeable == :unknown -> "Checking mergeability"
        true -> nil
      end

    %{
      mergeable: snapshot.mergeable,
      merge_state: merge_state,
      label: label,
      auto_merge?: d["auto_merge"] == true
    }
  end

  defp build_strip(
         ordered_items,
         failed_count,
         running_count,
         passed_count,
         checks_state,
         truncated?,
         capped?,
         checks_total
       ) do
    glyphs =
      if ordered_items != [] do
        Enum.map(ordered_items, fn c ->
          %{
            key: c.name,
            state: state_atom(c.state)
          }
        end)
      else
        total = failed_count + running_count + passed_count

        if total > 0 do
          List.duplicate(:failed, failed_count)
          |> Kernel.++(List.duplicate(:running, running_count))
          |> Kernel.++(List.duplicate(:passed, passed_count))
          |> Enum.with_index()
          |> Enum.map(fn {st, idx} -> %{key: "c-#{st}-#{idx}", state: st} end)
        else
          case checks_state do
            :failure -> [%{key: "rollup-failed", state: :failed}]
            :pending -> [%{key: "rollup-running", state: :running}]
            :success -> [%{key: "rollup-passed", state: :passed}]
            _ -> []
          end
        end
      end

    total_known =
      max(length(glyphs), failed_count + running_count + passed_count)
      |> max(if(capped?, do: checks_total, else: 0))

    cond do
      glyphs == [] ->
        {[], nil}

      truncated? ->
        shown = Enum.take(glyphs, @strip_limit - 1)
        {shown, "…"}

      length(glyphs) > @strip_limit or total_known > @strip_limit ->
        shown = Enum.take(glyphs, @strip_limit - 1)
        extra = max(total_known - length(shown), 1)
        {shown, "+#{extra}"}

      capped? ->
        shown = Enum.take(glyphs, @strip_limit - 1)
        {shown, "…"}

      true ->
        {glyphs, nil}
    end
  end

  defp check_words(
         failed,
         running,
         passed,
         total,
         checks_state,
         succeeded,
         incomplete?,
         ended_terminal?
       ) do
    cond do
      ended_terminal? and total == 0 ->
        ""

      total == 0 and is_nil(checks_state) ->
        if is_nil(succeeded), do: "Waiting for the first check", else: "No checks reported"

      total == 0 ->
        case checks_state do
          :failure -> "Checks failing"
          :pending -> "Checks running"
          :success -> "Checks passing"
          _ -> "No checks reported"
        end

      incomplete? and failed > 0 ->
        "#{failed} failed in visible checks"

      incomplete? and running > 0 ->
        "#{running} running in visible checks"

      incomplete? ->
        "#{passed} passed in visible checks"

      failed > 0 and running > 0 ->
        "#{failed} failed, #{running} running"

      failed > 0 ->
        "#{failed} failed"

      running > 0 and passed > 0 ->
        "#{passed} of #{total} passed"

      running > 0 ->
        "#{running} running"

      true ->
        "#{passed} passed"
    end
  end

  defp check_aria_label(
         passed,
         failed,
         running,
         total,
         checks_state,
         succeeded,
         truncated?,
         capped?,
         ended_terminal?
       ) do
    summary =
      cond do
        total > 0 ->
          [
            if(passed > 0, do: "#{passed} passed"),
            if(failed > 0, do: "#{failed} failed"),
            if(running > 0, do: "#{running} running")
          ]
          |> Enum.reject(&is_nil/1)
          |> Enum.join(", ")

        ended_terminal? ->
          "No checks reported"

        checks_state == :failure ->
          "Checks failing"

        checks_state == :pending ->
          "Checks running"

        checks_state == :success ->
          "Checks passing"

        is_nil(succeeded) ->
          "Waiting for the first check"

        true ->
          "No checks reported"
      end

    extra =
      cond do
        truncated? -> " More checks on GitHub."
        capped? -> " Showing first checks."
        true -> ""
      end

    "Open checks. #{summary}.#{extra}"
  end

  defp normalize_checks(checks) when is_list(checks) do
    Enum.flat_map(checks, fn
      %{} = c ->
        name = c["name"] || c[:name]

        if is_binary(name) and name != "" do
          state = to_string(c["state"] || c[:state] || "pending")
          advisory = c["advisory"] == true or c[:advisory] == true
          required = c["required"] == true or c[:required] == true
          url = safe_github_url(c["url"] || c[:url])
          [%{name: name, state: state, required: required, advisory: advisory, url: url}]
        else
          []
        end

      _ ->
        []
    end)
  end

  defp normalize_checks(_), do: []

  defp sort_by_name(checks), do: Enum.sort_by(checks, &String.downcase(&1.name))

  defp sort_checks(checks) do
    Enum.sort_by(checks, fn c ->
      rank =
        case c.state do
          "failure" -> 0
          "pending" -> 1
          "success" -> 2
          _ -> 3
        end

      {rank, String.downcase(c.name)}
    end)
  end

  defp state_atom("failure"), do: :failed
  defp state_atom("success"), do: :passed
  defp state_atom(_), do: :running

  defp int_val(n, default \\ 0)
  defp int_val(n, _default) when is_integer(n) and n > 0, do: n
  defp int_val(_, default), do: default

  defp non_empty(s) when is_binary(s) do
    case String.trim(s) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp non_empty(_), do: nil

  defp newest_datetime(list) do
    list
    |> Enum.filter(&match?(%DateTime{}, &1))
    |> case do
      [] -> nil
      dates -> Enum.max(dates, DateTime)
    end
  end

  defp earliest_datetime(list) do
    list
    |> Enum.filter(&match?(%DateTime{}, &1))
    |> case do
      [] -> nil
      dates -> Enum.min(dates, DateTime)
    end
  end

  defp capitalize_first(""), do: ""

  defp capitalize_first(<<first::utf8, rest::binary>>) do
    String.upcase(<<first::utf8>>) <> rest
  end
end
