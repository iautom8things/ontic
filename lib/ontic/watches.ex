defmodule Ontic.Watches do
  @moduledoc """
  Watches (ontic.tools.watches): a session asks Ontic to wake it later,
  once (`timer`) or on an interval (`interval`), instead of a harness
  schedule (CronCreate, ScheduleWakeup, Antigravity's schedule), which
  keeps an idle harness process alive and dies with it. The ask-first floor
  denies one (ontic.runtime.floor.schedulers_denied); Run free allows it.

    * A watch targets only its own session's place: a chat agent's chat,
      a project thread or a worker (`target/1`). A helper, extractor or
      eval session cannot set one.
    * `create/3` screens the label, stop condition and dedupe key through
      `Ontic.Secrets` before anything is written, refusing on a finding or
      on no verdict. Under the `"ontic_watches"` advisory lock it checks
      the target limit before replacing a watch with the same dedupe key.
      It asks before exceeding the limit and inserts the row and
      its first `Ontic.Jobs.WatchTick` job in one transaction. It refuses a
      target that is already gone (`gone/1`), since no run could reach it.
      An interval repeats every 15 seconds or more until stopped or a
      configured limit. A timer runs once, and expires an
      hour after its run.
    * The wait before run k of an interval is `interval_seconds` times the
      backoff factor (1, 1.5 or 2) to the power k - 1, capped at
      `max_interval_seconds` (never below the interval), so run 1 waits
      exactly `interval_seconds`.
    * Each change broadcasts `{:watches, target}` on `topic/0`, which
      Session info reads only while it is open.
    * `cancel_for_target/2` ends a target's active watches, and stops its
      PR watches (`Ontic.PrWatcher.stop_for_target/2`): the owner's End
      session (`Ontic.Runtime.end_session/2` with `:ended_by_owner`),
      `Ontic.Workers.stop/3` and `Ontic.Threads.archive/1` call it.

  Watches are unaudited rows, like sessions, and hold no prompt.
  """
  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ontic.{Domains, Repo, Secrets}
  alias Ontic.Jobs.WatchTick
  alias Ontic.Sessions.Session
  alias Ontic.Threads.Thread
  alias Ontic.Watches.{Governance, Watch}
  alias Ontic.Workers.Worker

  @integer_max 2_147_483_647
  @timer_grace 3_600
  @lock "ontic_watches"
  @topic "watches"
  @key_max 120

  @type target :: {:agent | :thread | :worker, String.t()}

  @doc "The pubsub topic watch changes go out on."
  @spec topic() :: String.t()
  def topic, do: Ontic.Env.test_topic(@topic)

  @doc "How many active watches one target may hold."
  @spec caps() :: %{per_target: pos_integer()}
  def caps, do: %{per_target: Ontic.Settings.limit(:watch_per_target_cap)}

  @doc """
  Whether Recovery has reconciled watches since this VM started
  (`Ontic.Watches.Reconcile.boot/1`). Ticks before then snooze.
  """
  @spec ready?() :: boolean()
  def ready? do
    case Keyword.fetch(Ontic.Env.get(__MODULE__, []), :ready) do
      {:ok, ready} -> ready
      :error -> :persistent_term.get({:ontic_watches, :ready}, false)
    end
  end

  @doc "The place a session's watches wake: its thread, its chat agent or its worker."
  @spec target(Session.t()) :: {:ok, target()} | {:error, String.t()}
  def target(%Session{kind: :chat, thread_id: id}) when is_binary(id), do: {:ok, {:thread, id}}
  def target(%Session{kind: :chat, agent_id: id}) when is_binary(id), do: {:ok, {:agent, id}}

  def target(%Session{kind: :worker, ticket_ref: ref}) when is_binary(ref),
    do: {:ok, {:worker, ref}}

  def target(%Session{}),
    do:
      {:error,
       "A watch wakes a chat, a project thread or a worker. This session runs inside another task, so it cannot set one."}

  ## Create

  @doc """
  Sets a watch on `session`'s own target from the tool's `args` (string
  keys: kind, label, delay_seconds, interval_seconds, max_runs,
  expires_in_seconds, backoff, max_interval_seconds, stop_condition,
  dedupe_key), at `now`.
  """
  @spec create(Session.t(), map(), DateTime.t()) ::
          {:ok, Watch.t() | %{hold: String.t()}} | {:error, String.t()}
  def create(%Session{} = session, args, now \\ DateTime.utc_now()) do
    profile = {session.harness, session.profile}
    domain = session.domain || Domains.domain_of(profile)

    with {:ok, target} <- target(session),
         true <-
           Domains.allowed?(domain, profile) ||
             {:error, "This profile cannot set a watch in this domain."},
         :ok <- live_target(target),
         {:ok, attrs} <- attrs(args, now),
         :ok <- screen(attrs) do
      {type, id} = target

      attrs =
        Map.merge(attrs, %{
          target_type: type,
          target_id: id,
          project_id: session.project_id,
          domain: domain,
          created_by_agent_id: session.agent_id,
          created_by_session_id: session.id,
          status: :active
        })

      case insert(attrs, session, args, now) do
        {:ok, %{hold: _}} = waiting ->
          waiting

        {:ok, watch} ->
          broadcast(target)
          {:ok, watch}

        {:error, message} ->
          {:error, message}
      end
    end
  end

  defp live_target({type, id}) do
    case gone(%Watch{target_type: type, target_id: id}) do
      nil -> :ok
      reason -> {:error, "No watch was set: #{why(reason)}, so it would never run."}
    end
  end

  @doc false
  def lock_target!(session, expected) do
    current = Ontic.Runtime.Records.lock_live_session(session.id)

    unless current && target(current) == {:ok, expected} do
      Repo.rollback("No watch was set because the session ended or its target changed.")
    end
  end

  defp insert(attrs, session, _args, now) do
    Repo.transaction(fn ->
      lock_target!(session, {attrs.target_type, attrs.target_id})
      Repo.advisory_lock!(@lock)
      previous = replacement(attrs, session)
      running = active_count(attrs.target_type, attrs.target_id) - if(previous, do: 1, else: 0)
      limit = caps().per_target

      if running + 1 > limit do
        Logger.info(
          "Advisory soft limit exceeded for watches.create: target=#{attrs.target_type}:#{attrs.target_id} running=#{running} limit=#{limit}"
        )
      end

      if previous, do: end_all([previous], :cancelled, :replaced, now)
      watch = Repo.insert!(struct(Watch, attrs))
      {:ok, _job} = schedule(watch, watch.next_run_at)
      watch
    end)
  end

  defp replacement(%{dedupe_key: nil}, _session), do: nil

  defp replacement(%{dedupe_key: key, target_type: type, target_id: id}, session) do
    existing =
      Repo.one(
        from w in Watch,
          where:
            w.status in [:active, :paused] and w.target_type == ^type and w.target_id == ^id and
              w.dedupe_key == ^key,
          select: {w.id, w.domain}
      )

    # Replacement cancels the previous watch, so it needs the same access.
    case existing do
      nil ->
        nil

      {watch_id, domain} ->
        if Domains.allowed?(domain, {session.harness, session.profile}) do
          watch_id
        else
          Repo.rollback("This session cannot replace that watch.")
        end
    end
  end

  defp active_count(type, id),
    do:
      Repo.one(
        from w in Watch,
          where: w.status in [:active, :paused] and w.target_type == ^type and w.target_id == ^id,
          select: count(w.id)
      )

  @doc "Inserts `watch`'s next tick job, at `at`. Callers run it inside their transaction."
  @spec schedule(Watch.t(), DateTime.t()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def schedule(watch, at), do: schedule(watch, at, %{})

  @doc false
  def schedule(%Watch{id: id}, at, args) do
    Oban.insert(
      WatchTick.new(Map.put(args, "watch_id", id),
        scheduled_at: at,
        replace: [
          scheduled: [:scheduled_at, :args],
          available: [:scheduled_at, :args],
          retryable: [:scheduled_at, :args]
        ]
      )
    )
  end

  @doc false
  # Oban's Basic engine returns `{:ok, %Oban.Job{id: nil, conflict?: true}}`
  # when a unique advisory lock is briefly contended. Retry once cleanly instead
  # of crashing the caller or dropping the job silently.
  def schedule_confirmed(watch, at, args \\ %{}, attempts \\ 2)

  def schedule_confirmed(watch, at, args, attempts) do
    case schedule(watch, at, args) do
      {:ok, %Oban.Job{id: id} = job} when not is_nil(id) ->
        {:ok, job}

      {:ok, %Oban.Job{id: nil}} when attempts > 1 ->
        schedule_confirmed(watch, at, args, attempts - 1)

      {:ok, %Oban.Job{id: nil}} ->
        {:error, :conflict_locked}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp attrs(args, now) do
    stop = blank(args["stop_condition"])
    prompt = blank(args["prompt"] || args["reason"])

    with {:ok, label} <- label(args["label"]),
         {:ok, key} <- dedupe_key(args["dedupe_key"]),
         {:ok, kind} <- kind(args),
         {:ok, timing} <- timing(kind, args, now) do
      {:ok,
       Map.merge(timing, %{
         kind: kind,
         label: label,
         prompt: prompt,
         stop_condition: stop,
         dedupe_key: key
       })}
    end
  end

  defp kind(args) do
    case blank(args["kind"]) do
      nil -> {:ok, if(int(args["interval_seconds"]), do: :interval, else: :timer)}
      "timer" -> {:ok, :timer}
      "interval" -> {:ok, :interval}
      _other -> {:error, "kind must be timer or interval."}
    end
  end

  defp timing(:timer, args, now) do
    case int(args["delay_seconds"]) do
      delay when is_integer(delay) and delay >= 1 and delay <= @integer_max ->
        at = DateTime.add(now, delay, :second)

        {:ok,
         %{
           max_runs: 1,
           next_run_at: at,
           expires_at: DateTime.add(at, @timer_grace)
         }}

      _other ->
        {:error, "A timer needs delay_seconds, a positive number of seconds."}
    end
  end

  defp timing(:interval, args, now) do
    with {:ok, interval} <- interval(int(args["interval_seconds"])),
         {:ok, runs} <- runs(int(args["max_runs"])),
         {:ok, ttl} <- ttl(int(args["expires_in_seconds"])),
         :ok <- fits(interval, ttl),
         {:ok, backoff} <- backoff(args["backoff"]),
         {:ok, max_interval} <- max_interval(int(args["max_interval_seconds"])) do
      {:ok,
       %{
         interval_seconds: interval,
         max_runs: runs,
         backoff: backoff,
         max_interval_seconds: max_interval,
         next_run_at: DateTime.add(now, interval, :second),
         expires_at: ttl_end(now, ttl)
       }}
    end
  end

  defp interval(n) when is_integer(n) do
    min = Governance.min_interval()

    if n in min..@integer_max,
      do: {:ok, n},
      else: {:error, "An interval watch needs interval_seconds of #{min} or more."}
  end

  defp interval(_n),
    do:
      {:error,
       "An interval watch needs interval_seconds of #{Governance.min_interval()} or more."}

  defp runs(nil), do: {:ok, nil}
  defp runs(n) when is_integer(n) and n in 1..@integer_max, do: {:ok, n}
  defp runs(_n), do: {:error, "max_runs must be positive."}

  defp ttl(nil), do: {:ok, nil}

  defp ttl(n) when is_integer(n) do
    min = Governance.min_interval()

    if n >= min and n <= @integer_max,
      do: {:ok, n},
      else: {:error, "expires_in_seconds must be #{min} or more."}
  end

  defp ttl(_n), do: {:error, "expires_in_seconds must be #{Governance.min_interval()} or more."}

  defp fits(interval, ttl) when is_nil(ttl) or interval < ttl, do: :ok

  defp fits(_interval, _ttl),
    do: {:error, "interval_seconds must be shorter than the watch's life, expires_in_seconds."}

  defp backoff(nil), do: {:ok, :none}
  defp backoff(false), do: {:ok, :none}
  defp backoff(true), do: {:ok, :x1_5}

  defp backoff(value) when is_binary(value) do
    case String.trim(value) do
      "" -> {:ok, :none}
      "none" -> {:ok, :none}
      "false" -> {:ok, :none}
      "true" -> {:ok, :x1_5}
      "1.5x" -> {:ok, :x1_5}
      "2x" -> {:ok, :x2}
      _other -> {:error, "backoff must be none, 1.5x, 2x, or a boolean."}
    end
  end

  defp backoff(_other), do: {:error, "backoff must be none, 1.5x, 2x, or a boolean."}

  defp max_interval(nil), do: {:ok, 3600}

  defp max_interval(n) when is_integer(n) do
    min = Governance.min_interval()

    if n in min..@integer_max,
      do: {:ok, n},
      else: {:error, "max_interval_seconds must be #{min} or more."}
  end

  defp max_interval(_n),
    do: {:error, "max_interval_seconds must be #{Governance.min_interval()} or more."}

  defp ttl_end(_, nil), do: nil
  defp ttl_end(now, seconds), do: DateTime.add(now, seconds, :second)

  defp label(value) do
    case blank(value) do
      nil -> {:error, "label is required."}
      label -> {:ok, label}
    end
  end

  defp dedupe_key(value) do
    key = blank(value)

    if key && (byte_size(key) > @key_max * 4 or String.length(key) > @key_max),
      do: {:error, "dedupe_key takes #{@key_max} characters at most."},
      else: {:ok, key}
  end

  defp blank(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp blank(_value), do: nil

  defp int(n) when is_integer(n), do: n
  defp int(n) when is_float(n) and n == trunc(n), do: trunc(n)

  defp int(n) when is_binary(n) do
    case Integer.parse(String.trim(n)) do
      {value, ""} -> value
      _other -> :invalid
    end
  end

  defp int(nil), do: nil
  defp int(_n), do: :invalid

  # The label, prompt, stop condition and dedupe key, before anything is written.
  defp screen(attrs) do
    [
      label: attrs.label,
      prompt: attrs[:prompt],
      stop_condition: attrs.stop_condition,
      dedupe_key: attrs.dedupe_key
    ]
    |> Enum.reject(fn {_field, text} -> is_nil(text) end)
    |> Enum.reduce_while(:ok, fn {field, text}, :ok ->
      case Secrets.screen(text) do
        :clean ->
          {:cont, :ok}

        {:found, _findings} ->
          {:halt,
           {:error,
            "The #{field} looks like it holds a secret, so no watch was set. Leave it out and try again."}}

        {:error, reason} ->
          Logger.warning("watch #{field} not screened: #{inspect(reason)}")

          {:halt,
           {:error,
            "Ontic could not check the #{field} for secrets, so no watch was set. Try again."}}
      end
    end)
  end

  ## Read

  @doc """
  The active watches, soonest first. Options: `:target` (one target's),
  `:work_only` (a work session's read: only work-domain watches).
  """
  @spec list(keyword()) :: [Watch.t()]
  def list(opts \\ []) do
    statuses = if opts[:include_paused], do: [:active, :paused], else: [:active]

    query =
      from w in Watch,
        where: w.status in ^statuses,
        order_by: [asc: w.next_run_at, asc: w.inserted_at]

    query =
      case opts[:target] do
        {type, id} -> from w in query, where: w.target_type == ^type and w.target_id == ^id
        nil -> query
      end

    query = if opts[:work_only], do: from(w in query, where: w.domain == :work), else: query
    Repo.all(query)
  end

  @doc "A watch as a tool answers it."
  @spec describe(Watch.t(), target() | nil) :: map()
  def describe(%Watch{} = w, mine \\ nil) do
    %{
      id: w.id,
      label: w.label,
      kind: w.kind,
      status: w.status,
      target: "#{w.target_type}:#{w.target_id}",
      mine: mine == {w.target_type, w.target_id},
      interval_seconds: w.interval_seconds,
      backoff: backoff_word(w.backoff),
      runs: progress(w, w.runs_count),
      held: w.held,
      quiet_streak: w.quiet_streak,
      next_run_at: w.next_run_at,
      expires_at: w.expires_at,
      prompt: w.prompt,
      stop_condition: w.stop_condition,
      dedupe_key: w.dedupe_key
    }
    |> Map.reject(fn {_k, v} -> is_nil(v) end)
  end

  @doc """
  Fast summary of every active guard (watches, PR watches, recurring routines,
  and delegated workers) for `target`:

    * `{:agent, agent_id}` or `{:chat, agent_id}`: canonical chat agent
    * `{:thread, thread_id}`: project or standalone thread
    * `{:worker, ticket_ref}`: worker thread
    * `{:project, project_id}`: project-wide summary
    * `:all`: global summary (e.g. Home)
    * `nil`: empty zeroed summary
  """
  @spec guard_summary(
          target()
          | {:chat, String.t()}
          | {:project, String.t()}
          | :all
          | nil
        ) :: map()
  def guard_summary(nil), do: empty_guard_summary()
  def guard_summary({:chat, id}), do: guard_summary({:agent, id})

  def guard_summary(target) do
    {watches, pr_watches, routines, delegated_count} =
      Repo.read_many([
        fn -> guard_watches(target) end,
        fn -> guard_pr_watches(target) end,
        fn -> guard_routines(target) end,
        fn -> guard_delegated_count(target) end
      ])

    active_watches = Enum.count(watches, &(&1.status == :active and &1.held != :budget))
    paused_watches = Enum.count(watches, &(&1.status == :paused))
    held_watches = Enum.count(watches, &(&1.status == :active and &1.held == :budget))
    active_pr = Enum.count(pr_watches, &(&1.status == :active))

    errored_pr =
      Enum.count(pr_watches, fn w ->
        w.status in [:errored, :paused] or (is_binary(w.error) and w.error != "")
      end)

    next_times =
      for(w <- watches, w.status == :active, %DateTime{} = at <- [w.next_run_at], do: at) ++
        for(r <- routines, %DateTime{} = at <- [r.next_run_at], do: at)

    next_run_at =
      case next_times do
        [] -> nil
        times -> Enum.min(times, DateTime)
      end

    %{
      active_watches: active_watches,
      paused_watches: paused_watches,
      held_watches: held_watches,
      pr_watches: active_pr,
      errored_pr_watches: errored_pr,
      routines: length(routines),
      delegated_workers: delegated_count,
      next_run_at: next_run_at,
      watches: watches,
      pr_watches_list: pr_watches,
      routines_list: routines
    }
  end

  defp empty_guard_summary do
    %{
      active_watches: 0,
      paused_watches: 0,
      held_watches: 0,
      pr_watches: 0,
      errored_pr_watches: 0,
      routines: 0,
      delegated_workers: 0,
      next_run_at: nil,
      watches: [],
      pr_watches_list: [],
      routines_list: []
    }
  end

  defp guard_watches(:all), do: list(include_paused: true)

  defp guard_watches({:project, project_id}) when is_binary(project_id) do
    Repo.all(
      from w in Watch,
        where: w.status in [:active, :paused] and w.project_id == ^project_id,
        order_by: [asc: w.next_run_at, asc: w.inserted_at]
    )
  end

  defp guard_watches({type, id}) when type in [:agent, :thread, :worker] and is_binary(id),
    do: list(target: {type, id}, include_paused: true)

  defp guard_watches(_), do: []

  defp guard_pr_watches(:all) do
    Repo.all(
      from w in Ontic.PrWatcher.Watch,
        where: w.status in [:active, :paused, :errored],
        order_by: [desc: w.updated_at]
    )
  end

  defp guard_pr_watches({:project, project_id}) when is_binary(project_id) do
    lead_id =
      Repo.one(
        from p in Ontic.Projects.Project, where: p.id == ^project_id, select: p.lead_agent_id
      )

    thread_ids =
      Repo.all(
        from t in Thread,
          where: t.project_id == ^project_id and is_nil(t.archived_at),
          select: t.id
      )

    worker_refs =
      Repo.all(from w in Worker, where: w.project_id == ^project_id, select: w.ticket_ref)

    Repo.all(
      from w in Ontic.PrWatcher.Watch,
        where:
          w.status in [:active, :paused, :errored] and
            ((w.target_kind == :agent and w.target_ref == ^lead_id) or
               (w.target_kind == :thread and w.target_ref in ^thread_ids) or
               (w.target_kind == :worker and w.target_ref in ^worker_refs)),
        order_by: [desc: w.updated_at]
    )
  end

  defp guard_pr_watches({type, id}) when type in [:agent, :thread, :worker] and is_binary(id) do
    Repo.all(
      from w in Ontic.PrWatcher.Watch,
        where:
          w.status in [:active, :paused, :errored] and w.target_kind == ^type and
            w.target_ref == ^id,
        order_by: [desc: w.updated_at]
    )
  end

  defp guard_pr_watches(_), do: []

  defp guard_routines(:all) do
    Repo.all(
      from s in Ontic.Schedules.Schedule,
        where: s.enabled and is_nil(s.deleted_at),
        order_by: [asc_nulls_last: s.next_run_at, asc: s.inserted_at]
    )
  end

  defp guard_routines({:agent, id}) when is_binary(id) do
    Repo.all(
      from s in Ontic.Schedules.Schedule,
        where: s.agent_id == ^id and s.enabled and is_nil(s.deleted_at),
        order_by: [asc_nulls_last: s.next_run_at, asc: s.inserted_at]
    )
  end

  defp guard_routines({:thread, id}) when is_binary(id) do
    Repo.all(
      from s in Ontic.Schedules.Schedule,
        where: s.thread_id == ^id and s.enabled and is_nil(s.deleted_at),
        order_by: [asc_nulls_last: s.next_run_at, asc: s.inserted_at]
    )
  end

  defp guard_routines({:project, id}) when is_binary(id) do
    Repo.all(
      from s in Ontic.Schedules.Schedule,
        where: s.project_id == ^id and s.enabled and is_nil(s.deleted_at),
        order_by: [asc_nulls_last: s.next_run_at, asc: s.inserted_at]
    )
  end

  defp guard_routines(_), do: []

  defp guard_delegated_count(:all) do
    local =
      Repo.aggregate(
        from(w in Worker,
          left_join: s in Session,
          on: s.id == w.session_id,
          where:
            w.status in [:queued, :starting] or
              (w.status == :started and is_nil(w.stopped_at) and
                 (is_nil(s.id) or s.status != :ended))
        ),
        :count
      )

    remote =
      Repo.aggregate(
        from(r in Ontic.Fleet.RemoteNotify, where: r.status == :active),
        :count
      )

    local + remote
  end

  defp guard_delegated_count({:agent, agent_id}) when is_binary(agent_id) do
    local =
      Repo.aggregate(
        from(w in Worker,
          join: starter in Session,
          on: starter.id == w.started_by_session_id,
          left_join: s in Session,
          on: s.id == w.session_id,
          where:
            starter.agent_id == ^agent_id and starter.kind == :chat and is_nil(starter.thread_id) and
              (w.status in [:queued, :starting] or
                 (w.status == :started and is_nil(w.stopped_at) and
                    (is_nil(s.id) or s.status != :ended)))
        ),
        :count
      )

    remote =
      Repo.aggregate(
        from(r in Ontic.Fleet.RemoteNotify,
          where:
            r.starter_agent_id == ^agent_id and is_nil(r.starter_thread_id) and
              r.status == :active
        ),
        :count
      )

    local + remote
  end

  defp guard_delegated_count({:thread, thread_id}) when is_binary(thread_id) do
    local =
      Repo.aggregate(
        from(w in Worker,
          join: starter in Session,
          on: starter.id == w.started_by_session_id,
          left_join: s in Session,
          on: s.id == w.session_id,
          where:
            starter.thread_id == ^thread_id and
              (w.status in [:queued, :starting] or
                 (w.status == :started and is_nil(w.stopped_at) and
                    (is_nil(s.id) or s.status != :ended)))
        ),
        :count
      )

    remote =
      Repo.aggregate(
        from(r in Ontic.Fleet.RemoteNotify,
          where: r.starter_thread_id == ^thread_id and r.status == :active
        ),
        :count
      )

    local + remote
  end

  defp guard_delegated_count({:project, project_id}) when is_binary(project_id) do
    local =
      Repo.aggregate(
        from(w in Worker,
          left_join: s in Session,
          on: s.id == w.session_id,
          where:
            w.project_id == ^project_id and
              (w.status in [:queued, :starting] or
                 (w.status == :started and is_nil(w.stopped_at) and
                    (is_nil(s.id) or s.status != :ended)))
        ),
        :count
      )

    remote =
      Repo.aggregate(
        from(r in Ontic.Fleet.RemoteNotify,
          where: r.project_id == ^project_id and r.status == :active
        ),
        :count
      )

    local + remote
  end

  defp guard_delegated_count(_), do: 0

  def progress(%Watch{max_runs: nil}, n), do: to_string(n)
  def progress(w, n), do: "#{n} of #{w.max_runs}"

  defp backoff_word(:x1_5), do: "1.5x"
  defp backoff_word(:x2), do: "2x"
  defp backoff_word(_none), do: "none"

  ## Timing

  @doc """
  Seconds before run `run` (1 for the first) of an interval watch:
  `interval_seconds` times the backoff factor to the power run - 1,
  capped at `max_interval_seconds` but never below the interval.
  """
  @spec wait(Watch.t(), pos_integer()) :: pos_integer()
  def wait(%Watch{interval_seconds: interval, backoff: :none}, _run) when is_integer(interval),
    do: interval

  def wait(%Watch{interval_seconds: interval} = w, run) when is_integer(interval) do
    cap = max(interval, w.max_interval_seconds || 3_600)
    raw = interval * :math.pow(factor(w.backoff), min(run - 1, 30))
    base = min(round(raw), cap)
    quiet_threshold = max(Governance.quiet_backoff_after() - 1, 0)
    steps = min(max(w.quiet_streak - quiet_threshold, 0), 20)
    min(cap, max(base, base * Integer.pow(2, steps)))
  end

  defp factor(:x1_5), do: 1.5
  defp factor(:x2), do: 2.0
  defp factor(_none), do: 1.0

  ## End

  @doc """
  Cancels `session`'s own active watch `id`. A watch of another target,
  or one already ended, answers an error.
  """
  @spec cancel(Session.t(), String.t(), DateTime.t()) ::
          {:ok, Watch.t()} | {:error, String.t()}
  def cancel(%Session{} = session, id, now \\ DateTime.utc_now()) do
    with {:ok, {type, target_id} = target} <- target(session),
         {:ok, uuid} <- uuid(id),
         %Watch{status: status} = watch when status in [:active, :paused] <-
           Repo.get_by(Watch, id: uuid, target_type: type, target_id: target_id),
         true <- Domains.allowed?(watch.domain, {session.harness, session.profile}) do
      end_all([watch.id], :cancelled, :cancelled, now)
      broadcast(target)
      {:ok, Repo.reload!(watch)}
    else
      {:error, message} -> {:error, message}
      _none -> {:error, "This session has no active watch #{id}. watches.list shows yours."}
    end
  end

  defp uuid(id) do
    case Ecto.UUID.cast(id || "") do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, "This session has no active watch #{id}. watches.list shows yours."}
    end
  end

  @doc """
  The owner's Stop watch on /schedules: ends active watch `id` as cancelled,
  whatever its target, and tells pages. A watch already ended, or no
  watch, answers `{:error, :not_active}`.
  """
  @spec cancel_by_owner(String.t(), DateTime.t()) :: {:ok, Watch.t()} | {:error, :not_active}
  def cancel_by_owner(id, now \\ DateTime.utc_now()) do
    with {:ok, uuid} <- Ecto.UUID.cast(id || ""),
         %Watch{status: state} = watch when state in [:active, :paused] <- get_watch_core(uuid) do
      end_all([watch.id], :cancelled, :cancelled, now)
      broadcast({watch.target_type, watch.target_id})
      {:ok, get_watch_core(watch.id)}
    else
      _none -> {:error, :not_active}
    end
  end

  defp get_watch_core(uuid) do
    Repo.one(
      from w in Watch,
        where: w.id == ^uuid,
        select:
          struct(w, [
            :id,
            :project_id,
            :domain,
            :kind,
            :status,
            :target_type,
            :target_id,
            :created_by_agent_id,
            :created_by_session_id,
            :dedupe_key,
            :quiet_since,
            :quiet_streak,
            :changed_run,
            :held,
            :budget_until,
            :budget_count,
            :reserved,
            :max_runs,
            :runs_count,
            :interval_seconds,
            :backoff,
            :max_interval_seconds,
            :expires_at,
            :next_run_at,
            :last_run_at,
            :ended_at,
            :end_reason,
            :consecutive_errors,
            :label,
            :stop_condition,
            :inserted_at,
            :updated_at
          ])
    )
  end

  @doc """
  Ends every active watch on `target` as cancelled with `reason`, and
  cancels their jobs. The target's active PR watches stop with them.
  Session rotations (`:handed_off`) preserve all active watches and PR watches.
  Returns how many watches it ended.
  """
  @spec cancel_for_target(target(), atom() | String.t(), DateTime.t()) :: non_neg_integer()
  def cancel_for_target(target, reason, now \\ DateTime.utc_now())

  def cancel_for_target(_target, reason, _now)
      when reason in [:handed_off, "handed_off"],
      do: 0

  def cancel_for_target({type, id} = target, reason, now)
      when is_binary(id) do
    ids =
      Repo.all(
        from w in Watch,
          where: w.status in [:active, :paused] and w.target_type == ^type and w.target_id == ^id,
          select: w.id
      )

    n = end_all(ids, :cancelled, reason, now)
    if n > 0, do: broadcast(target)
    _ = Ontic.PrWatcher.stop_for_target(target, now)
    n
  end

  @doc """
  The owner ended session `session_id`: its target's watches end with it.
  Session rotations (`:handed_off`) preserve all watches and PR watches.
  """
  @spec cancel_for_session(String.t(), atom() | String.t()) :: non_neg_integer()
  def cancel_for_session(session_id, reason \\ :ended_by_owner)

  def cancel_for_session(_session_id, reason)
      when reason in [:handed_off, "handed_off"],
      do: 0

  def cancel_for_session(session_id, reason) do
    with %Session{} = session <- Repo.get(Session, session_id),
         {:ok, target} <- target(session) do
      cancel_for_target(target, reason)
    else
      _none -> 0
    end
  end

  defp end_all([], _status, _reason, _now), do: 0

  defp end_all(ids, status, reason, now) do
    n =
      from(w in Watch, where: w.id in ^ids and w.status in [:active, :paused])
      |> Governance.finish_all(
        status: status,
        end_reason: Ontic.Compat.LegacyOwner.end_reason(reason),
        ended_at: now,
        updated_at: now
      )

    cancel_jobs(ids)
    n
  end

  @doc false
  def cancel_jobs(ids) do
    ids = Enum.map(ids, &to_string/1)

    Oban.cancel_all_jobs(
      from j in Oban.Job,
        where:
          j.worker == ^inspect(WatchTick) and j.state in ["available", "scheduled", "retryable"] and
            fragment("?->>'watch_id'", j.args) in ^ids and
            is_nil(fragment("?->>'pending_session'", j.args))
    )
  end

  @doc "Ends `watch` with `status` and `reason` at `now`."
  @spec finish!(Watch.t(), atom(), atom() | String.t(), DateTime.t()) :: Watch.t()
  def finish!(%Watch{} = watch, status, reason, now) do
    watch
    |> Ecto.Changeset.change(
      status: status,
      end_reason: Ontic.Compat.LegacyOwner.end_reason(reason),
      ended_at: now
    )
    |> Repo.update!()
  end

  @doc """
  Why `watch`'s target can take no more runs, or nil: the owner ended its
  newest session, its worker was stopped, merged or lost its worktree, or
  its thread was archived.
  """
  @spec gone(Watch.t()) :: atom() | nil
  def gone(%Watch{target_type: :worker, target_id: ref}) do
    case Repo.get_by(Worker, ticket_ref: ref) do
      %Worker{stopped_at: %DateTime{}} -> :worker_stopped
      %Worker{worktree_removed_at: %DateTime{}} -> :worktree_removed
      %Worker{stage: :merged} -> :worker_merged
      _live -> owner_ended(from s in Session, where: s.kind == :worker and s.ticket_ref == ^ref)
    end
  end

  def gone(%Watch{target_type: :thread, target_id: id}) do
    case Repo.get(Thread, id) do
      nil -> :thread_archived
      %Thread{archived_at: %DateTime{}} -> :thread_archived
      _open -> owner_ended(from s in Session, where: s.thread_id == ^id)
    end
  end

  def gone(%Watch{target_type: :agent, target_id: id}),
    do:
      owner_ended(
        from s in Session, where: s.kind == :chat and s.agent_id == ^id and is_nil(s.thread_id)
      )

  @doc "Why a gone target takes no more runs, as a clause: \"this worker was stopped\"."
  @spec why(atom()) :: String.t()
  def why(:worker_stopped), do: "this worker was stopped"
  def why(:worktree_removed), do: "this worker's worktree was removed"
  def why(:worker_merged), do: "this worker's change merged"
  def why(:thread_archived), do: "this thread was archived"

  def why(:ended_by_owner),
    do: "#{Ontic.Identity.display_name()} ended this session"

  defp owner_ended(query) do
    newest =
      Repo.one(
        from s in query,
          order_by: [desc: s.inserted_at, desc: s.updated_at],
          limit: 1,
          select: s.end_reason
      )

    if newest == :ended_by_owner, do: newest
  end

  @doc "Tells pages that `target`'s watches changed."
  @spec broadcast(target()) :: :ok
  def broadcast(target) do
    Phoenix.PubSub.broadcast(Ontic.PubSub, Ontic.Agents.Presence.topic(), {:rail_guard, target})
    Phoenix.PubSub.broadcast(Ontic.PubSub, topic(), {:watches, target})
  end
end
