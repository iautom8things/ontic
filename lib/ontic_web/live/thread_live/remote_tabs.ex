defmodule OnticWeb.ThreadLive.RemoteTabs do
  @moduledoc """
  Ledger and Context of a linked machine's thread (ontic.web.threads.req.linked_tabs),
  both ends of them.

  The machine that runs the thread reads them as its own page does and answers
  with `json/3`, only the fields the tabs draw and only rows of the domains the
  asking machine may see. `act/4` runs a tab's button there, on a row that tab
  lists for that machine and on nothing else.

  The machine the owner looks from turns the answer back into what
  `ThreadTrustComponents.inspector_ledger/1` and
  `ThreadContextComponents.inspector_context/1` draw, with `ledger/2` and `context/1`.
  A row it cannot read, from a newer Ontic, is left out.
  """

  import Ecto.Query, only: [from: 2]

  alias Ontic.{Ontology, PrWatcher, Repo, Runtime, Schedules, Watches}
  alias Ontic.Fleet.Remote, as: Fleet
  alias Ontic.Holds.Hold
  alias Ontic.Projects.{Project, Shared}
  alias Ontic.Sessions.{Compactions, Session}
  alias Ontic.Workers.{Commitment, Proposal, Server}
  alias OnticWeb.{DomainFocus, ThreadGuard, ThreadLive, WorkerCards}
  alias OnticWeb.Peer.{ReadController, Scope}
  alias OnticWeb.ThreadLive.{Remote, RemotePreview, Thread}

  @names ~w(ledger context)

  @proposal [:id, :ticket, :title, :outcome]
  @hold [:id, :ref, :kind, :session_id, :target, :tool, :class, :status, :inserted_at]
  @payload ~w(topic question options recommendation runs name cron cadence prompt sender target
              owner_target sender_domain target_domain crosses_project text command cwd
              description from to field table kind soft_limit input)
  @commitment [
    :id,
    :kind,
    :ticket,
    :instruction,
    :summary,
    :next_action,
    :status,
    :failure,
    :undoable?,
    :dispatched_at,
    :due_at,
    :updated_at
  ]
  @watch [
    :id,
    :kind,
    :status,
    :held,
    :label,
    :stop_condition,
    :next_run_at,
    :interval_seconds,
    :max_interval_seconds,
    :backoff,
    :runs_count,
    :max_runs,
    :quiet_streak,
    :budget_until,
    :budget_count
  ]
  @pr_watch [
    :id,
    :repo_slug,
    :pr_number,
    :domain,
    :target_kind,
    :target_ref,
    :status,
    :head_sha,
    :checks_state,
    :review_state,
    :mergeable,
    :wake_on,
    :events,
    :last_event_summary,
    :details,
    :last_checked_at,
    :last_succeeded_at,
    :state_changed_at,
    :merge_reconcile_pending,
    :next_check_at,
    :expires_at,
    :error,
    :inserted_at,
    :updated_at
  ]
  @schedule [:id, :name, :cron, :enabled, :next_run_at]
  @run [:id, :schedule_id, :status, :error, :started_at]
  @counts [
    :active_watches,
    :paused_watches,
    :held_watches,
    :pr_watches,
    :errored_pr_watches,
    :routines,
    :failed_routines,
    :total
  ]
  @fact [:id, :ref, :review, :agent_changed, :subject, :predicate, :object, :value_text]
  @carried [:id, :ref, :summary, :status, :due_at, :next_action]
  @carried_pr [:id, :repo_slug, :pr_number, :title, :checks_state, :review_state, :mergeable]
  @carried_watch [:id, :label, :status, :cron, :next_run_at, :last_finding]
  @worker [:ticket_ref, :title, :status, :harness, :pr_number]
  @checkpoint [:summary, :open_loops, :watch_findings, :inserted_at]

  # Every word of these lists that a component tells apart. Another one reads as nil.
  @words ~w(ticket promise open blocked failed queued dispatched held pending_undo done cancelled
            active paused errored pending success failure approved changes_requested
            review_required mergeable conflicting unknown unreviewed confirmed corrected
            starting running waiting idle quota crashed hung error login_expired
            claude codex antigravity grok)a

  @doc "The tabs a linked page may read."
  @spec names() :: [String.t()]
  def names, do: @names

  ## The machine that runs the thread

  @typedoc """
  What a machine may see: its domains, or `{:opened, domain}` for a thread of a project that the
  owner opened to a link for `domain` with all of it (ontic.access.req.shared_project).
  """
  @type seen :: DomainFocus.focus() | {:opened, :work | :personal}

  @doc "What the machine that asks with `conn` may see of the thread it names."
  @spec seen_by(Plug.Conn.t()) :: seen()
  def seen_by(conn) do
    case Scope.reach(conn) do
      {:opened, _only} = reach -> reach
      _own -> ReadController.key_focus(conn.assigns.peer_domains)
    end
  end

  @doc "What tab `name` of `thread` holds for a machine that may see `focus`. An opened thread has its Ledger alone."
  @spec json(Thread.t(), String.t(), seen()) :: map()
  def json(%Thread{} = thread, "ledger", {:opened, only}) do
    {guard, _workers, ledger} = opened(thread, only)

    %{
      "guard" => guard && guard_json(guard, :all),
      "ledger" => ledger && ledger_json(ledger, :all)
    }
  end

  def json(%Thread{} = thread, "ledger", focus) do
    {guard, _workers, ledger} = thread |> own_project(focus) |> ThreadGuard.load_all(focus)

    %{
      "guard" => guard && guard_json(guard, focus),
      "ledger" => ledger && ledger_json(ledger, focus)
    }
  end

  def json(%Thread{} = thread, "context", focus) do
    thread = own_project(thread, focus)
    session = Remote.session(thread, Runtime.lookup(thread.key))
    {snapshot, autonomy} = ThreadLive.load_context_snapshot_data(thread, session)
    counts = ThreadGuard.guard_counts(thread)

    %{
      "compactions" => compactions_json(thread, session, focus),
      "guard" => Map.take(counts, [:next_run_at | @counts]),
      "autonomy" => autonomy,
      "checkpoint" => checkpoint_json(snapshot.checkpoint, focus),
      "facts" => facts_json(snapshot.facts.all, focus),
      "facts_kept" => if(focus == :all, do: snapshot.facts.kept_count),
      "commitments" => rows_json(snapshot.commitments, @carried, focus),
      "pr_watches" => snapshot.pr_watches |> own_watches(focus) |> rows_json(@carried_pr, focus),
      "watches" => rows_json(snapshot.watches, @carried_watch, focus),
      "workers" => rows_json(snapshot.workers, @worker, focus)
    }
  end

  # Whoever opens the tab first has this machine read the transcript for the older ones.
  defp compactions_json(_thread, nil, _focus), do: nil

  defp compactions_json(thread, %Session{} = session, focus) do
    only = if focus in [:work, :personal], do: focus

    {state, session} =
      if Compactions.unread?(session) do
        state = Compactions.look(session.id, fn -> Thread.read_compactions(session) end)
        {state, Thread.session(session.id) || session}
      else
        {:read, session}
      end

    thread |> Remote.compactions(session, only) |> Compactions.json(session.harness, state)
  end

  @doc """
  What the header of `thread` says on its own page: how many workers and flows it started that
  run, how many rows of its Ledger wait and how many failed, what guards it, and how free its
  agent is. Only of what a machine that may see `focus` reads. Its helpers come with `live`.
  """
  @spec counts(Thread.t(), seen()) :: map()
  def counts(%Thread{} = thread, {:opened, only} = reach) do
    {guard, workers, ledger} = opened(thread, only)
    workers = for %{worker: one} = view <- workers, ThreadGuard.active_worker?(view), do: one
    {waiting, failed} = if ledger, do: ledger_counts(ledger, :all), else: {0, 0}

    %{
      "active" => length(Scope.known(:worker, workers, reach)) + active_flows(thread, reach),
      "waiting" => waiting,
      "failed" => failed + if(guard, do: failed_guards(guard, :all), else: 0),
      "guard" => guard && line_json(guard, :all),
      "preview" => RemotePreview.json(thread, reach)
    }
  end

  def counts(%Thread{} = thread, focus) do
    only = if focus in [:work, :personal], do: focus
    seen = own_project(thread, focus)
    {guard, workers, ledger} = ThreadGuard.load_all(seen, focus)

    working =
      Enum.count(
        workers,
        &(ThreadGuard.active_worker?(&1) and
            (only == nil or WorkerCards.worker_domain(&1) == only))
      )

    {waiting, failed} = if ledger, do: ledger_counts(ledger, focus), else: {0, 0}

    %{
      "active" => working + active_flows(thread, only),
      "waiting" => waiting,
      "failed" => failed + if(guard, do: failed_guards(guard, focus), else: 0),
      "guard" => guard && line_json(guard, focus),
      "autonomy" => ThreadLive.autonomy(seen),
      "preview" => RemotePreview.json(thread, only)
    }
  end

  defp active_flows(thread, reach) do
    active = Ontic.Flows.Run.active_statuses()

    thread
    |> ThreadGuard.thread_flows(session_id: Runtime.lookup(thread.key))
    |> Enum.count(&(&1.status in active and Scope.flow?(reach, &1)))
  end

  # The guards and the Ledger of a thread in an opened project, without a row that is of a closed
  # one too, and with counts of what is left. Its workers come as they are.
  defp opened(thread, only) do
    {guard, workers, ledger} = ThreadGuard.load_all(thread, :all)
    shared = Shared.with_link(only)

    {guard && opened_guard(guard, thread, shared, only), workers,
     ledger && opened_ledger(ledger, thread, shared, only)}
  end

  defp opened_guard(guard, thread, shared, only) do
    watches = Enum.filter(guard.watches, &of_opened?(&1, shared))

    pr_ids = for watch <- guard.pr_watches_list, do: watch.id
    pr_watches = Repo.all(from w in PrWatcher.Watch, where: w.id in ^pr_ids)
    open = pr_watches |> Scope.opened_watches(only) |> MapSet.new(& &1.id)
    pr_watches = Enum.filter(guard.pr_watches_list, &(&1.id in open))

    # An agent's own chat lists the routines of its threads too, which can be of any project.
    routines =
      for %{schedule: schedule} = entry <- guard.routines_list,
          of_opened?(schedule, shared),
          schedule.project_id != nil or schedule.thread_id in [nil, Thread.thread_id(thread)],
          do: entry

    active = Enum.filter(watches, &(&1.status == :active))

    on =
      for %{schedule: schedule} <- routines, Schedules.Schedule.waiting?(schedule), do: schedule

    fires = for %{next_run_at: %DateTime{} = at} <- active ++ on, do: at

    counts = %{
      active_watches: Enum.count(active, &(&1.held == nil)),
      held_watches: Enum.count(active, &(&1.held != nil)),
      paused_watches: Enum.count(watches, &(&1.status == :paused)),
      pr_watches: Enum.count(pr_watches, &(&1.status == :active)),
      routines: length(on)
    }

    if watches != [] or pr_watches != [] or routines != [] do
      guard
      |> Map.merge(counts)
      |> Map.merge(%{
        watches: watches,
        pr_watches_list: pr_watches,
        routines_list: routines,
        errored_pr_watches: failed_watches(pr_watches),
        failed_routines:
          Enum.count(routines, &(&1.schedule.enabled and match?(%{status: :failed}, &1.run))),
        total: counts |> Map.values() |> Enum.sum(),
        next_run_at: Enum.min(fires, DateTime, fn -> nil end)
      })
    end
  end

  defp opened_ledger(ledger, thread, shared, only) do
    promises = for %{kind: :promise} = row <- ledger.commitments, do: row
    threads = for %{thread_id: "" <> _ = id} <- promises, do: id
    threads = Shared.open(shared, :thread, threads)
    own = Thread.thread_id(thread)

    commitments =
      Enum.filter(ledger.commitments, fn
        # Workers of many projects run on one agent, so there it can be of any of them.
        %{kind: :promise, thread_id: nil, project_id: nil} -> thread.kind == :chat and own == nil
        %{kind: :promise} = row -> row.thread_id in [nil | Enum.to_list(threads)]
        _ticket -> true
      end)

    %{
      ledger
      | holds:
          for(
            hold <- Scope.opened_holds(ledger.holds, only),
            do: %{hold | payload: Map.delete(hold.payload || %{}, "cwd")}
          ),
        commitments: Enum.filter(commitments, &of_opened?(&1, shared)),
        decisions: opened_facts(ledger.decisions, only)
    }
  end

  # What names no project is of the thread itself.
  defp of_opened?(%{project_id: nil}, _shared), do: true
  defp of_opened?(%{project_id: id}, shared), do: is_map_key(shared.projects, id)

  defp opened_facts([], _only), do: []

  defp opened_facts(facts, only) do
    ids = Enum.map(facts, & &1.id)

    known =
      from(f in Ontology.Fact,
        as: :fact,
        join: s in assoc(f, :subject),
        as: :subject,
        left_join: o in assoc(f, :object_node),
        as: :object,
        where: f.id in ^ids,
        select: f.id
      )
      |> Ontology.of_domain({:opened, only})
      |> Repo.all()

    Enum.filter(facts, &(&1.id in known))
  end

  defp failed_watches(watches),
    do: Enum.count(watches, &(&1.status in [:paused, :errored] or &1.error not in [nil, ""]))

  defp line_json(guard, focus) do
    watches = rows_json(guard.watches, [:status, :held, :next_run_at], focus)

    routines =
      for %{schedule: schedule} <- guard.routines_list,
          Schedules.Schedule.waiting?(schedule) and seen?(schedule.domain, focus),
          do: schedule

    active = Enum.filter(watches, &(&1.status == :active))
    fires = for %{next_run_at: %DateTime{} = at} <- active ++ routines, do: at

    %{
      "active_watches" => length(active),
      "paused_watches" => length(watches) - length(active),
      "routines" => length(routines),
      "next_run_at" => Enum.min(fires, DateTime, fn -> nil end)
    }
  end

  defp ledger_counts(ledger, focus) do
    commitments = rows_json(ledger.commitments, @commitment, focus)
    holds = seen_holds(ledger.holds, focus)

    {length(ledger.proposals) + length(holds) + length(ledger.decisions),
     Enum.count(commitments, &ThreadGuard.commitment_failed?/1)}
  end

  defp failed_guards(guard, :all), do: guard.failed_routines + guard.errored_pr_watches

  defp failed_guards(guard, focus) do
    failed_watches(own_watches(guard.pr_watches_list, focus)) +
      Enum.count(guard.routines_list, fn %{schedule: schedule, run: run} ->
        seen?(schedule.domain, focus) and run != nil and run.status == :failed
      end)
  end

  # A project of a domain the other machine may not see does not exist for it.
  defp own_project(%{project: %{domain: domain}} = thread, focus) do
    if DomainFocus.matches?(domain, focus), do: thread, else: %{thread | project: nil}
  end

  defp own_project(thread, _focus), do: thread

  defp guard_json(guard, focus) do
    guard
    |> Map.take([:next_run_at | @counts])
    |> Map.merge(%{
      watches: rows_json(guard.watches, @watch, focus),
      pr_watches_list: guard.pr_watches_list |> own_watches(focus) |> rows_json(@pr_watch, focus),
      routines_list:
        for %{schedule: schedule, run: run} <- guard.routines_list,
            seen?(schedule.domain, focus) do
          %{schedule: Map.take(schedule, @schedule), run: run && Map.take(run, @run)}
        end
    })
  end

  defp ledger_json(ledger, focus) do
    holds = seen_holds(ledger.holds, focus)
    sessions = MapSet.new(holds, & &1.session_id)

    %{
      proposals: for(row <- ledger.proposals, do: Map.take(row, @proposal)),
      holds:
        for hold <- holds do
          hold |> Map.take(@hold) |> Map.put(:payload, Map.take(hold.payload || %{}, @payload))
        end,
      hold_workers:
        for {id, worker} <- ledger.hold_workers, id in sessions, into: %{} do
          {id, %{ref: worker.ref, title: worker.title, mark: mark_json(worker.mark)}}
        end,
      commitments: rows_json(ledger.commitments, @commitment, focus),
      decisions:
        for %{subject: %{id: id, name: name}} = fact <- ledger.decisions do
          %{subject: %{id: id, name: name}, value_text: fact.value_text}
        end
    }
  end

  defp mark_json(%{shape: shape, hue: hue}), do: %{shape: shape, hue: hue}
  defp mark_json(_none), do: nil

  # A held call has no domain of its own: it is its project's, else its session's. A
  # message between two domains shows only to a machine that may see both.
  defp seen_holds(holds, :all), do: holds

  defp seen_holds(holds, focus) do
    ids = for %{session_id: "" <> _ = id} <- holds, do: id
    sessions = Repo.all(from s in Session, where: s.id in ^ids, select: {s.id, s.domain})
    sessions = Map.new(sessions)
    projects = project_domains(holds)

    for hold <- holds,
        payload = hold.payload || %{},
        seen?(projects[hold.project_id] || sessions[hold.session_id], focus),
        Enum.all?(["sender_domain", "target_domain"], fn side ->
          payload[side] in [nil, to_string(focus)]
        end),
        do: hold
  end

  defp facts_json(facts, focus) do
    seen =
      if focus == :all, do: nil, else: facts |> Enum.map(& &1.ref) |> Thread.facts(nil, focus)

    for row <- facts, seen == nil or is_map_key(seen, row.ref), do: Map.take(row, @fact)
  end

  defp checkpoint_json(%{domain: domain} = checkpoint, focus),
    do: if(seen?(domain, focus), do: Map.take(checkpoint, @checkpoint))

  defp checkpoint_json(_none, _focus), do: nil

  @doc "Commitments (`OnticWeb.ThreadGuard`) for a machine that may see `focus`."
  @spec commitments_json([map()], DomainFocus.focus()) :: [map()]
  def commitments_json(rows, focus), do: rows_json(rows, @commitment, focus)

  @doc "The commitments that a linked machine sent."
  @spec commitments(term()) :: [map()]
  def commitments(json), do: rows(json, @commitment)

  defp rows_json(rows, fields, :all), do: Enum.map(rows, &Map.take(&1, fields))

  # A row is its project's before it is its login's.
  defp rows_json(rows, fields, focus) do
    projects = project_domains(rows)

    for row <- rows,
        seen?(
          projects[Map.get(row, :project_id)] || Map.get(row, :domain) || record_domain(row),
          focus
        ),
        do: Map.take(row, fields)
  end

  # A pull request of one domain's repository can wake a thread of the other.
  defp own_watches(rows, :all), do: rows

  defp own_watches(rows, focus) do
    ids = Enum.map(rows, & &1.id)

    seen =
      for watch <- Repo.all(from w in PrWatcher.Watch, where: w.id in ^ids),
          Scope.watch_domain(watch) == focus,
          into: MapSet.new(),
          do: watch.id

    Enum.filter(rows, &(&1.id in seen))
  end

  defp record_domain(%{record: %{domain: domain}}), do: domain
  defp record_domain(_row), do: nil

  defp project_domains(rows) do
    ids = for %{project_id: "" <> _ = id} <- rows, uniq: true, do: id
    Map.new(Repo.all(from p in Project, where: p.id in ^ids, select: {p.id, p.domain}))
  end

  defp seen?(_domain, :all), do: true
  defp seen?(domain, focus), do: domain == focus

  @doc """
  Runs button `act` of a tab on row `id`, which that tab lists for a machine that
  may see `domains`. Answers what the owner reads, or nothing when the row itself shows it.
  """
  @spec act(Thread.t(), String.t() | nil, String.t() | nil, :all | [atom()]) ::
          {:ok, map()} | {:error, String.t()}
  def act(%Thread{} = thread, act, id, domains) do
    focus = focus(thread, domains)

    with {:ok, tab, list} <- place(act),
         true <- (tab == "ledger" or not match?({:opened, _only}, focus)) || :unknown,
         json = json(thread, tab, focus),
         true <- id != nil and id in ids(json, list) do
      case run(act, id, thread) do
        {:ok, said} -> {:ok, %{"said" => said}}
        {:error, words} when is_binary(words) -> {:error, words}
        _failed -> {:error, "That did not work. Look again."}
      end
    else
      :unknown -> {:error, "This machine does not know that action."}
      false -> {:error, "That is no longer open."}
    end
  end

  # A thread of the other domain comes this far only when its project is open to the link.
  defp focus(_thread, :all), do: :all

  defp focus(thread, domains) do
    focus = ReadController.key_focus(domains)

    if focus in [:work, :personal] and Scope.thread_domain(thread) != focus,
      do: {:opened, focus},
      else: focus
  end

  defp place(act) when act in ~w(accept dismiss), do: {:ok, "ledger", :proposals}
  defp place(act) when act in ~w(undo retry done), do: {:ok, "ledger", :commitments}
  defp place(act) when act in ~w(keep stop), do: {:ok, "ledger", :watches}
  defp place("run"), do: {:ok, "ledger", :routines}
  defp place(act) when act in ~w(confirm retract), do: {:ok, "context", :facts}
  defp place(_act), do: :unknown

  defp ids(%{"facts" => facts}, :facts), do: Enum.map(facts, & &1.id)
  defp ids(%{"guard" => %{watches: watches}}, :watches), do: Enum.map(watches, & &1.id)

  defp ids(%{"guard" => %{routines_list: routines}}, :routines),
    do: Enum.map(routines, & &1.schedule.id)

  defp ids(%{"ledger" => %{} = ledger}, list) when list in [:proposals, :commitments],
    do: Enum.map(ledger[list], & &1.id)

  defp ids(_json, _list), do: []

  defp run(act, id, thread) when act in ~w(accept dismiss) do
    choice = if act == "accept", do: :accept, else: :dismiss

    with {:ok, project} <- led(thread),
         {:ok, result} <- Proposal.decide(project, id, choice) do
      if result != :dismissed, do: Server.reconcile(project.id)
      {:ok, nil}
    end
  end

  defp run("undo", id, thread) do
    with {:ok, project} <- led(thread),
         {:ok, row} <- Commitment.undo(project, id) do
      Commitment.broadcast(row.project_id)
      {:ok, Commitment.receipt(row)}
    else
      _changed -> {:error, "The instruction changed. Check the ticket before trying again."}
    end
  end

  defp run("retry", id, _thread),
    do: with({:ok, _row} <- ThreadGuard.retry_commitment(id), do: {:ok, "Retrying commitment."})

  defp run("done", id, _thread),
    do: with({:ok, _row} <- ThreadGuard.resolve_commitment(id, :done), do: {:ok, "Marked done."})

  defp run("keep", id, _thread),
    do: with({:ok, _watch} <- Ontic.Jobs.WatchReaper.keep(id), do: {:ok, nil})

  defp run("stop", id, _thread),
    do: with({:ok, _watch} <- Watches.cancel_by_owner(id), do: {:ok, nil})

  defp run("run", id, _thread) do
    with %{deleted_at: nil} = schedule <- Schedules.get(id),
         {:ok, _job} <- Schedules.run_now(schedule),
         do: {:ok, "Routine started."}
  end

  defp run("confirm", id, _thread),
    do: with({:ok, _fact} <- Ontology.confirm(:owner, id), do: {:ok, "Fact confirmed."})

  defp run("retract", id, _thread),
    do: with({:ok, _fact} <- Ontology.retract(:owner, id), do: {:ok, "Fact retracted."})

  # Only the thread of the project's lead takes instructions for its tickets.
  defp led(%{project: %{lead_agent_id: lead} = project, agent: %{id: lead}}), do: {:ok, project}
  defp led(_thread), do: {:error, "Only the project's PM takes that."}

  ## The machine the owner looks from

  @doc "The Ledger that `instance` sent, as `{ledger, guard}`, each nil when it is empty."
  @spec ledger(map(), String.t()) :: {map() | nil, map() | nil}
  def ledger(json, instance), do: {open(json["ledger"], instance), guard(json["guard"])}

  defp open(%{} = json, instance) do
    %{
      proposals: rows(json["proposals"], @proposal),
      holds: structs(json["holds"], Hold),
      hold_workers:
        for {id, %{"ref" => "" <> _ = ref} = worker} <- map(json["hold_workers"]), into: %{} do
          {id,
           %{
             ref: ref,
             title: text(worker["title"]) || ref,
             mark: Fleet.mark_of(worker["mark"]) || :unknown,
             path: Fleet.thread_path(instance, ref)
           }}
        end,
      commitments: rows(json["commitments"], @commitment),
      decisions:
        for %{"subject" => %{"id" => "" <> _ = id, "name" => "" <> _ = name}} = fact <-
              list(json["decisions"]) do
          %{subject: %{id: id, name: name}, value_text: text(fact["value_text"])}
        end
    }
  end

  defp open(_none, _instance), do: nil

  defp guard(%{} = json) do
    json
    |> counts()
    |> Map.merge(%{
      watches: structs(json["watches"], Watches.Watch),
      pr_watches_list: structs(json["pr_watches_list"], PrWatcher.Watch),
      routines_list:
        for %{"schedule" => %{} = schedule} = entry <- list(json["routines_list"]),
            [schedule] <- [structs([schedule], Schedules.Schedule)] do
          %{schedule: schedule, run: [entry["run"]] |> structs(Schedules.Run) |> List.first()}
        end
    })
  end

  defp guard(_none), do: nil

  defp counts(json) do
    @counts
    |> Map.new(&{&1, if(is_integer(json[to_string(&1)]), do: json[to_string(&1)], else: 0)})
    |> Map.put(:next_run_at, time(json["next_run_at"]))
  end

  @doc """
  What guards a thread there, how free its agent is and how its branch's preview stands, each nil
  from an older Ontic.
  """
  @spec header(map()) :: %{guard: map() | nil, autonomy: map() | nil, preview: atom()}
  def header(json) do
    %{
      guard: with(%{} = guard <- json["guard"], do: counts(guard), else: (_none -> nil)),
      autonomy: with(%{} = autonomy <- json["autonomy"], do: autonomy, else: (_none -> nil)),
      preview: RemotePreview.state(json["preview"])
    }
  end

  @doc "The Context a linked machine sent, as `{snapshot, autonomy, guard}`."
  @spec context(map()) :: {map(), map(), map()}
  def context(json) do
    facts = rows(json["facts"], @fact)
    kept = json["facts_kept"]

    snapshot = %{
      compactions: Compactions.decode(json["compactions"]),
      checkpoint: checkpoint(json["checkpoint"]),
      facts: %{all: facts, kept_count: if(is_integer(kept), do: kept, else: length(facts))},
      commitments: rows(json["commitments"], @carried),
      pr_watches: rows(json["pr_watches"], @carried_pr),
      watches: rows(json["watches"], @carried_watch),
      workers: for(%{} = row <- list(json["workers"]), do: row(row, @worker))
    }

    {snapshot, map(json["autonomy"]), json["guard"] |> map() |> counts()}
  end

  defp checkpoint(%{} = json) do
    lines = fn key -> Enum.filter(list(json[key]), &is_binary/1) end

    case time(json["inserted_at"]) do
      nil ->
        nil

      at ->
        %{
          summary: text(json["summary"]),
          open_loops: lines.("open_loops"),
          watch_findings: lines.("watch_findings"),
          inserted_at: at
        }
    end
  end

  defp checkpoint(_none), do: nil

  defp rows(json, fields),
    do: for(%{"id" => "" <> _} = row <- list(json), do: row(row, fields))

  @atoms [:kind, :status, :review, :checks_state, :review_state, :mergeable, :harness]
  @times [:dispatched_at, :due_at, :updated_at, :next_run_at]

  defp row(json, fields) do
    for field <- fields, into: %{} do
      value = json[to_string(field)]

      {field,
       cond do
         field in @atoms -> Enum.find(@words, &(to_string(&1) == value))
         field in @times -> time(value)
         is_map(value) or is_list(value) -> nil
         true -> value
       end}
    end
  end

  # The components read these as the records they are here.
  defp structs(json, schema) do
    Enum.flat_map(list(json), fn
      %{"id" => "" <> _} = row ->
        try do
          [Ecto.embedded_load(schema, row, :json)]
        rescue
          _unreadable in [ArgumentError, Ecto.CastError] -> []
        end

      _none ->
        []
    end)
  end

  defp list(value), do: if(is_list(value), do: value, else: [])
  defp map(value), do: if(is_map(value), do: value, else: %{})
  defp text(value), do: if(is_binary(value), do: value)

  defp time("" <> _ = value) do
    case DateTime.from_iso8601(value) do
      {:ok, at, _offset} -> at
      _error -> nil
    end
  end

  defp time(_none), do: nil
end
