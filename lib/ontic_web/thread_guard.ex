defmodule OnticWeb.ThreadGuard do
  @moduledoc """
  Read-only UI bridge for calm guard visibility (watches, PR watches, routines),
  delegated workers, scrollback-proof commitments/proposals, and live plan steps.

  Uses defensive `function_exported?/3` dispatch for newer ledger/watch APIs with
  safe fallbacks against existing `Ontic.*` public functions so UI slices compile
  and work cleanly in isolation and seamlessly upgrade once backend modules land.
  """

  import Ecto.Query, only: [from: 2, subquery: 1]

  alias Ontic.{
    Activity,
    Agents,
    Autonomy,
    Domains,
    Flows,
    Holds,
    PrWatcher,
    Repo,
    Schedules,
    Watches,
    Workers
  }

  alias Ontic.Agents.{Agent, Icon}
  alias Ontic.Holds.Hold
  alias Ontic.Ontology.Resolver
  alias Ontic.Pending.Item
  alias Ontic.Projects.Project
  alias Ontic.PrWatcher.Watch, as: PrWatch
  alias Ontic.Schedules.Schedule
  alias Ontic.Sessions.Session
  alias Ontic.Watches.Watch
  alias Ontic.Workers.{Commitment, Proposal, Server, Worker}
  alias OnticWeb.{DomainFocus, PrWatchView, WorkerComponents}

  # Active means a worker still runs or waits on the owner. An idle worker
  # finished its turn: it stays listed under its PM, reading PR open or Idle,
  # but no active count includes it.
  @active_worker_states ~w(queued starting running waiting)a
  @listed_worker_states [:idle | @active_worker_states]
  @plan_tools ~w(TodoWrite todo_write update_plan update_steps manage_task)
  @worker_summary_fields Worker.__schema__(:fields) -- [:setup_log]
  @default_project_work_limit 25
  @default_recent_workers_limit 10

  ## Watch targets

  @doc "The watch target tuple for a loaded thread struct, or nil."
  def watch_target(%{kind: :chat, key: {:thread, id}}) when is_binary(id), do: {:thread, id}
  def watch_target(%{kind: :chat, agent: %{id: id}}) when is_binary(id), do: {:agent, id}
  def watch_target(%{kind: :worker, ref: ref}) when is_binary(ref), do: {:worker, ref}
  def watch_target(_), do: nil

  ## Guard summary (Thread header, Inspector Ledger/Guard, Home, Rail)

  @doc """
  Loads active/paused watches, PR watches, routines, and next fire time for a thread.

  Pass `counts_only: true` (or call `guard_counts/1`) for the lightweight 1-SQL
  thread header badge summary without loading full watch/routine lists; full
  lists remain the default for backwards compatibility with Inspector callers.
  """
  def guard_summary(thread, opts \\ [])
  def guard_summary(nil, _opts), do: empty_guard()

  def guard_summary(thread, opts) when is_list(opts) do
    if Keyword.get(opts, :counts_only, false) do
      guard_counts(thread)
    else
      target = watch_target(thread)

      base =
        if target && Code.ensure_loaded?(Watches) &&
             function_exported?(Watches, :guard_summary, 1) do
          apply(Watches, :guard_summary, [target])
        else
          fallback_guard_summary(thread, target)
        end

      normalize_guard(base, thread, target)
    end
  end

  @doc """
  Lightweight 1-SQL guard counts and next fire time for a thread header/badge
  strip, separated from the full lists loaded lazily when opening the Inspector.
  """
  def guard_counts(nil), do: Map.put(empty_guard(), :counts_only?, true)

  def guard_counts(thread) do
    target = watch_target(thread)
    {target_type, target_id} = target_params(target)
    record = Map.get(thread, :record)
    agent = Map.get(thread, :agent)
    project = Map.get(thread, :project)
    thread_id = dump_uuid(record && record.id)
    agent_id = dump_uuid(agent && agent.id)
    project_id = dump_uuid(project && project.id)

    is_lead? =
      is_nil(record) and project != nil and agent != nil and project.lead_agent_id == agent.id

    case Repo.query(
           """
           SELECT
             CASE WHEN $1::text IS NOT NULL AND $2::text IS NOT NULL
               THEN (SELECT count(*) FROM watches WHERE status = 'active' AND held IS NULL AND target_type = $1 AND target_id = $2)
               ELSE 0 END,
             CASE WHEN $1::text IS NOT NULL AND $2::text IS NOT NULL
               THEN (SELECT count(*) FROM watches WHERE status = 'paused' AND target_type = $1 AND target_id = $2)
               ELSE 0 END,
             CASE WHEN $1::text IS NOT NULL AND $2::text IS NOT NULL
               THEN (SELECT count(*) FROM watches WHERE status = 'active' AND held IS NOT NULL AND target_type = $1 AND target_id = $2)
               ELSE 0 END,
             CASE WHEN $1::text IS NOT NULL AND $2::text IS NOT NULL
               THEN (SELECT count(*) FROM pr_watches WHERE status = 'active' AND target_kind = $1 AND target_ref = $2)
               ELSE 0 END,
             CASE WHEN $1::text IS NOT NULL AND $2::text IS NOT NULL
               THEN (SELECT count(*) FROM pr_watches WHERE (status IN ('paused', 'errored') OR (status = 'active' AND error IS NOT NULL AND error <> '')) AND target_kind = $1 AND target_ref = $2)
               ELSE 0 END,
             (SELECT count(*) FROM schedules
              WHERE deleted_at IS NULL AND enabled = true AND (
                ($3::uuid IS NOT NULL AND thread_id = $3::uuid) OR
                ($3::uuid IS NULL AND $4::uuid IS NOT NULL AND agent_id = $4::uuid)
              )),
             (SELECT count(*) FROM schedules s
              WHERE s.deleted_at IS NULL AND s.enabled = true AND (
                ($3::uuid IS NOT NULL AND s.thread_id = $3::uuid) OR
                ($3::uuid IS NULL AND $4::uuid IS NOT NULL AND s.agent_id = $4::uuid)
              ) AND (
                SELECT r.status FROM schedule_runs r
                WHERE r.schedule_id = s.id
                ORDER BY r.started_at DESC
                LIMIT 1
              ) = 'failed'),
             (SELECT count(*) FROM workers w
              WHERE w.stopped_at IS NULL AND w.merged_at IS NULL AND (
                w.status IN ('queued', 'starting') OR
                (w.status = 'started' AND EXISTS (
                  SELECT 1 FROM sessions s
                  WHERE s.kind = 'worker' AND s.ticket_ref = w.ticket_ref AND s.status <> 'ended'
                ))
              ) AND (
                ($4::uuid IS NOT NULL AND w.started_by_agent_id = $4::uuid) OR
                ($6::boolean AND $5::uuid IS NOT NULL AND w.project_id = $5::uuid)
              )),
             LEAST(
               CASE WHEN $1::text IS NOT NULL AND $2::text IS NOT NULL
                 THEN (SELECT min(next_run_at) FROM watches WHERE status = 'active' AND next_run_at IS NOT NULL AND target_type = $1 AND target_id = $2)
                 ELSE NULL END,
               (SELECT min(next_run_at) FROM schedules
                WHERE deleted_at IS NULL AND enabled = true AND next_run_at IS NOT NULL AND (
                  ($3::uuid IS NOT NULL AND thread_id = $3::uuid) OR
                  ($3::uuid IS NULL AND $4::uuid IS NOT NULL AND agent_id = $4::uuid)
                ))
             ),
             (SELECT count(*) FROM flow_runs fr
              WHERE fr.status IN ('queued', 'running') AND (
                ($3::uuid IS NOT NULL AND fr.parent_thread_id = $3::uuid) OR
                ($6::boolean AND $5::uuid IS NOT NULL AND fr.project_id = $5::uuid) OR
                ($4::uuid IS NOT NULL AND EXISTS (
                  SELECT 1 FROM sessions fs
                  WHERE fs.id = fr.parent_session_id AND fs.agent_id = $4::uuid
                ))
              ))
           """,
           [target_type, target_id, thread_id, agent_id, project_id, is_lead?]
         ) do
      {:ok,
       %{
         rows: [
           [
             active_w,
             paused_w,
             quota_h,
             pr_active,
             errored_pr,
             routines,
             failed_r,
             delegated,
             next_at,
             active_flows
           ]
         ]
       }} ->
        total = active_w + paused_w + quota_h + pr_active + routines

        %{
          active_watches: active_w,
          paused_watches: paused_w,
          quota_held: quota_h,
          pr_watches: pr_active,
          errored_pr_watches: errored_pr,
          routines: routines,
          failed_routines: failed_r,
          delegated_workers: delegated,
          active_flows: active_flows,
          next_run_at: to_utc_datetime(next_at),
          watches: [],
          pr_watches_list: [],
          routines_list: [],
          total: total,
          counts_only?: true
        }

      _ ->
        Map.put(empty_guard(), :counts_only?, true)
    end
  end

  @doc """
  Lightweight 1–2 SQL thread header summary combining `guard_counts/1` and
  open ledger counts (waiting holds/proposals, open/failed commitments) so
  Thread mount can render header badges without running full `load_all/2`.
  """
  def header_summary(nil) do
    %{
      guard: nil,
      delegated_workers: 0,
      active_flows: 0,
      waiting_holds: 0,
      open_proposals: 0,
      open_commitments: 0,
      failed_commitments: 0,
      has_guards?: false,
      has_ledger?: false
    }
  end

  def header_summary(thread) do
    record = Map.get(thread, :record)
    agent = Map.get(thread, :agent)
    project = Map.get(thread, :project)
    thread_id = dump_uuid(record && record.id)
    agent_id = dump_uuid(agent && agent.id)
    project_id = dump_uuid(project && project.id)
    has_lead? = project != nil and is_binary(project.lead_agent_id)

    {counts, ledger_counts} =
      Repo.read_many([
        fn -> guard_counts(thread) end,
        fn ->
          case Repo.query(
                 """
                 SELECT
                   CASE WHEN $3::uuid IS NOT NULL AND $4::boolean
                     THEN (SELECT count(*) FROM pm_proposals WHERE resolved_at IS NULL AND project_id = $3::uuid)
                     ELSE 0 END,
                   CASE WHEN $2::uuid IS NOT NULL
                     THEN (SELECT count(*) FROM holds
                           WHERE (
                             status = 'pending' OR
                             (kind = 'draft' AND backend <> 'mcpd' AND status = 'withdrawn' AND result IS NULL)
                           ) AND (
                             agent_id = $2::uuid OR
                             ($3::uuid IS NOT NULL AND project_id = $3::uuid)
                           ))
                     ELSE 0 END,
                   (CASE WHEN $3::uuid IS NOT NULL
                      THEN (SELECT count(*) FROM pm_commitments
                            WHERE cancelled_at IS NULL AND instruction <> 'verify' AND project_id = $3::uuid)
                      ELSE 0 END) +
                   (SELECT count(*) FROM agent_promises
                    WHERE status IN ('open', 'blocked') AND (
                      ($1::uuid IS NOT NULL AND thread_id = $1::uuid) OR
                      ($2::uuid IS NOT NULL AND agent_id = $2::uuid AND thread_id IS NULL) OR
                      ($3::uuid IS NOT NULL AND project_id = $3::uuid AND thread_id IS NULL)
                    )),
                   (CASE WHEN $3::uuid IS NOT NULL
                      THEN (SELECT count(*) FROM pm_commitments
                            WHERE cancelled_at IS NULL AND instruction <> 'verify'
                              AND failure IS NOT NULL AND failure <> '' AND project_id = $3::uuid)
                      ELSE 0 END) +
                   (SELECT count(*) FROM agent_promises
                    WHERE status = 'blocked' AND (
                      ($1::uuid IS NOT NULL AND thread_id = $1::uuid) OR
                      ($2::uuid IS NOT NULL AND agent_id = $2::uuid AND thread_id IS NULL) OR
                      ($3::uuid IS NOT NULL AND project_id = $3::uuid AND thread_id IS NULL)
                    ))
                 """,
                 [thread_id, agent_id, project_id, has_lead?]
               ) do
            {:ok, %{rows: [[props, holds, commits, failed]]}} -> {props, holds, commits, failed}
            _ -> {0, 0, 0, 0}
          end
        end
      ])

    {props, holds, commits, failed} = ledger_counts

    has_guards? =
      counts.total > 0 or counts.delegated_workers > 0 or counts.errored_pr_watches > 0

    has_ledger? = props + holds + commits + failed > 0

    %{
      guard: if(has_guards?, do: counts, else: nil),
      delegated_workers: counts.delegated_workers,
      active_flows: Map.get(counts, :active_flows, 0),
      waiting_holds: holds,
      open_proposals: props,
      open_commitments: commits,
      failed_commitments: failed,
      has_guards?: has_guards?,
      has_ledger?: has_ledger?
    }
  end

  defp empty_guard do
    %{
      active_watches: 0,
      paused_watches: 0,
      quota_held: 0,
      pr_watches: 0,
      errored_pr_watches: 0,
      routines: 0,
      failed_routines: 0,
      delegated_workers: 0,
      next_run_at: nil,
      watches: [],
      pr_watches_list: [],
      routines_list: [],
      total: 0
    }
  end

  defp fallback_guard_summary(_thread, nil), do: empty_guard()

  defp fallback_guard_summary(thread, target) do
    watches = Watches.list(target: target, include_paused: true)

    pr_watches =
      PrWatcher.list(target: target)
      |> Enum.filter(&(&1.status in [:active, :paused, :errored]))

    routines_list = thread_routines(thread)

    %{
      watches: watches,
      pr_watches_list: pr_watches,
      routines_list: routines_list
    }
  end

  defp normalize_guard(raw, thread, target) when is_map(raw) do
    watches =
      Map.get(raw, :watches) ||
        if(target, do: Watches.list(target: target, include_paused: true), else: [])

    pr_watches_list =
      Map.get(raw, :pr_watches_list) ||
        if(target,
          do:
            PrWatcher.list(target: target)
            |> Enum.filter(&(&1.status in [:active, :paused, :errored])),
          else: []
        )

    routines_list =
      case Map.get(raw, :routines_list) do
        list when is_list(list) ->
          normalize_routine_entries(list)

        _ ->
          thread_routines(thread)
      end

    active_watches =
      Map.get(raw, :active_watches) ||
        Enum.count(watches, &(&1.status == :active and is_nil(&1.held)))

    paused_watches =
      Map.get(raw, :paused_watches) ||
        Enum.count(watches, &(&1.status == :paused))

    quota_held =
      Map.get(raw, :quota_held) ||
        Enum.count(watches, &(&1.status == :active and not is_nil(&1.held)))

    pr_active =
      Map.get(raw, :pr_watches) ||
        Enum.count(pr_watches_list, &(&1.status == :active))

    errored_pr =
      Map.get(raw, :errored_pr_watches) ||
        Enum.count(pr_watches_list, &(&1.status in [:paused, :errored] or not is_nil(&1.error)))

    routines_count =
      Map.get(raw, :routines) ||
        Enum.count(routines_list, &Schedule.waiting?(&1.schedule))

    failed_routines =
      Map.get(raw, :failed_routines) ||
        Enum.count(routines_list, fn %{schedule: s, run: r} ->
          s.enabled and r != nil and r.status == :failed
        end)

    next_run_at =
      Map.get(raw, :next_run_at) ||
        earliest_time(
          Enum.flat_map(watches, fn
            %{status: :active, next_run_at: %DateTime{} = at} -> [at]
            _ -> []
          end) ++
            Enum.flat_map(routines_list, fn
              %{schedule: %{enabled: true, next_run_at: %DateTime{} = at}} -> [at]
              _ -> []
            end)
        )

    total = active_watches + paused_watches + quota_held + pr_active + routines_count

    %{
      active_watches: active_watches,
      paused_watches: paused_watches,
      quota_held: quota_held,
      pr_watches: pr_active,
      errored_pr_watches: errored_pr,
      routines: routines_count,
      failed_routines: failed_routines,
      delegated_workers: Map.get(raw, :delegated_workers, 0),
      next_run_at: next_run_at,
      watches: watches,
      pr_watches_list: pr_watches_list,
      routines_list: routines_list,
      total: total
    }
  end

  defp normalize_guard(_, _, _), do: empty_guard()

  defp normalize_routine_entries(list) do
    schedules =
      Enum.flat_map(list, fn
        %Schedule{} = s -> [s]
        %{schedule: %Schedule{} = s, run: nil} -> [s]
        _ -> []
      end)

    runs =
      case schedules do
        [] -> %{}
        many -> Schedules.latest_runs(Enum.map(many, & &1.id))
      end

    Enum.map(list, fn
      %{schedule: %Schedule{} = s, run: nil} -> %{schedule: s, run: runs[s.id]}
      %{schedule: %Schedule{}} = entry -> entry
      %Schedule{} = s -> %{schedule: s, run: runs[s.id]}
      other -> other
    end)
  end

  defp thread_routines(%{kind: :chat, record: %{id: thread_id}}) when is_binary(thread_id) do
    schedules =
      Repo.all(
        from s in Schedule,
          where: is_nil(s.deleted_at) and s.thread_id == ^thread_id,
          order_by: [asc: s.next_run_at, asc: s.inserted_at]
      )

    attach_latest_runs(schedules)
  end

  defp thread_routines(%{kind: :chat, agent: %{id: agent_id}}) when is_binary(agent_id) do
    schedules =
      Repo.all(
        from s in Schedule,
          where: is_nil(s.deleted_at) and s.agent_id == ^agent_id,
          order_by: [asc: s.next_run_at, asc: s.inserted_at]
      )

    attach_latest_runs(schedules)
  end

  defp thread_routines(_), do: []

  defp attach_latest_runs([]), do: []

  defp attach_latest_runs(schedules) do
    runs = Schedules.latest_runs(Enum.map(schedules, & &1.id))
    Enum.map(schedules, &%{schedule: &1, run: runs[&1.id]})
  end

  @doc """
  Fast batch map of active guard counts by thread key (`{:chat, agent_id}`,
  `{:thread, thread_id}`, `{:worker, ref}`) for Rail & Home indicators.
  """
  def watched_counts do
    watch_rows =
      Repo.all(
        from w in Watch,
          where: w.status in [:active, :paused],
          group_by: [w.target_type, w.target_id],
          select: {w.target_type, w.target_id, count(w.id)}
      )

    pr_rows =
      Repo.all(
        from w in PrWatch,
          where: w.status == :active,
          group_by: [w.target_kind, w.target_ref],
          select: {w.target_kind, w.target_ref, count(w.id)}
      )

    routine_rows =
      Repo.all(
        from s in Schedule,
          where: is_nil(s.deleted_at) and s.enabled == true,
          group_by: [s.agent_id, s.thread_id],
          select: {s.agent_id, s.thread_id, count(s.id)}
      )

    acc =
      Enum.reduce(watch_rows ++ pr_rows, %{}, fn {kind, id, n}, map ->
        key = target_to_thread_key(kind, id)
        Map.update(map, key, n, &(&1 + n))
      end)

    Enum.reduce(routine_rows, acc, fn {agent_id, thread_id, n}, map ->
      key = if is_binary(thread_id), do: {:thread, thread_id}, else: {:chat, agent_id}
      Map.update(map, key, n, &(&1 + n))
    end)
  end

  @doc """
  Fast batch map of active delegated worker counts by starter agent id and project id.
  """
  def delegated_worker_counts do
    rows =
      Repo.all(
        from [worker: w] in active_workers_query(), select: {w.started_by_agent_id, w.project_id}
      )

    by_agent =
      rows
      |> Enum.reject(&is_nil(elem(&1, 0)))
      |> Enum.frequencies_by(&elem(&1, 0))

    by_project =
      rows
      |> Enum.reject(&is_nil(elem(&1, 1)))
      |> Enum.frequencies_by(&elem(&1, 1))

    %{by_agent: by_agent, by_project: by_project}
  end

  # Workers that count as active (`active_worker?/1`): queued or starting,
  # or with a live session that starts, runs, waits on the owner, or sits
  # idle with a pending ask or tool hold. An idle session with nothing
  # pending finished its turn, so Home counts it nowhere.
  defp active_workers_query do
    pending =
      from h in Hold,
        where:
          h.session_id == parent_as(:session).id and h.status == :pending and
            h.kind in [:ask, :tool],
        select: 1

    active =
      from s in Session,
        as: :session,
        where:
          s.kind == :worker and s.ticket_ref == parent_as(:worker).ticket_ref and
            (s.status in [:starting, :running, :waiting] or
               (s.status == :idle and exists(subquery(pending)))),
        select: 1

    from w in Worker,
      as: :worker,
      where:
        is_nil(w.stopped_at) and is_nil(w.merged_at) and
          (w.status in [:queued, :starting] or
             (w.status == :started and exists(subquery(active))))
  end

  defp target_to_thread_key(:agent, id), do: {:chat, id}
  defp target_to_thread_key(:thread, id), do: {:thread, id}
  defp target_to_thread_key(:worker, ref), do: {:worker, ref}

  @doc """
  Calm 1-line guarded summary for Home, scoped by domain focus. Its worker
  count holds only active workers, as Activity, the rail and the fleet do:
  an idle worker with nothing pending is left out.
  """
  def home_guard_summary(focus \\ :all)

  def home_guard_summary(focus) when focus in [:all, :work, :personal] do
    domain = if focus == :all, do: nil, else: Atom.to_string(focus)

    case Repo.query(
           """
           SELECT
             (SELECT count(*) FROM watches WHERE status = 'active' AND ($1::text IS NULL OR domain = $1)),
             (SELECT count(*) FROM watches WHERE status = 'paused' AND ($1::text IS NULL OR domain = $1)),
             (SELECT count(*) FROM (
                SELECT DISTINCT lower(repo_slug), pr_number FROM pr_watches
                WHERE status = 'active' AND ($1::text IS NULL OR domain = $1)
              ) prs),
             (SELECT count(*) FROM schedules WHERE enabled AND deleted_at IS NULL AND ($1::text IS NULL OR domain = $1)),
             (SELECT count(*) FROM workers w
              WHERE w.stopped_at IS NULL AND w.merged_at IS NULL
                AND ($1::text IS NULL OR COALESCE(w.domain, 'work') = $1)
                AND (
                  w.status IN ('queued', 'starting')
                  OR (w.status = 'started' AND EXISTS (
                    SELECT 1 FROM sessions s
                    WHERE s.kind = 'worker' AND s.ticket_ref = w.ticket_ref
                      AND (s.status IN ('starting', 'running', 'waiting')
                        OR (s.status = 'idle' AND EXISTS (
                          SELECT 1 FROM holds h
                          WHERE h.session_id = s.id AND h.status = 'pending' AND h.kind IN ('ask', 'tool')
                        )))
                  ))
                )),
             LEAST(
               (SELECT min(next_run_at) FROM watches WHERE status = 'active' AND next_run_at IS NOT NULL AND ($1::text IS NULL OR domain = $1)),
               (SELECT min(next_run_at) FROM schedules WHERE enabled AND deleted_at IS NULL AND next_run_at IS NOT NULL AND ($1::text IS NULL OR domain = $1))
             )
           """,
           [domain]
         ) do
      {:ok, %{rows: [[watches, paused, prs, routines, workers, next_run_at]]}} ->
        %{
          watches: watches,
          paused_watches: paused,
          pr_watches: prs,
          routines: routines,
          workers: workers,
          next_run_at: to_utc_datetime(next_run_at),
          total: watches + prs + routines + workers
        }

      _ ->
        %{
          watches: 0,
          paused_watches: 0,
          pr_watches: 0,
          routines: 0,
          workers: 0,
          next_run_at: nil,
          total: 0
        }
    end
  end

  def home_guard_summary(focus) do
    watches =
      Watches.list(include_paused: true)
      |> Enum.filter(&DomainFocus.matches?(&1.domain, focus))

    active_watches = Enum.filter(watches, &(&1.status == :active))
    paused_watches = Enum.count(watches, &(&1.status == :paused))

    pr_watches =
      PrWatcher.list(active: true)
      |> Enum.filter(&DomainFocus.matches?(&1.domain, focus))
      |> Enum.uniq_by(&{String.downcase(&1.repo_slug), &1.pr_number})

    routines =
      Schedules.list()
      |> Enum.filter(&(Schedule.waiting?(&1) and DomainFocus.matches?(&1.domain, focus)))

    workers =
      Repo.all(from [worker: w] in active_workers_query(), select: w.domain)
      |> Enum.count(&DomainFocus.matches?(&1 || :work, focus))

    next_run_at =
      earliest_time(
        Enum.flat_map(active_watches, fn
          %{next_run_at: %DateTime{} = at} -> [at]
          _ -> []
        end) ++
          Enum.flat_map(routines, fn
            %{next_run_at: %DateTime{} = at} -> [at]
            _ -> []
          end)
      )

    total = length(active_watches) + length(pr_watches) + length(routines) + workers

    %{
      watches: length(active_watches),
      paused_watches: paused_watches,
      pr_watches: length(pr_watches),
      routines: length(routines),
      workers: workers,
      next_run_at: next_run_at,
      total: total
    }
  end

  ## Delegated workers for a parent thread

  @doc """
  Loads guard summary, active delegated workers, and open thread ledger in one
  fast pre-check so threads with no active guards, workers, or ledger items pay
  a single SQL probe and zero empty assign overhead.
  """
  def load_all(nil, _focus), do: {nil, [], nil}

  def load_all(thread, focus) do
    target = watch_target(thread)
    {target_type, target_id} = target_params(target)
    record = Map.get(thread, :record)
    agent = Map.get(thread, :agent)
    project = Map.get(thread, :project)
    thread_id = dump_uuid(record && record.id)
    agent_id = dump_uuid(agent && agent.id)
    project_id = dump_uuid(project && project.id)

    flags =
      case Repo.query(
             """
             SELECT
               CASE WHEN $1::text IS NOT NULL AND $2::text IS NOT NULL
                 THEN EXISTS(SELECT 1 FROM watches WHERE status IN ('active', 'paused') AND target_type = $1 AND target_id = $2)
                 ELSE false END,
               CASE WHEN $1::text IS NOT NULL AND $2::text IS NOT NULL
                 THEN EXISTS(SELECT 1 FROM pr_watches WHERE status IN ('active', 'paused', 'errored') AND target_kind = $1 AND target_ref = $2)
                 ELSE false END,
               EXISTS(
                 SELECT 1 FROM schedules
                 WHERE deleted_at IS NULL AND (
                   ($3::uuid IS NOT NULL AND thread_id = $3::uuid) OR
                   ($4::uuid IS NOT NULL AND agent_id = $4::uuid AND thread_id IS NULL)
                 )
               ),
               EXISTS(
                 SELECT 1 FROM workers w
                 WHERE w.stopped_at IS NULL AND w.merged_at IS NULL AND (
                   w.status IN ('queued', 'starting') OR
                   (w.status = 'started' AND EXISTS (
                     SELECT 1 FROM sessions s
                     WHERE s.kind = 'worker' AND s.ticket_ref = w.ticket_ref AND s.status <> 'ended'
                   ))
                 ) AND (
                   ($4::uuid IS NOT NULL AND w.started_by_agent_id = $4::uuid) OR
                   ($5::uuid IS NOT NULL AND w.project_id = $5::uuid)
                 )
               ),
               CASE WHEN $5::uuid IS NOT NULL
                 THEN EXISTS(SELECT 1 FROM pm_proposals WHERE resolved_at IS NULL AND project_id = $5::uuid)
                 ELSE false END,
               (CASE WHEN $5::uuid IS NOT NULL
                  THEN EXISTS(SELECT 1 FROM pm_commitments WHERE cancelled_at IS NULL AND instruction != 'verify' AND project_id = $5::uuid)
                  ELSE false END)
               OR EXISTS(
                 SELECT 1 FROM agent_promises
                 WHERE status IN ('open', 'blocked') AND (
                   ($3::uuid IS NOT NULL AND thread_id = $3::uuid) OR
                   ($4::uuid IS NOT NULL AND agent_id = $4::uuid AND thread_id IS NULL) OR
                   ($5::uuid IS NOT NULL AND project_id = $5::uuid AND thread_id IS NULL)
                 )
               ),
               CASE WHEN $4::uuid IS NOT NULL
                 THEN EXISTS(
                   SELECT 1 FROM holds
                   WHERE (
                     status = 'pending' OR
                     (kind = 'draft' AND backend <> 'mcpd' AND status = 'withdrawn' AND result IS NULL)
                   ) AND (
                     agent_id = $4::uuid OR
                     ($5::uuid IS NOT NULL AND project_id = $5::uuid)
                   )
                 )
                 ELSE false END,
               CASE WHEN $5::uuid IS NOT NULL
                 THEN EXISTS(
                   SELECT 1 FROM facts f JOIN nodes s ON s.id = f.subject_id
                   WHERE f.status = 'current' AND f.retired_at IS NULL AND s.retired_at IS NULL
                     AND s.kind_key = 'decision' AND f.project_id = $5::uuid
                 )
                 ELSE false END
             """,
             [target_type, target_id, thread_id, agent_id, project_id]
           ) do
        {:ok, %{rows: [[w?, pr?, r?, wk?, prop?, com?, hold?, dec?]]}} ->
          {w?, pr?, r?, wk?, prop?, com?, hold?, dec?}

        _ ->
          {true, true, true, true, true, true, true, true}
      end

    {w?, pr?, r?, wk?, prop?, com?, hold?, dec?} = flags

    guard =
      if w? or pr? or r? or wk? do
        g = guard_summary(thread)
        if g.total > 0 or g.delegated_workers > 0 or g.pr_watches_list != [], do: g, else: nil
      else
        nil
      end

    all_workers = if wk?, do: list_thread_workers(thread), else: nil

    workers =
      if wk? do
        all_workers
        |> filter_delegated_workers(thread)
        |> attach_worker_holds()
      else
        []
      end

    delegated_sids = Enum.flat_map(workers, &worker_session_ids/1)
    has_delegated_holds? = Enum.any?(workers, &((&1[:pending_holds] || []) != []))

    ledger =
      if prop? or com? or hold? or dec? or has_delegated_holds? do
        project = thread.project

        proposals =
          if prop? && project && is_binary(project.lead_agent_id),
            do: Proposal.pending(project),
            else: []

        commitments = if com?, do: open_commitments(thread, project), else: []

        holds =
          if hold? or has_delegated_holds?,
            do: open_holds(thread, project, delegated_sids),
            else: []

        hold_workers =
          if holds != [] do
            worker_lookup_map(all_workers || list_workers_for_lookup(thread, holds))
          else
            %{}
          end

        decisions = if dec?, do: attention_decisions(project, focus), else: []
        waiting_count = length(proposals) + length(holds) + length(decisions)
        failed_commitments = Enum.count(commitments, &commitment_failed?/1)
        total = waiting_count + length(commitments)

        if total > 0 or failed_commitments > 0 do
          %{
            proposals: proposals,
            holds: holds,
            hold_workers: hold_workers,
            commitments: commitments,
            decisions: decisions,
            waiting_count: waiting_count,
            failed_commitments: failed_commitments,
            total: total
          }
        else
          nil
        end
      else
        nil
      end

    {guard, workers, ledger}
  end

  defp target_params({type, id}) when type in [:agent, :thread, :worker] and is_binary(id),
    do: {Atom.to_string(type), id}

  defp target_params(_), do: {nil, nil}

  defp dump_uuid(id) when is_binary(id) do
    case Ecto.UUID.dump(id) do
      {:ok, bin} -> bin
      :error -> nil
    end
  end

  defp dump_uuid(_), do: nil

  defp to_utc_datetime(%DateTime{} = dt), do: dt
  defp to_utc_datetime(%NaiveDateTime{} = ndt), do: DateTime.from_naive!(ndt, "Etc/UTC")
  defp to_utc_datetime(_), do: nil

  @doc """
  This chat's delegated workers that still have a live session: waiting
  ones first, then the active rest, then idle ones (`active_worker?/1`).
  """
  def delegated_workers(nil), do: []
  def delegated_workers(%{kind: :worker}), do: []

  def delegated_workers(%{agent: %{id: _agent_id}} = thread) do
    thread
    |> list_thread_workers()
    |> filter_delegated_workers(thread)
    |> attach_worker_holds()
  end

  def delegated_workers(_), do: []

  defp list_thread_workers(%{kind: :worker}), do: []

  defp list_thread_workers(%{agent: %{id: agent_id}} = thread) do
    project = Map.get(thread, :project)
    project_id = project && project.id

    include_project? =
      is_binary(project_id) and is_nil(Map.get(thread, :record)) and
        project.lead_agent_id == agent_id

    live_session_exists =
      from s in Session,
        where:
          s.kind == :worker and s.ticket_ref == parent_as(:worker).ticket_ref and
            s.status != :ended,
        select: 1

    base =
      from w in Worker,
        as: :worker,
        where:
          is_nil(w.stopped_at) and is_nil(w.merged_at) and
            (w.status in [:queued, :starting] or
               (w.status == :started and exists(subquery(live_session_exists)))),
        select: struct(w, ^@worker_summary_fields)

    query =
      if include_project? do
        from [worker: w] in base,
          where: w.started_by_agent_id == ^agent_id or w.project_id == ^project_id
      else
        from [worker: w] in base,
          where: w.started_by_agent_id == ^agent_id
      end

    query
    |> Repo.all()
    |> hydrate_worker_views()
  end

  defp list_thread_workers(_), do: []

  defp list_workers_for_lookup(_thread, holds) when is_list(holds) and holds != [] do
    sids =
      holds
      |> Enum.map(&Map.get(&1, :session_id))
      |> Enum.filter(&is_binary/1)
      |> Enum.uniq()

    if sids == [] do
      []
    else
      from(w in Worker,
        where:
          w.session_id in ^sids or
            fragment("? && ?", w.session_ids, type(^sids, {:array, Ecto.UUID})),
        select: %{
          id: w.id,
          ticket_ref: w.ticket_ref,
          title: w.title,
          icon_shape: w.icon_shape,
          icon_hue: w.icon_hue,
          harness: w.harness,
          session_id: w.session_id,
          session_ids: w.session_ids
        }
      )
      |> Repo.all()
      |> Enum.map(&%{worker: &1, session: nil})
    end
  end

  defp list_workers_for_lookup(%{agent: %{id: agent_id}, project: %{id: project_id}}, _holds)
       when is_binary(project_id) do
    from(w in Worker,
      where:
        is_nil(w.stopped_at) and is_nil(w.merged_at) and
          (w.project_id == ^project_id or w.started_by_agent_id == ^agent_id),
      select: struct(w, ^@worker_summary_fields)
    )
    |> Repo.all()
    |> hydrate_worker_views()
  end

  defp list_workers_for_lookup(%{project: %{id: project_id}}, _holds)
       when is_binary(project_id) do
    from(w in Worker,
      where: is_nil(w.stopped_at) and is_nil(w.merged_at) and w.project_id == ^project_id,
      select: struct(w, ^@worker_summary_fields)
    )
    |> Repo.all()
    |> hydrate_worker_views()
  end

  defp list_workers_for_lookup(%{agent: %{id: agent_id}}, _holds) do
    from(w in Worker,
      where: is_nil(w.stopped_at) and is_nil(w.merged_at) and w.started_by_agent_id == ^agent_id,
      select: struct(w, ^@worker_summary_fields)
    )
    |> Repo.all()
    |> hydrate_worker_views()
  end

  defp list_workers_for_lookup(_thread, _holds), do: []

  # Builds the exact worker view shape returned by `Ontic.Workers.list/1`, but
  # strictly over the SQL-filtered subset of workers rather than scanning all
  # workers in the database.
  defp hydrate_worker_views(workers, now \\ DateTime.utc_now())
  defp hydrate_worker_views([], _now), do: []

  defp hydrate_worker_views(workers, now) do
    refs = Enum.map(workers, & &1.ticket_ref)

    newest =
      from(s in Session, where: s.kind == :worker and s.ticket_ref in ^refs)
      |> Repo.newest([:ticket_ref])

    sessions =
      Repo.all(from s in Session, where: s.id in subquery(newest))
      |> Map.new(&{&1.ticket_ref, &1})

    session_ids = for w <- workers, s = sessions[w.ticket_ref], do: s.id
    agent_ids = Enum.flat_map(workers, &[&1.started_by_agent_id, &1.stopped_by_agent_id])
    project_ids = for w <- workers, w.project_id, uniq: true, do: w.project_id
    any_queued? = Enum.any?(workers, &(&1.status == :queued))

    running_ids = for w <- workers, s = sessions[w.ticket_ref], s.status == :running, do: s.id

    {holds, reports, agents, projects, queue, turns} =
      Repo.read_many([
        fn -> worker_open_holds(session_ids) end,
        fn -> worker_open_reports(session_ids) end,
        fn -> Agents.by_ids(agent_ids) end,
        fn ->
          case project_ids do
            [] -> %{}
            _ -> Map.new(Repo.all(from p in Project, where: p.id in ^project_ids), &{&1.id, &1})
          end
        end,
        fn -> if any_queued?, do: worker_queue_positions(), else: %{} end,
        fn -> Workers.turn_starts(running_ids) end
      ])

    last = Server.last_actions(refs)

    views =
      for worker <- workers do
        session = sessions[worker.ticket_ref]
        open = (session && holds[session.id]) || []

        %{
          id: worker.ticket_ref,
          worker: worker,
          session: session,
          project: projects[worker.project_id],
          state: Workers.state(worker, session, open),
          holds:
            Enum.map(
              open,
              &%{
                ref: &1.ref,
                at: &1.inserted_at,
                minutes: max(div(DateTime.diff(now, &1.inserted_at, :second), 60), 0)
              }
            ),
          pending_holds: Enum.map(open, &Hold.current/1),
          report?: session != nil and MapSet.member?(reports, session.id),
          starter: worker_agent_name(worker.started_by_agent_id, agents),
          stopper: worker.stopped_at && worker_agent_name(worker.stopped_by_agent_id, agents),
          position: queue[worker.ticket_ref],
          last: live_worker_last(last[worker.ticket_ref], session),
          turn_start: session && turns[session.id],
          now: now
        }
      end

    attach_worker_runs(views)
  end

  defp worker_open_holds([]), do: %{}

  defp worker_open_holds(session_ids) do
    Repo.all(
      from h in Hold,
        where: h.session_id in ^session_ids and h.status == :pending and h.kind in [:ask, :tool],
        order_by: [asc: h.inserted_at]
    )
    |> Enum.group_by(& &1.session_id)
  end

  defp worker_open_reports([]), do: MapSet.new()

  defp worker_open_reports(session_ids) do
    Repo.all(
      from i in Item,
        where:
          i.kind == :report and i.status == :open and
            fragment("?->>'session_id' = ANY(?)", i.refs, ^session_ids),
        select: fragment("?->>'session_id'", i.refs)
    )
    |> MapSet.new()
  end

  defp worker_queue_positions do
    Repo.all(
      from w in Worker,
        where: w.status == :queued,
        order_by: [asc: w.queued_at, asc: w.inserted_at],
        select: w.ticket_ref
    )
    |> Enum.with_index(1)
    |> Map.new()
  end

  defp live_worker_last(last, %Session{status: status}) when status != :ended, do: last
  defp live_worker_last(_last, _session), do: nil

  defp worker_agent_name(nil, _agents), do: "you"

  defp worker_agent_name(id, agents) do
    case agents[id] do
      %Agent{name: name} -> name
      nil -> "an agent"
    end
  end

  defp filter_delegated_workers(views, %{agent: %{id: agent_id}} = thread) do
    project_id = thread.project && thread.project.id

    views
    |> Enum.filter(fn view ->
      view.state in @listed_worker_states and
        (view.worker.started_by_agent_id == agent_id or
           (is_binary(project_id) and is_nil(thread.record) and
              thread.project.lead_agent_id == agent_id))
    end)
    |> Enum.sort_by(fn v -> {delegated_rank(v.state), v.worker.inserted_at} end)
  end

  defp filter_delegated_workers(_views, _thread), do: []

  defp delegated_rank(:waiting), do: 0
  defp delegated_rank(:idle), do: 2
  defp delegated_rank(_active), do: 1

  @doc """
  Whether a worker view counts as active: queued, starting, running or
  waiting on the owner. An idle worker finished its turn, so the thread
  header, Activity and Project Work list it without counting it.
  """
  @spec active_worker?(map()) :: boolean()
  def active_worker?(%{state: state}), do: state in @active_worker_states
  def active_worker?(_view), do: false

  @doc """
  Puts where each worker runs on its view as `runs_on`
  (`WorkerComponents.worker_runs/3`), so a row follows its worker onto
  another harness. It reads the Worker template and the profile domains
  once, and only when a view does not read its session.
  """
  @spec attach_worker_runs([map()]) :: [map()]
  def attach_worker_runs(views) when is_list(views) do
    {version, domains} =
      if Enum.all?(views, &WorkerComponents.session_runs?/1) do
        {nil, nil}
      else
        template = Agents.get("worker")
        {template && Agents.current_version(template), Domains.snapshot(nil)}
      end

    Enum.map(views, &Map.put(&1, :runs_on, WorkerComponents.worker_runs(&1, version, domains)))
  end

  @doc "Enriches worker views with all waiting holds across each worker's sessions."
  def attach_worker_holds([]), do: []

  def attach_worker_holds(views) when is_list(views) do
    session_ids =
      views
      |> Enum.flat_map(&worker_session_ids/1)
      |> Enum.uniq()

    by_session =
      case session_ids do
        [] ->
          %{}

        ids ->
          Repo.all(
            from h in Hold,
              where: ^Hold.waiting(),
              where: h.session_id in ^ids,
              order_by: [asc: h.inserted_at]
          )
          |> Enum.map(&Hold.current/1)
          |> Enum.group_by(& &1.session_id)
      end

    Enum.map(views, fn view ->
      pending =
        view
        |> worker_session_ids()
        |> Enum.flat_map(&Map.get(by_session, &1, []))
        |> Enum.uniq_by(& &1.id)
        |> Enum.sort_by(&(&1.inserted_at || ~U[1970-01-01 00:00:00Z]), DateTime)

      Map.put(view, :pending_holds, pending)
    end)
  end

  @doc "Builds a `session_id => worker_meta` lookup map covering `session_id` and `session_ids`."
  def worker_lookup_map(views) when is_list(views) do
    Enum.reduce(views, %{}, fn view, acc ->
      meta = worker_meta(view)

      Enum.reduce(worker_session_ids(view), acc, fn sid, m ->
        Map.put_new(m, sid, meta)
      end)
    end)
  end

  def worker_lookup_map(_), do: %{}

  @doc "Pending holds belonging to active delegated workers, ordered oldest first."
  def delegated_holds(workers) when is_list(workers) do
    workers
    |> Enum.flat_map(&(Map.get(&1, :pending_holds) || []))
    |> Enum.uniq_by(& &1.id)
    |> Enum.sort_by(&(&1.inserted_at || ~U[1970-01-01 00:00:00Z]), DateTime)
  end

  def delegated_holds(_), do: []

  defp worker_session_ids(%{worker: w} = view) do
    s_id = view[:session] && view.session.id

    ([s_id, w.session_id] ++ List.wrap(w.session_ids))
    |> Enum.filter(&is_binary/1)
    |> Enum.uniq()
  end

  defp worker_session_ids(_), do: []

  defp worker_meta(%{worker: w} = view) do
    %{
      ref: w.ticket_ref,
      title: w.title || w.ticket_ref,
      mark: Map.get(view, :mark) || Icon.mark_for(w),
      harness: WorkerComponents.worker_runs(view).harness,
      path: "/chat/" <> w.ticket_ref
    }
  end

  @doc "Loads active and recent `Ontic.Flows` runs linked to `thread` (ordered active-first)."
  def thread_flows(thread, opts \\ [])
  def thread_flows(nil, _opts), do: []
  def thread_flows(%{kind: :worker}, _opts), do: []

  def thread_flows(%{record: %{id: thread_id}}, opts) when is_binary(thread_id) do
    session_ids = opts |> Keyword.get(:session_id) |> List.wrap() |> Enum.filter(&is_binary/1)

    Flows.for_thread(
      thread_id,
      opts |> Keyword.put_new(:limit, 12) |> Keyword.put(:session_ids, session_ids)
    )
  end

  def thread_flows(%{agent: %{id: agent_id}} = thread, opts) when is_binary(agent_id) do
    project_id =
      if thread.project && thread.project.lead_agent_id == agent_id,
        do: thread.project.id

    recent_sids =
      Repo.all(
        from s in Session,
          where: s.agent_id == ^agent_id and s.kind == :chat and is_nil(s.thread_id),
          order_by: [desc: s.inserted_at],
          limit: 5,
          select: s.id
      )

    session_ids =
      ([Keyword.get(opts, :session_id)] ++ recent_sids)
      |> Enum.filter(&is_binary/1)
      |> Enum.uniq()

    Flows.for_thread(
      nil,
      opts
      |> Keyword.put_new(:limit, 12)
      |> Keyword.put(:project_id, project_id)
      |> Keyword.put(:session_ids, session_ids)
    )
  end

  def thread_flows(_thread, _opts), do: []

  @doc """
  Computes the compact clickable header pill model for `#thread-autonomy-pill`
  from effective autonomy (`Autonomy.effective/2`) and permission mode.
  Performs zero database queries.
  """
  @spec autonomy_pill(map() | nil, atom() | nil) :: map()
  def autonomy_pill(autonomy, mode \\ nil) do
    eff = Autonomy.effective(autonomy, nil)
    grants = autonomy_grant_labels(eff)
    run_free? = mode in [:run_free, :gate_answered]

    grants_summary =
      case grants do
        [] -> nil
        [one] -> one
        [first | rest] -> "#{first} (+#{length(rest)})"
      end

    label =
      cond do
        run_free? and is_binary(grants_summary) -> "Run free · #{grants_summary}"
        run_free? -> "Run free · Drafts"
        is_binary(grants_summary) -> "Ask first · #{grants_summary}"
        true -> "Guarded · Ask first"
      end

    %{
      label: label,
      grants: grants,
      grant_count: length(grants),
      run_free?: run_free?,
      tone: if(run_free? or grants != [], do: :live, else: :quiet)
    }
  end

  defp autonomy_grant_labels(eff) do
    [
      eff["slack_reply"] && "Slack replies",
      eff["slack_post"] && "Slack posts",
      eff["slack_react_mark"] && "Slack reactions",
      eff["jira_comment"] && "Jira comments",
      eff["jira_transition"] && "Jira transitions",
      eff["jira_edit"] && "Jira edits",
      eff["cross_domain"] && "Cross-domain",
      eff["routines_auto"] && "Auto routines",
      eff["outside_agents"] && "Outside agent CLIs"
    ]
    |> Enum.filter(&is_binary/1)
  end

  @doc "Loads a single worker view by ticket_ref for inline `workers.start` cards."
  def worker_view_by_ref(ref) when is_binary(ref) do
    case Workers.get(ref) do
      %Worker{} = w ->
        [w] |> hydrate_worker_views() |> attach_worker_holds() |> List.first()

      _ ->
        nil
    end
  end

  def worker_view_by_ref(_), do: nil

  @doc "Batch the launch failures that still need a place in the transcript."
  def failed_starts([]), do: %{}

  def failed_starts(refs) do
    from(w in Worker, where: w.ticket_ref in ^refs)
    |> Repo.all()
    |> hydrate_worker_views()
    |> Enum.filter(&(&1.state in [:failed, :ended_early, :crashed]))
    |> Map.new(&{&1.worker.ticket_ref, &1})
  end

  ## Scrollback-proof Ledger (Commitments, Proposals, Open Holds, Decisions Attention)

  @doc """
  Loads the thread's open ledger state:
    * `waiting`: open holds/decision asks/routine proposals + open PM proposals
    * `commitments`: open ticket commitments (not vanishing after 15s!) + agent promises
    * `decisions`: contested/provisional/impacted project decisions needing review
  """
  def thread_ledger(nil, _focus), do: empty_ledger()

  def thread_ledger(thread, focus) do
    project = thread.project

    proposals =
      if project && is_binary(project.lead_agent_id), do: Proposal.pending(project), else: []

    commitments = open_commitments(thread, project)
    all_workers = list_thread_workers(thread)

    delegated_sids =
      all_workers |> filter_delegated_workers(thread) |> Enum.flat_map(&worker_session_ids/1)

    holds = open_holds(thread, project, delegated_sids)

    hold_workers =
      if holds != [] do
        (all_workers ++ list_workers_for_lookup(thread, holds))
        |> Enum.uniq_by(& &1.worker.id)
        |> worker_lookup_map()
      else
        %{}
      end

    decisions = attention_decisions(project, focus)

    waiting_count = length(proposals) + length(holds) + length(decisions)
    failed_commitments = Enum.count(commitments, &commitment_failed?/1)

    %{
      proposals: proposals,
      holds: holds,
      hold_workers: hold_workers,
      commitments: commitments,
      decisions: decisions,
      waiting_count: waiting_count,
      failed_commitments: failed_commitments,
      total: waiting_count + length(commitments)
    }
  end

  defp empty_ledger do
    %{
      proposals: [],
      holds: [],
      hold_workers: %{},
      commitments: [],
      decisions: [],
      waiting_count: 0,
      failed_commitments: 0,
      total: 0
    }
  end

  @doc "Open commitments (both ticket commitments past 15s and general promises)."
  def open_commitments(thread, project \\ nil) do
    thread_key =
      case thread do
        %{record: %{id: id}} when is_binary(id) -> {:thread, id}
        %{key: key} when not is_nil(key) -> key
        %{agent: %{id: id}} when is_binary(id) -> {:chat, id}
        _ -> nil
      end

    has_thread_api? =
      thread_key != nil and Code.ensure_loaded?(Commitment) and
        function_exported?(Commitment, :list_open_for_thread, 1)

    from_thread =
      if has_thread_api? do
        apply(Commitment, :list_open_for_thread, [thread_key])
      else
        []
      end

    # `Commitment.list_open_for_thread/1` already includes project commitments
    # for project threads and canonical chats; only fall back to project query
    # when the thread key did not cover them.
    covered_project? =
      has_thread_api? and match?({kind, _} when kind in [:thread, :chat, :agent], thread_key)

    from_project =
      cond do
        covered_project? ->
          []

        project && Code.ensure_loaded?(Commitment) &&
            function_exported?(Commitment, :list_open_for_project, 1) ->
          apply(Commitment, :list_open_for_project, [project.id])

        project ->
          project
          |> Commitment.latest()
          |> Enum.reject(&commitment_closed?/1)
          |> Enum.map(&normalize_commitment/1)

        true ->
          []
      end

    (Enum.map(from_thread, &normalize_commitment/1) ++
       Enum.map(from_project, &normalize_commitment/1))
    |> Enum.uniq_by(&Map.get(&1, :id))
  end

  defp normalize_commitment(%{kind: kind} = item) when kind in [:ticket, :promise], do: item

  defp normalize_commitment(%Commitment{} = row) do
    now = DateTime.utc_now()

    undoable? =
      is_nil(row.cancelled_at) and is_nil(row.dispatched_at) and
        row.dispatch_after != nil and DateTime.after?(row.dispatch_after, now)

    status =
      cond do
        is_binary(row.failure) and row.failure != "" -> :failed
        row.instruction == "hold" -> :held
        not is_nil(row.dispatched_at) -> :dispatched
        undoable? -> :queued
        true -> :open
      end

    %{
      kind: :ticket,
      id: row.id,
      project_id: row.project_id,
      thread_id: nil,
      session_id: row.dispatch_session_id,
      agent_id: nil,
      ticket: row.ticket,
      revision: row.revision,
      instruction: row.instruction,
      summary: row.outcome || row.quote || row.ticket,
      next_action: row.evidence,
      wake_trigger: nil,
      status: status,
      failure: row.failure,
      undoable?: undoable?,
      dispatch_after: row.dispatch_after,
      dispatched_at: row.dispatched_at,
      due_at: nil,
      inserted_at: row.inserted_at,
      updated_at: row.updated_at,
      record: row
    }
  end

  defp normalize_commitment(other), do: other

  defp commitment_closed?(%{cancelled_at: %DateTime{}}), do: true

  defp commitment_closed?(%{status: s}) when s in [:done, :cancelled, "done", "cancelled"],
    do: true

  defp commitment_closed?(%{observed: obs}) when obs in ["merged", "closed", "done"], do: true
  defp commitment_closed?(_), do: false

  def commitment_failed?(%{failure: f}) when is_binary(f) and f != "", do: true

  def commitment_failed?(%{status: s}) when s in [:blocked, :failed, "blocked", "failed"],
    do: true

  def commitment_failed?(_), do: false

  defp open_holds(thread, project, worker_session_ids) do
    agent_id = thread.agent && thread.agent.id
    project_id = project && project.id
    sids = worker_session_ids |> Enum.filter(&is_binary/1) |> Enum.uniq()

    query =
      cond do
        is_binary(agent_id) and is_binary(project_id) and sids != [] ->
          from h in Hold,
            where: ^Hold.waiting(),
            where:
              h.agent_id == ^agent_id or h.project_id == ^project_id or h.session_id in ^sids,
            order_by: [asc: h.inserted_at]

        is_binary(agent_id) and is_binary(project_id) ->
          from h in Hold,
            where: ^Hold.waiting(),
            where: h.agent_id == ^agent_id or h.project_id == ^project_id,
            order_by: [asc: h.inserted_at]

        is_binary(agent_id) and sids != [] ->
          from h in Hold,
            where: ^Hold.waiting(),
            where: h.agent_id == ^agent_id or h.session_id in ^sids,
            order_by: [asc: h.inserted_at]

        is_binary(agent_id) ->
          from h in Hold,
            where: ^Hold.waiting(),
            where: h.agent_id == ^agent_id,
            order_by: [asc: h.inserted_at]

        sids != [] ->
          from h in Hold,
            where: ^Hold.waiting(),
            where: h.session_id in ^sids,
            order_by: [asc: h.inserted_at]

        true ->
          nil
      end

    if query, do: query |> Repo.all() |> Enum.map(&Hold.current/1), else: []
  end

  defp attention_decisions(nil, _focus), do: []

  defp attention_decisions(project, focus) do
    if DomainFocus.matches?(project.domain, focus) do
      case Resolver.agreements(project) do
        %{attention: list} when is_list(list) -> list
        _ -> []
      end
    else
      []
    end
  end

  ## Actions on holds / commitments (defensive bridge)

  @doc "Answers a `:decision_ask` hold via `Holds.answer_decision/4` when exported, else approves."
  def answer_decision(hold_id, choice, note \\ nil, actor \\ :owner) do
    cond do
      Code.ensure_loaded?(Holds) and function_exported?(Holds, :answer_decision, 4) ->
        apply(Holds, :answer_decision, [hold_id, choice, note, [actor: actor]])

      Code.ensure_loaded?(Holds) and function_exported?(Holds, :answer_decision, 3) ->
        apply(Holds, :answer_decision, [hold_id, choice, note])

      true ->
        Holds.approve(actor, hold_id)
    end
  end

  @doc "Retries a failed/blocked commitment."
  def retry_commitment(id) do
    if Code.ensure_loaded?(Commitment) and function_exported?(Commitment, :retry_commitment, 1) do
      apply(Commitment, :retry_commitment, [id])
    else
      case Repo.get(Commitment, id) do
        %Commitment{} = row ->
          Ontic.Workers.Server.reconcile(row.project_id)
          {:ok, row}

        nil ->
          {:error, :not_found}
      end
    end
  end

  @doc "Marks a promise commitment resolved."
  def resolve_commitment(id, status \\ :done) do
    if Code.ensure_loaded?(Commitment) and function_exported?(Commitment, :resolve_promise, 2) do
      apply(Commitment, :resolve_promise, [id, [status: status]])
    else
      case Repo.get(Commitment, id) do
        %Commitment{} = row ->
          project = Ontic.Projects.get(row.project_id, as: :owner)
          if project, do: Commitment.undo(project, row.id), else: {:error, :not_found}

        nil ->
          {:error, :not_found}
      end
    end
  end

  ## Live Plan / Steps extraction (TodoWrite / update_plan / update_steps)

  @doc """
  Extracts the latest structured plan checklist (`[%{content:, status:}]`) from the
  current turn's calls, delegating to `Ontic.Activity.latest_plan/1` when available.
  """
  def latest_plan(state, progress \\ nil) do
    calls =
      cond do
        is_map(progress) and is_map(Map.get(progress, :run)) and
            is_list(Map.get(Map.get(progress, :run), :calls)) ->
          Map.get(progress, :run) |> Map.get(:calls)

        is_map(state) and is_binary(Map.get(state, :run)) and is_map(Map.get(state, :runs)) ->
          case Map.get(Map.get(state, :runs), Map.get(state, :run)) do
            %{calls: list} when is_list(list) -> list
            _ -> []
          end

        true ->
          []
      end

    cond do
      calls == [] ->
        []

      Code.ensure_loaded?(Activity) and function_exported?(Activity, :latest_plan, 1) ->
        normalize_plan(apply(Activity, :latest_plan, [calls]))

      true ->
        extract_plan_fallback(calls)
    end
  end

  defp extract_plan_fallback(calls) do
    calls
    |> Enum.reverse()
    |> Enum.find_value([], fn call ->
      plan_steps = if is_map(call), do: Map.get(call, :plan_steps)
      tool = if is_map(call), do: Map.get(call, :tool) || Map.get(call, :name)

      cond do
        is_list(plan_steps) and plan_steps != [] ->
          normalize_plan(plan_steps)

        tool in @plan_tools ->
          input = Map.get(call, :input) || Map.get(call, :args) || %{}
          steps = plan_steps_from_input(input)
          if steps != [], do: steps

        true ->
          nil
      end
    end)
  end

  defp plan_steps_from_input(input) when is_map(input) do
    raw =
      input["todos"] || input[:todos] ||
        input["steps"] || input[:steps] ||
        input["plan"] || input[:plan] || []

    if is_list(raw), do: normalize_plan(raw), else: []
  end

  defp plan_steps_from_input(_), do: []

  defp normalize_plan(steps) when is_list(steps) do
    steps
    |> Enum.map(fn
      %{} = s ->
        content =
          s[:content] || s["content"] || s[:title] || s["title"] ||
            s[:step] || s["step"] || ""

        status = normalize_step_status(s[:status] || s["status"])
        %{content: String.trim(to_string(content)), status: status}

      _ ->
        nil
    end)
    |> Enum.reject(&(is_nil(&1) or &1.content == ""))
  end

  defp normalize_plan(_), do: []

  defp normalize_step_status(s) when s in [:done, :completed, "done", "completed"], do: :done

  defp normalize_step_status(s) when s in [:in_progress, :running, "in_progress", "running"],
    do: :in_progress

  defp normalize_step_status(_), do: :pending

  ## Project Work tab loader

  @doc """
  Loads active/recent workers, watches, PR watches, routines, and commitments
  for a project using bounded SQL queries and summary projections (no unbounded
  `Workers.list/1` or heavy JSONB/setup_log payloads).

  Backwards-compatible with `project_work/1,2` (`lead` as `%Agent{}` or `nil`),
  and also accepts keyword options either as the 2nd argument (`project_work(project, opts)`)
  or 3rd argument (`project_work(project, lead, opts)`):

    * `:limit` — cap for watches, PR groups, routines, commitments, and proposals
      (default `#{@default_project_work_limit}`).
    * `:recent_workers_limit` — cap for finished recent workers loaded in SQL
      (default `#{@default_recent_workers_limit}`).
    * `:include_details` — when `false`, strips heavy PR `details["checks"]`
      JSONB in SQL (default `true` for backwards compatibility).
    * `:include_payloads` — when `true`, retains `worker.setup_log` (default `false`).
  """
  def project_work(project, lead_or_opts \\ nil, opts \\ [])

  def project_work(project, opts, []) when is_list(opts) do
    project_work(project, nil, opts)
  end

  def project_work(project, lead, opts) when is_list(opts) do
    row_limit = normalize_work_limit(opts[:limit], @default_project_work_limit)

    recent_limit =
      normalize_work_limit(
        opts[:recent_workers_limit],
        min(row_limit, @default_recent_workers_limit)
      )

    include_details? = Keyword.get(opts, :include_details, true)
    include_payloads? = Keyword.get(opts, :include_payloads, false)
    lead_id = lead && lead.id

    {active_rows, recent_rows, watches, routines, commitments, proposals} =
      Repo.read_many([
        fn -> load_project_active_workers(project.id, include_payloads?) end,
        fn -> load_project_recent_workers(project.id, recent_limit, include_payloads?) end,
        fn ->
          Repo.all(
            from w in Watch,
              where: w.status in [:active, :paused] and w.project_id == ^project.id,
              order_by: [asc: w.next_run_at, asc: w.inserted_at],
              limit: ^row_limit
          )
        end,
        fn ->
          routines_query =
            if is_binary(lead_id) do
              from s in Schedule,
                where:
                  is_nil(s.deleted_at) and (s.project_id == ^project.id or s.agent_id == ^lead_id),
                order_by: [asc: s.next_run_at, asc: s.inserted_at],
                limit: ^row_limit
            else
              from s in Schedule,
                where: is_nil(s.deleted_at) and s.project_id == ^project.id,
                order_by: [asc: s.next_run_at, asc: s.inserted_at],
                limit: ^row_limit
            end

          routines_query
          |> Repo.all()
          |> attach_latest_runs()
        end,
        fn -> open_commitments(nil, project) |> Enum.take(row_limit) end,
        fn ->
          if is_binary(project.lead_agent_id),
            do: Proposal.pending(project) |> Enum.take(row_limit),
            else: []
        end
      ])

    combined_workers =
      (active_rows ++ recent_rows)
      |> Enum.uniq_by(& &1.id)
      |> hydrate_worker_views()
      |> attach_worker_holds()

    {active_workers, recent_workers} =
      Enum.split_with(combined_workers, &(&1.state in @active_worker_states))

    recent_workers = Enum.take(recent_workers, recent_limit)

    pr_groups =
      PrWatchView.for_project(project, lead, combined_workers,
        limit: row_limit,
        include_details: include_details?
      )

    pr_watches = Enum.flat_map(pr_groups, fn g -> Enum.map(g.watchers, & &1.watch) end)

    %{
      active_workers: active_workers,
      recent_workers: recent_workers,
      watches: watches,
      pr_watches: pr_watches,
      pr_groups: pr_groups,
      routines: routines,
      commitments: commitments,
      proposals: proposals
    }
  end

  defp load_project_active_workers(project_id, include_payloads?) do
    live_session_exists =
      from s in Session,
        where:
          s.kind == :worker and s.ticket_ref == parent_as(:worker).ticket_ref and
            s.status != :ended,
        select: 1

    base =
      from w in Worker,
        as: :worker,
        where:
          w.project_id == ^project_id and is_nil(w.stopped_at) and is_nil(w.merged_at) and
            (w.status in [:queued, :starting] or
               (w.status == :started and exists(subquery(live_session_exists)))),
        order_by: [asc: w.inserted_at]

    base
    |> project_worker_columns(include_payloads?)
    |> Repo.all()
  end

  defp load_project_recent_workers(project_id, recent_limit, include_payloads?) do
    live_session_exists =
      from s in Session,
        where:
          s.kind == :worker and s.ticket_ref == parent_as(:worker).ticket_ref and
            s.status != :ended,
        select: 1

    base =
      from w in Worker,
        as: :worker,
        where:
          w.project_id == ^project_id and
            (not is_nil(w.stopped_at) or not is_nil(w.merged_at) or
               w.status not in [:queued, :starting, :started] or
               (w.status == :started and not exists(subquery(live_session_exists)))),
        order_by: [desc: w.updated_at, desc: w.inserted_at],
        limit: ^recent_limit

    base
    |> project_worker_columns(include_payloads?)
    |> Repo.all()
  end

  defp project_worker_columns(query, true), do: query

  defp project_worker_columns(query, false) do
    from w in query, select: struct(w, ^@worker_summary_fields)
  end

  defp normalize_work_limit(n, _default) when is_integer(n) and n > 0, do: n
  defp normalize_work_limit(_, default), do: default

  ## Helpers

  defp earliest_time([]), do: nil
  defp earliest_time(times), do: Enum.min(times, DateTime)

  @doc "Formats a compact countdown fallback string before the client JS `.Clock` ticks."
  def countdown_words(at, now \\ DateTime.utc_now())

  def countdown_words(%DateTime{} = at, now) do
    diff = DateTime.diff(at, now, :second)

    cond do
      diff <= 0 ->
        "due now"

      diff < 60 ->
        "in #{diff}s"

      diff < 3600 ->
        "in #{div(diff + 59, 60)} min"

      diff < 86_400 ->
        hours = div(diff, 3600)
        rem_min = div(rem(diff, 3600), 60)
        if rem_min > 0, do: "in #{hours} h #{rem_min} min", else: "in #{hours} h"

      true ->
        "in #{div(diff, 86_400)} days"
    end
  end

  def countdown_words(_, _), do: nil
end
