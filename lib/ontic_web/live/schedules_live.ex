defmodule OnticWeb.SchedulesLive do
  @moduledoc """
  /schedules (ontic.web.shell.req.schedules_page): everything that runs on
  a clock, under the domain focus. Routines are the owner's own prompts on a
  cadence (`Ontic.Schedules`) and the commands Ontic runs with no agent
  (`Ontic.CommandRoutines`), what fails first; agent watches and PR watches
  are what their agents asked Ontic to check back on; Maintenance is Ontic's
  own nightly work, read only.

  The first paint runs no query: the connected mount reads the page
  through `start_async/3` and streams routines, agent watches, and bounded
  PR watches (`LIMIT 15`, `include_details: false`, linking to `/prs`).
  PubSub bursts coalesce across 150 ms, and a new log line of a command that
  runs draws its row alone. New schedule and Edit open one drawer over the
  page, whose preview recomputes the next three runs on every keystroke: a
  prompt's here, a command's in `OnticWeb.CommandSheet`, which a new routine
  switches between. Delete lives in the drawer and leaves a toast with Undo.
  A prompt's run history opens a drawer, a command's its own page.
  """
  use OnticWeb, :live_view

  import Ecto.Query, only: [from: 2]

  import OnticWeb.ShellComponents, only: [page: 1, page_head: 1]
  import OnticWeb.Components.ScheduleComponents

  alias Ontic.{Agents, CommandRoutines, Domains, PrWatcher, Repo, Schedules, Watches, Workers}
  alias Ontic.Agents.Icon
  alias Ontic.CommandRoutines.{Log, Routine, Run}
  alias Ontic.PrWatcher.Watch, as: PrWatch
  alias Ontic.Schedules.Schedule
  alias Ontic.Threads.Thread
  alias Ontic.Workers.Worker
  alias OnticWeb.{CadenceForm, CommandSheet, DomainFocus}
  alias OnticWeb.Components.CommandComponents
  alias Phoenix.LiveView.AsyncResult

  @watch_page_size 25
  @pr_page_size 15
  @coalesce_ms 150
  @strip_runs 14

  @starters [
    %{
      key: "morning",
      name: "Weekday morning brief",
      cron: "30 8 * * 1-5",
      prompt: "Brief me on what changed overnight and what needs me today."
    },
    %{
      key: "digest",
      name: "Weekly project digest",
      cron: "0 16 * * 5",
      prompt: "Write a digest of this week: what landed, what slipped and what comes next."
    },
    %{
      key: "sweep",
      name: "Daily Sentry and PR sweep",
      cron: "0 9 * * *",
      prompt:
        "Check Sentry for new errors and my open PRs for failing checks or reviews. Tell me only what needs me."
    }
  ]

  @impl Phoenix.LiveView
  def mount(_params, _session, socket) do
    socket =
      socket
      |> assign(
        sheet: nil,
        command_sheet: nil,
        history: nil,
        toast: nil,
        ctx: nil,
        watch_page: 1,
        pr_page: 1,
        filters: %{"state" => "", "agent" => ""},
        page: AsyncResult.loading()
      )
      |> put_private(:schedules_ctx_data, %{routines: [], watches: [], prs: [], maintenance: []})
      |> put_private(:schedules_refresh_timer, nil)
      |> put_private(:schedules_skip_broadcast, nil)
      |> init_schedule_streams()

    if connected?(socket) do
      for topic <- [
            Schedules.topic(),
            CommandRoutines.topic(),
            Watches.topic(),
            PrWatcher.topic()
          ],
          do: Phoenix.PubSub.subscribe(Ontic.PubSub, topic)

      {:ok, load(socket)}
    else
      {:ok, socket}
    end
  end

  defp init_schedule_streams(%{private: %{lifecycle: _}} = socket) do
    socket
    |> stream_configure(:routines, dom_id: &routine_dom_id/1)
    |> stream_configure(:watches, dom_id: &("watch-" <> &1.watch.id))
    |> stream_configure(:prs, dom_id: &("pr-watch-" <> &1.watch.id))
    |> stream(:routines, [])
    |> stream(:watches, [])
    |> stream(:prs, [])
  end

  defp init_schedule_streams(socket), do: socket

  defp routine_dom_id(%{schedule: schedule}), do: "routine-" <> schedule.id
  defp routine_dom_id(%{command: command}), do: "command-" <> command.id

  defp load(socket) do
    focus = socket.assigns.domain_focus
    watch_page = Map.get(socket.assigns, :watch_page, 1)
    pr_page = Map.get(socket.assigns, :pr_page, 1)
    filters = Map.get(socket.assigns, :filters, %{"state" => "", "agent" => ""})

    start_async(socket, :load_schedules, fn ->
      read(focus, watch_page, filters, pr_page)
    end)
  end

  ## Reading the page

  @doc false
  def read(focus, watch_page \\ 1, filters \\ %{}, pr_page \\ 1) do
    state_filter = Map.get(filters, "state", "")
    agent_filter = Map.get(filters, "agent", "")

    {{watches, total, page, pages}, {chat_agents, agents}, {schedules, last},
     {commands, latest, recent}, {prs, pr_total, pr_page_num, pr_pages}, maintenance} =
      Repo.read_many([
        fn -> watches(focus, watch_page, state_filter, agent_filter) end,
        fn ->
          chat_agents = Schedules.agents()
          {chat_agents, agent_views(chat_agents)}
        end,
        fn ->
          schedules = Schedules.list()
          {schedules, Schedules.latest_runs(Enum.map(schedules, & &1.id))}
        end,
        fn ->
          commands = CommandRoutines.list()
          ids = Enum.map(commands, & &1.id)

          {commands, CommandRoutines.latest_runs(ids),
           CommandRoutines.recent_runs(ids, @strip_runs)}
        end,
        fn -> prs(focus, pr_page, state_filter, agent_filter) end,
        &Schedules.maintenance/0
      ])

    by_id = Map.new(agents, &{&1.id, &1})

    # A routine of an agent with no project, such as the chief of staff,
    # shows under every focus, as that agent does.
    prompts =
      Enum.map(schedules, fn s ->
        %{
          schedule: s,
          agent: by_id[s.agent_id] || %{name: "Unknown agent", mark: :unknown},
          last: last[s.id],
          domain: if(s.project_id, do: s.domain)
        }
      end)

    commands = Enum.map(commands, &command_view(&1, latest[&1.id], recent[&1.id] || [], agents))

    routines =
      (prompts ++ commands)
      |> Enum.filter(&DomainFocus.matches?(&1.domain, focus))
      |> filter_routines(state_filter, agent_filter)
      |> Enum.sort_by(
        &{not failing?(&1), DateTime.to_unix(routine(&1).inserted_at, :microsecond)}
      )

    %{
      routines: routines,
      routines_count: length(routines),
      agents: agents,
      default_agent: chat_agents |> Schedules.default_agent() |> then(&(&1 && &1.id)),
      watches: watches,
      watch_total: total,
      watch_page: page,
      watch_pages: pages,
      prs: prs,
      pr_total: pr_total,
      pr_page: pr_page_num,
      pr_pages: pr_pages,
      maintenance: maintenance
    }
  end

  # What `command_row/1` draws. The log of an open run is read once here. After that
  # its lines come with `{:command_log, run_id, line}`.
  defp command_view(%Routine{} = r, run, runs, agents) do
    %{
      command: r,
      run: run,
      runs: runs,
      line: if(run && Run.open?(run), do: Log.last_line(run)),
      tells: r.agent_id && name_of(agents, id: r.agent_id),
      paused_by: if(r.paused_by not in [nil, "owner"], do: name_of(agents, slug: r.paused_by)),
      domain: if(r.project_id || !r.agent_id, do: r.domain)
    }
  end

  defp name_of(agents, [{key, value}]) do
    case Enum.find(agents, &(&1[key] == value)) do
      %{name: name} -> name
      nil -> "Unknown agent"
    end
  end

  defp routine(%{schedule: schedule}), do: schedule
  defp routine(%{command: command}), do: command

  defp failing?(%{schedule: _schedule, last: last}), do: last != nil and last.status == :failed
  defp failing?(%{command: command}), do: command.failing_since != nil

  # The chat agents with their marks, definitions and domains, in three
  # statements whatever their number.
  defp agent_views(agents) do
    ids = agents |> Enum.map(& &1.project_id) |> Enum.reject(&is_nil/1) |> Enum.uniq()

    {versions, projects, profiles} =
      Repo.read_many([
        fn -> Agents.current_versions(agents) end,
        fn ->
          if ids == [] do
            %{}
          else
            Repo.all(
              from p in Ontic.Projects.Project, where: p.id in ^ids, select: {p.id, p.domain}
            )
            |> Map.new()
          end
        end,
        fn -> Domains.snapshot(nil) end
      ])

    for a <- agents, version = versions[a.id] do
      profile = {version.harness, version.profile}

      %{
        id: a.id,
        slug: a.slug,
        name: a.name,
        mark: Icon.mark_for(a),
        version: Map.take(version, [:harness, :model, :effort, :profile, :permission]),
        domain: projects[a.project_id],
        profile_domain: Domains.mapped_domain(profiles, profile) || :work
      }
    end
  end

  defp watches(focus, requested, state_filter, agent_filter) do
    all_rows =
      for w <- Watches.list(include_paused: true), DomainFocus.matches?(w.domain, focus), do: w

    targets = targets(Enum.map(all_rows, &{&1.target_type, &1.target_id}))

    items =
      for w <- all_rows,
          item = Map.put(targets[{w.target_type, w.target_id}], :watch, w),
          watch_matches?(item, state_filter, agent_filter),
          do: item

    total = length(items)
    pages = max(div(total + @watch_page_size - 1, @watch_page_size), 1)
    page = min(requested, pages)
    paged = Enum.slice(items, (page - 1) * @watch_page_size, @watch_page_size)
    {paged, total, page, pages}
  end

  # Paginated lightweight PR watch projection (LIMIT 15 per page, excluding
  # heavy `details` JSONB — link to `/prs` for full board).
  defp prs(focus, requested, state_filter, agent_filter) do
    raw_rows =
      Repo.all(
        from w in PrWatch,
          where: w.status in [:active, :paused, :errored],
          order_by: [desc: w.inserted_at],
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
            wake_on: w.wake_on,
            last_checked_at: w.last_checked_at,
            next_check_at: w.next_check_at,
            updated_at: w.updated_at,
            error: w.error,
            inserted_at: w.inserted_at
          }
      )

    rows =
      for w <- raw_rows,
          DomainFocus.matches?(w.domain, focus),
          pr_state_matches?(w, state_filter),
          do: w

    if agent_filter == "" do
      total = length(rows)
      pages = max(div(total + @pr_page_size - 1, @pr_page_size), 1)
      page = min(max(requested, 1), pages)
      paged_rows = Enum.slice(rows, (page - 1) * @pr_page_size, @pr_page_size)
      targets = targets(Enum.map(paged_rows, &{&1.target_kind, &1.target_ref}))

      paged =
        for w <- paged_rows do
          Map.put(targets[{w.target_kind, w.target_ref}], :watch, w)
        end

      {paged, total, page, pages}
    else
      targets = targets(Enum.map(rows, &{&1.target_kind, &1.target_ref}))

      items =
        for w <- rows,
            item = Map.put(targets[{w.target_kind, w.target_ref}], :watch, w),
            item[:agent_id] == agent_filter,
            do: item

      total = length(items)
      pages = max(div(total + @pr_page_size - 1, @pr_page_size), 1)
      page = min(max(requested, 1), pages)
      paged = Enum.slice(items, (page - 1) * @pr_page_size, @pr_page_size)
      {paged, total, page, pages}
    end
  end

  defp filter_routines(routines, state_filter, agent_filter) do
    Enum.filter(routines, fn r ->
      agent_ok? = agent_filter == "" or routine(r).agent_id == agent_filter

      state_ok? =
        case state_filter do
          "active" -> routine(r).enabled and not failing?(r)
          "paused" -> not routine(r).enabled
          "attention" -> failing?(r)
          _ -> true
        end

      agent_ok? and state_ok?
    end)
  end

  defp watch_matches?(%{watch: w} = item, state_filter, agent_filter) do
    agent_ok? = agent_filter == "" or item[:agent_id] == agent_filter

    state_ok? =
      case state_filter do
        "active" -> w.status == :active and is_nil(w.held)
        "paused" -> w.status == :paused or not is_nil(w.held)
        "attention" -> w.status == :paused or not is_nil(w.held)
        _ -> true
      end

    agent_ok? and state_ok?
  end

  defp pr_state_matches?(w, state_filter) do
    case state_filter do
      "active" ->
        w.status == :active and is_nil(w.error)

      "paused" ->
        w.status == :paused

      "attention" ->
        w.status in [:paused, :errored] or (is_binary(w.error) and w.error != "") or
          w.checks_state == :failure

      _ ->
        true
    end
  end

  # Each watch target's name, mark, title and the page that opens it, in
  # three statements whatever the number of watches.
  defp targets(keys) do
    ids = fn kind -> for {^kind, id} <- keys, uniq: true, do: id end
    threads = by(ids.(:thread), &Repo.all(from t in Thread, where: t.id in ^&1), & &1.id)
    agents = Agents.by_ids(ids.(:agent) ++ Enum.map(Map.values(threads), & &1.agent_id))

    workers =
      by(ids.(:worker), &Repo.all(from w in Worker, where: w.ticket_ref in ^&1), & &1.ticket_ref)

    Map.new(keys, &{&1, target_view(&1, agents, threads, workers)})
  end

  defp by([], _read, _key), do: %{}
  defp by(ids, read, key), do: Map.new(read.(ids), &{key.(&1), &1})

  defp target_view({:agent, id}, agents, _threads, _workers) do
    case agents[id] do
      %{} = agent ->
        %{
          agent_id: agent.id,
          name: agent.name,
          title: agent.name,
          mark: Icon.mark_for(agent),
          path: "/chat/" <> agent.slug
        }

      nil ->
        %{agent_id: nil, name: "Unknown agent", title: "Unknown agent", mark: :unknown, path: nil}
    end
  end

  defp target_view({:thread, id}, agents, threads, _workers) do
    case threads[id] do
      %Thread{} = thread ->
        agent = agents[thread.agent_id]
        name = (agent && agent.name) || "Unknown agent"

        %{
          agent_id: thread.agent_id,
          name: name,
          title: Thread.display_title(thread.title) || name,
          mark: (agent && Icon.mark_for(agent)) || :unknown,
          path: "/chat/" <> thread.id
        }

      nil ->
        %{agent_id: nil, name: "Unknown agent", title: "A thread", mark: :unknown, path: nil}
    end
  end

  defp target_view({:worker, ref}, _agents, _threads, workers) do
    worker = workers[ref]

    %{
      agent_id: worker && worker.started_by_agent_id,
      name: Workers.subject(ref),
      title: (worker && worker.title) || Workers.subject(ref),
      mark: if(worker, do: Icon.mark_for(worker), else: :template),
      path: "/chat/" <> ref
    }
  end

  ## Async callbacks

  @impl Phoenix.LiveView
  def handle_async(:load_schedules, {:ok, data}, socket) do
    page_meta = %{
      routines_count: data.routines_count,
      agents: data.agents,
      default_agent: data.default_agent,
      watch_total: data.watch_total,
      watch_page: data.watch_page,
      watch_pages: data.watch_pages,
      watches_count: length(data.watches),
      pr_total: data.pr_total,
      pr_page: data.pr_page,
      pr_pages: data.pr_pages,
      prs_count: length(data.prs),
      maintenance: data.maintenance
    }

    ctx_data = %{
      routines: data.routines,
      watches: data.watches,
      prs: data.prs,
      maintenance: data.maintenance
    }

    socket =
      socket
      |> put_private(:schedules_ctx_data, ctx_data)
      |> assign(page: AsyncResult.ok(page_meta))
      |> stream(:routines, data.routines, reset: true)
      |> stream(:watches, data.watches, reset: true)
      |> stream(:prs, data.prs, reset: true)

    {:noreply, socket}
  end

  def handle_async(:load_schedules, {:exit, reason}, socket) do
    {:noreply, assign(socket, page: AsyncResult.failed(socket.assigns.page, reason))}
  end

  ## Events

  @impl Phoenix.LiveView
  def handle_event("new", _params, socket),
    do: {:noreply, open_sheet(socket, nil, draft(nil, socket))}

  def handle_event("ctx_open", %{"row" => row} = params, socket) do
    ctx_data =
      socket.private[:schedules_ctx_data] ||
        %{routines: [], watches: [], prs: [], maintenance: []}

    {:noreply, assign(socket, :ctx, schedule_context(row, params, ctx_data))}
  end

  def handle_event("ctx_close", _params, socket), do: {:noreply, assign(socket, :ctx, nil)}

  def handle_event("starter", %{"key" => key}, socket) do
    case Enum.find(@starters, &(&1.key == key)) do
      nil -> {:noreply, socket}
      starter -> {:noreply, open_sheet(socket, nil, draft(starter, socket))}
    end
  end

  def handle_event("edit", %{"id" => id}, socket) do
    case Schedules.get(id) do
      %Schedule{deleted_at: nil} = s -> {:noreply, open_sheet(socket, s.id, draft(s, socket))}
      _gone -> {:noreply, socket}
    end
  end

  def handle_event("validate", %{"schedule" => params}, socket),
    do: {:noreply, redraft(socket, params, :validate)}

  # Switching keeps the name and the time. A routine that exists keeps its kind.
  def handle_event("pick_kind", %{"kind" => "command"}, %{assigns: %{sheet: %{id: nil}}} = socket) do
    kept = Map.take(socket.assigns.sheet.params, ["name" | CadenceForm.keys()])
    {:noreply, open_command(socket, nil, kept, "schedule-sheet")}
  end

  def handle_event("pick_kind", _params, socket), do: {:noreply, socket}

  def handle_event("pick_agent", %{"agent_id" => id}, socket),
    do: {:noreply, redraft(socket, %{"agent_id" => id}, :keep)}

  def handle_event("pick_cadence", %{"preset" => preset}, socket),
    do: {:noreply, redraft(socket, %{"preset" => preset}, :keep)}

  def handle_event("pick_delivery", %{"delivery" => delivery}, socket),
    do: {:noreply, redraft(socket, %{"delivery" => delivery}, :keep)}

  def handle_event("save", %{"schedule" => params}, socket),
    do: {:noreply, socket |> redraft(params, :validate) |> save([])}

  def handle_event("save_anyway", _params, %{assigns: %{sheet: %{}}} = socket),
    do: {:noreply, save(socket, allow_secret: true)}

  def handle_event("save_anyway", _params, socket), do: {:noreply, socket}

  def handle_event("close_sheet", _params, socket), do: {:noreply, assign(socket, sheet: nil)}

  def handle_event("delete", %{"id" => id}, socket) do
    case Schedules.get(id) do
      %Schedule{deleted_at: nil} = schedule ->
        {:ok, _} = Schedules.delete(schedule)

        {:noreply,
         socket
         |> assign(sheet: nil, toast: deleted_toast("undo_delete", schedule))
         |> mark_self_mutation({:schedules, schedule.id})
         |> load()}

      _gone ->
        {:noreply, assign(socket, sheet: nil)}
    end
  end

  def handle_event("undo_delete", %{"id" => id}, socket) do
    _ = Schedules.restore(id)
    {:noreply, socket |> assign(toast: nil) |> mark_self_mutation({:schedules, id}) |> load()}
  end

  def handle_event("dismiss_toast", _params, socket), do: {:noreply, assign(socket, toast: nil)}

  def handle_event("toggle", %{"id" => id}, socket) do
    with %Schedule{deleted_at: nil} = schedule <- Schedules.get(id) do
      {:ok, _} = Schedules.set_enabled(schedule, not schedule.enabled)
    end

    {:noreply, socket |> mark_self_mutation({:schedules, id}) |> load()}
  end

  def handle_event("set_enabled", %{"id" => id, "enabled" => enabled}, socket)
      when is_boolean(enabled) do
    with %Schedule{deleted_at: nil, enabled: current} = schedule <- Schedules.get(id),
         true <- current != enabled do
      {:ok, _} = Schedules.set_enabled(schedule, enabled)
    end

    {:noreply, socket |> mark_self_mutation({:schedules, id}) |> load()}
  end

  def handle_event("run_now", %{"id" => id}, socket) do
    with %Schedule{deleted_at: nil} = schedule <- Schedules.get(id) do
      {:ok, _job} = Schedules.run_now(schedule)
    end

    {:noreply, socket}
  end

  ## Command routines

  def handle_event("edit_command", %{"id" => id}, socket),
    do: {:noreply, with_command(socket, id, &open_command(socket, &1))}

  def handle_event("run_command", %{"id" => id}, socket) do
    {:noreply,
     with_command(socket, id, fn routine ->
       assign(socket,
         toast: started_toast(CommandRoutines.run_now(routine, :owner), routine, socket)
       )
     end)}
  end

  def handle_event("stop_command", %{"run" => run_id}, socket) do
    _ = CommandRoutines.stop(run_id, :owner)
    {:noreply, socket}
  end

  def handle_event("toggle_command", %{"id" => id}, socket),
    do: {:noreply, with_command(socket, id, &enable_command(socket, &1, not &1.enabled))}

  def handle_event("enable_command", %{"id" => id, "enabled" => enabled}, socket)
      when is_boolean(enabled),
      do: {:noreply, with_command(socket, id, &enable_command(socket, &1, enabled))}

  def handle_event("delete_command", %{"id" => id}, socket) do
    {:noreply,
     with_command(socket, id, fn routine ->
       {:ok, routine} = CommandRoutines.delete(routine)
       assign(socket, toast: deleted_toast("undo_delete_command", routine))
     end)}
  end

  def handle_event("undo_delete_command", %{"id" => id}, socket) do
    _ = CommandRoutines.restore(id)
    {:noreply, assign(socket, toast: nil)}
  end

  def handle_event("history", %{"id" => id}, socket) do
    case Schedules.get(id) do
      %Schedule{} = s ->
        {:noreply, assign(socket, history: %{id: s.id, name: s.name, runs: Schedules.runs(s.id)})}

      nil ->
        {:noreply, socket}
    end
  end

  def handle_event("close_history", _params, socket), do: {:noreply, assign(socket, history: nil)}

  def handle_event("filter", params, socket) do
    filters = %{
      "state" => Map.get(params, "state", socket.assigns.filters["state"] || ""),
      "agent" => Map.get(params, "agent", socket.assigns.filters["agent"] || "")
    }

    {:noreply, socket |> assign(filters: filters, watch_page: 1, pr_page: 1) |> load()}
  end

  def handle_event("clear_filters", _params, socket) do
    {:noreply,
     socket
     |> assign(filters: %{"state" => "", "agent" => ""}, watch_page: 1, pr_page: 1)
     |> load()}
  end

  def handle_event("watch_page", %{"direction" => direction}, socket) do
    case loaded(socket) do
      %{} = page ->
        step = if direction == "next", do: 1, else: -1
        number = (page.watch_page + step) |> max(1) |> min(page.watch_pages)
        {:noreply, socket |> assign(watch_page: number) |> load()}

      nil ->
        {:noreply, socket}
    end
  end

  def handle_event("pr_page", %{"direction" => direction}, socket) do
    case loaded(socket) do
      %{} = page ->
        step = if direction == "next", do: 1, else: -1
        number = (page.pr_page + step) |> max(1) |> min(page.pr_pages)
        {:noreply, socket |> assign(pr_page: number) |> load()}

      nil ->
        {:noreply, socket}
    end
  end

  def handle_event("keep_watch", %{"id" => id}, socket) do
    _ = Ontic.Jobs.WatchReaper.keep(id)
    {:noreply, socket |> mark_self_mutation(:watches) |> load()}
  end

  def handle_event("stop_watch", %{"id" => id}, socket) do
    _ = Watches.cancel_by_owner(id)
    {:noreply, socket |> mark_self_mutation(:watches) |> load()}
  end

  def handle_event("stop_pr_watch", %{"id" => id}, socket) do
    _ = PrWatcher.stop(id)
    {:noreply, socket |> mark_self_mutation(:pr_watch) |> load()}
  end

  ## PubSub updates (150 ms leading + trailing coalesce)

  @impl Phoenix.LiveView
  def handle_info({:schedules, id}, socket) do
    socket =
      case socket.assigns.history do
        %{id: ^id} = history -> assign(socket, history: %{history | runs: Schedules.runs(id)})
        _other -> socket
      end

    if socket.private[:schedules_skip_broadcast] == {:schedules, id} do
      {:noreply, put_private(socket, :schedules_skip_broadcast, nil)}
    else
      {:noreply, coalesce_refresh(socket)}
    end
  end

  # A test of a draft nobody saved has no routine, so no row changes.
  def handle_info({:command_routine, routine_id, _run_id} = message, socket) do
    CommandSheet.hear(message)
    {:noreply, if(routine_id, do: coalesce_refresh(socket), else: socket)}
  end

  def handle_info({:command_log, run_id, line} = message, socket) do
    CommandSheet.hear(message)
    rows = socket.private.schedules_ctx_data.routines

    case Enum.find(rows, &match?(%{run: %Run{id: ^run_id}}, &1)) do
      nil -> {:noreply, socket}
      row -> {:noreply, stream_insert(socket, :routines, %{row | line: line})}
    end
  end

  def handle_info({:command_sheet, message}, socket),
    do: {:noreply, socket |> assign(command_sheet: nil) |> after_command_sheet(message)}

  def handle_info({event, _target}, socket) when event in [:watches, :pr_watch] do
    if socket.private[:schedules_skip_broadcast] == event do
      {:noreply, put_private(socket, :schedules_skip_broadcast, nil)}
    else
      {:noreply, coalesce_refresh(socket)}
    end
  end

  def handle_info(:flush_schedules_refresh, socket) do
    case socket.private[:schedules_refresh_timer] do
      {_token, timer, true} ->
        Process.cancel_timer(timer)
        {:noreply, socket |> put_private(:schedules_refresh_timer, nil) |> load()}

      {_token, timer, false} ->
        Process.cancel_timer(timer)
        {:noreply, put_private(socket, :schedules_refresh_timer, nil)}

      nil ->
        {:noreply, socket}
    end
  end

  def handle_info({:flush_schedules_refresh, token}, socket) do
    case socket.private[:schedules_refresh_timer] do
      {^token, _timer, true} ->
        {:noreply, socket |> put_private(:schedules_refresh_timer, nil) |> load()}

      {^token, _timer, false} ->
        {:noreply, put_private(socket, :schedules_refresh_timer, nil)}

      _stale ->
        {:noreply, socket}
    end
  end

  def handle_info({:domain_focus_changed, _focus}, socket) do
    socket = cancel_refresh_timer(socket)
    {:noreply, socket |> assign(watch_page: 1, pr_page: 1) |> load()}
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  defp mark_self_mutation(socket, key) do
    socket
    |> cancel_refresh_timer()
    |> put_private(:schedules_skip_broadcast, key)
  end

  defp coalesce_refresh(socket) do
    case socket.private[:schedules_refresh_timer] do
      nil ->
        token = make_ref()
        timer = Process.send_after(self(), {:flush_schedules_refresh, token}, @coalesce_ms)

        socket
        |> put_private(:schedules_refresh_timer, {token, timer, false})
        |> load()

      {token, timer, _dirty?} ->
        put_private(socket, :schedules_refresh_timer, {token, timer, true})
    end
  end

  defp cancel_refresh_timer(socket) do
    case socket.private[:schedules_refresh_timer] do
      {_token, timer, _dirty?} -> Process.cancel_timer(timer)
      nil -> :ok
    end

    put_private(socket, :schedules_refresh_timer, nil)
  end

  ## The draft

  # The sheet's params: the routine's fields plus the cadence pick the
  # page draws (preset, time, day, minute), from which the cron is built.
  defp draft(%Schedule{} = s, _socket) do
    Map.merge(CadenceForm.params(s.cron), %{
      "name" => s.name,
      "prompt" => s.prompt,
      "agent_id" => s.agent_id,
      "delivery" => to_string(s.delivery)
    })
  end

  defp draft(starter, socket) do
    Map.merge(CadenceForm.params((starter && starter.cron) || "30 8 * * 1-5"), %{
      "name" => (starter && starter.name) || "",
      "prompt" => (starter && starter.prompt) || "",
      "agent_id" => loaded(socket) && loaded(socket).default_agent,
      "delivery" => "own_thread"
    })
  end

  defp attrs(params),
    do: %{
      "name" => params["name"],
      "prompt" => params["prompt"],
      "agent_id" => params["agent_id"],
      "cron" => CadenceForm.cron(params),
      "delivery" => params["delivery"]
    }

  # `stand_in` is the sheet a new one takes the place of, so the drawer stays still.
  defp open_sheet(socket, id, params, stand_in \\ nil) do
    sheet = %{id: id, params: params, agents: agents(socket), form: nil, preview: nil}
    sheet = Map.merge(sheet, %{refusal: nil, found: nil, action: nil, unused: %{}})
    sheet = Map.put(sheet, :stand_in, stand_in)
    socket |> assign(sheet: sheet) |> redraft(%{}, :keep)
  end

  defp agents(socket),
    do: (loaded(socket) && loaded(socket).agents) || agent_views(Schedules.agents())

  defp open_command(socket, routine, draft \\ nil, stand_in \\ nil) do
    assign(socket,
      sheet: nil,
      command_sheet: %{
        routine: routine,
        draft: draft,
        agents: agents(socket),
        stand_in: stand_in
      }
    )
  end

  defp after_command_sheet(socket, :closed), do: socket

  defp after_command_sheet(socket, {:to_prompt, kept}),
    do: open_sheet(socket, nil, Map.merge(draft(nil, socket), kept), "command-form-sheet")

  defp after_command_sheet(socket, {:deleted, routine}),
    do: assign(socket, toast: deleted_toast("undo_delete_command", routine))

  defp after_command_sheet(socket, {:saved, routine}) do
    run = newest_run(routine)
    run_id = if !(run && Run.open?(run)), do: routine.id
    assign(socket, toast: command_toast(CommandSheet.saved_words(routine, run), run: run_id))
  end

  ## Command routines

  defp with_command(socket, id, change) do
    case CommandRoutines.get(id) do
      %Routine{deleted_at: nil} = routine -> change.(routine)
      _gone -> socket
    end
  end

  defp newest_run(%Routine{id: id}), do: CommandRoutines.latest_runs([id])[id]

  defp enable_command(socket, %Routine{enabled: enabled}, enabled), do: socket

  defp enable_command(socket, routine, enabled) do
    case CommandRoutines.set_enabled(routine, enabled, by: "owner") do
      {:ok, _routine} ->
        run = if enabled, do: nil, else: newest_run(routine)

        if run && Run.open?(run),
          do:
            assign(socket,
              toast: command_toast("Paused. The run that is going on finishes first.")
            ),
          else: socket

      {:error, {:refused, text}} ->
        assign(socket, toast: command_toast(text, kind: :error))
    end
  end

  defp started_toast({:ok, _run}, routine, socket) do
    case routine.agent_id && name_of(agents(socket), id: routine.agent_id) do
      nil -> command_toast("Started. What it has to say waits for you on Home.")
      name -> command_toast("Started. #{name} hears the end as at night.")
    end
  end

  defp started_toast({:error, {:running, _run}}, _routine, _socket),
    do: command_toast("It is already running.")

  defp started_toast({:error, {:refused, text}}, _routine, _socket),
    do: command_toast(text, kind: :error)

  defp command_toast(text, opts \\ []),
    do: %{id: "command-toast", text: text, kind: opts[:kind] || :info, run: opts[:run], undo: nil}

  defp deleted_toast(undo, routine),
    do: %{
      id: "schedule-undo-toast",
      text: "Deleted #{routine.name}.",
      kind: :info,
      run: nil,
      undo: {undo, %{id: routine.id}}
    }

  # A pick (:keep) leaves the form's action and the fields it has not
  # touched as the last change left them, so a field they have not reached
  # shows no error yet.
  defp redraft(socket, changes, action) do
    %{sheet: sheet} = socket.assigns

    {action, unused} =
      case action do
        :keep ->
          {sheet.action, sheet.unused}

        action ->
          {action, Map.filter(changes, fn {key, _} -> String.starts_with?(key, "_unused_") end)}
      end

    params =
      Map.merge(
        sheet.params,
        Map.take(changes, ~w(name prompt agent_id delivery) ++ CadenceForm.keys())
      )

    now = DateTime.utc_now()
    base = (sheet.id && Schedules.get(sheet.id)) || %Schedule{}

    changeset = %{Schedules.change(base, Map.merge(attrs(params), unused)) | action: action}

    refusal =
      case Schedules.agent(params["agent_id"]) && Schedules.place(params["agent_id"]) do
        {:error, {:refused, text}} -> text
        _ok -> nil
      end

    assign(socket,
      sheet: %{
        sheet
        | params: params,
          action: action,
          unused: unused,
          form: to_form(changeset, as: "schedule"),
          preview: CadenceForm.preview(params, now),
          refusal: refusal,
          found: if(params == sheet.params, do: sheet.found)
      }
    )
  end

  defp save(socket, opts) do
    %{id: id, params: params} = socket.assigns.sheet
    attrs = attrs(params)
    now = DateTime.utc_now()

    result =
      case id && Schedules.get(id) do
        %Schedule{} = schedule -> Schedules.update(schedule, attrs, now, opts)
        _new -> Schedules.create(attrs, now, opts)
      end

    case result do
      {:ok, schedule} ->
        socket
        |> assign(sheet: nil)
        |> mark_self_mutation({:schedules, schedule.id})
        |> load()

      {:error, {:secret, field, text}} ->
        update(socket, :sheet, &%{&1 | found: {field, text}})

      {:error, {:refused, text}} ->
        update(socket, :sheet, &%{&1 | refusal: text})

      {:error, %Ecto.Changeset{} = changeset} ->
        update(socket, :sheet, &%{&1 | form: to_form(changeset, as: "schedule")})
    end
  end

  defp loaded(socket) do
    case socket.assigns.page do
      %AsyncResult{ok?: true, result: page} -> page
      _loading -> nil
    end
  end

  defp schedule_context("routine-" <> id, params, %{routines: routines}) do
    with %{schedule: schedule} <- Enum.find(routines, &match?(%{schedule: %{id: ^id}}, &1)) do
      row_context(params, schedule.name, [
        schedule_pick("Run history", "hero-clock-mini", "history", id, :open),
        schedule_pick("Edit schedule", "hero-pencil-mini", "edit", id, :act),
        schedule_pick("Run now", "hero-play-mini", "run_now", id, :act),
        %{
          label: if(schedule.enabled, do: "Pause schedule", else: "Resume schedule"),
          icon: "hero-clock-mini",
          on_pick: JS.push("set_enabled", value: %{id: id, enabled: not schedule.enabled})
        },
        schedule_pick("Delete schedule", "hero-trash-mini", "delete", id, :danger)
      ])
    end
  end

  defp schedule_context("command-" <> id, params, %{routines: routines}) do
    with %{command: r, run: run} <- Enum.find(routines, &match?(%{command: %{id: ^id}}, &1)) do
      open? = run != nil and Run.open?(run)

      # Stop presses the row's own button, which names the run.
      run_or_stop =
        if open?,
          do: %{
            label: "Stop",
            icon: "hero-stop-mini",
            on_pick: JS.dispatch("click", to: "#command-stop-" <> id)
          },
          else: schedule_pick("Run now", "hero-play-mini", "run_command", id, :act)

      pause = %{
        label: if(r.enabled, do: "Pause schedule", else: "Resume schedule"),
        icon: "hero-clock-mini",
        on_pick: JS.push("enable_command", value: %{id: id, enabled: not r.enabled})
      }

      row_context(
        params,
        r.name,
        [
          %{label: "Open", icon: "hero-arrow-right-mini", navigate: Routine.path(r)},
          schedule_pick("Edit schedule", "hero-pencil-mini", "edit_command", id, :act),
          run_or_stop
        ] ++
          if(r.cron, do: [pause], else: []) ++
          [
            %{
              label: "Copy command",
              icon: "hero-document-duplicate-mini",
              copy: CommandComponents.copy_text(r)
            },
            schedule_pick(
              if(open?, do: "Stop and delete", else: "Delete schedule"),
              "hero-trash-mini",
              "delete_command",
              id,
              :danger
            )
          ]
      )
    end
  end

  defp schedule_context("starter-" <> key, params, %{routines: []}) do
    with %{name: name} <- Enum.find(@starters, &(&1.key == key)) do
      row_context(params, name, [
        %{
          label: "Set up schedule",
          icon: "hero-plus-mini",
          on_pick: JS.push("starter", value: %{key: key})
        }
      ])
    end
  end

  defp schedule_context("pr-watch-" <> id, params, %{prs: prs}) do
    with %{watch: watch, title: title} = item <- Enum.find(prs, &(&1.watch.id == id)) do
      pr_url = "https://github.com/#{watch.repo_slug}/pull/#{watch.pr_number}"

      open =
        if item[:path],
          do: [%{label: "Open thread", icon: "hero-arrow-right-mini", navigate: item.path}],
          else: []

      row_context(
        params,
        title,
        open ++
          [
            %{
              label: "Open pull request",
              icon: "hero-arrow-top-right-on-square-mini",
              href: pr_url
            },
            %{label: "Copy link", icon: "hero-document-duplicate-mini", copy: pr_url},
            schedule_pick("Stop watching", "hero-stop-mini", "stop_pr_watch", id, :danger)
          ]
      )
    end
  end

  defp schedule_context("watch-" <> id, params, %{watches: watches}) do
    with %{watch: watch, path: path} <- Enum.find(watches, &(&1.watch.id == id)) do
      open =
        if path,
          do: [%{label: "Open thread", icon: "hero-arrow-right-mini", navigate: path}],
          else: []

      keep =
        if watch.status == :paused,
          do: [schedule_pick("Keep watch", "hero-play-mini", "keep_watch", id, :act)],
          else: []

      row_context(
        params,
        watch.label,
        open ++ keep ++ [schedule_pick("Stop watch", "hero-stop-mini", "stop_watch", id, :danger)]
      )
    end
  end

  defp schedule_context("maintenance-" <> key, params, %{maintenance: maintenance}) do
    with %{name: name} <- Enum.find(maintenance, &(&1.key == key)) do
      row_context(params, name, [
        %{label: "Copy name", icon: "hero-document-duplicate-mini", copy: name}
      ])
    end
  end

  defp schedule_context(_row, _params, _page), do: nil

  defp schedule_pick(label, icon, event, id, group),
    do: %{label: label, icon: icon, group: group, on_pick: JS.push(event, value: %{id: id})}

  ## Render

  @impl Phoenix.LiveView
  def render(assigns) do
    assigns = assign(assigns, now: DateTime.utc_now(), starters: @starters)

    ~H"""
    <Layouts.app
      chief_pick={@chief_pick}
      chords={@chords}
      flash={@flash}
      look={@look}
      nav_active={@nav_active}
      current_path={@current_path}
      waiting={@waiting}
    >
      <.page id="schedules-page">
        <.page_head crumbs={@crumbs} title="Schedules">
          <:actions>
            <.button id="open-prs" intent={:tertiary} navigate="/prs">
              Pull requests
            </.button>
            <.button id="schedule-new" intent={:secondary} phx-click="new">
              <.icon name="hero-plus" class="size-4" /> New schedule
            </.button>
          </:actions>
        </.page_head>

        <.async_result :let={page} assign={@page}>
          <:loading>
            <p id="schedules-loading" class="flex items-center gap-2 px-1 text-body-sm text-graphite">
              <.spinner /> Reading schedules
            </p>
          </:loading>
          <:failed :let={reason}>
            <.failure id="schedules-failed" failure={problem(reason)}>
              Could not read the schedules.
            </.failure>
          </:failed>
          <.filter_bar
            id="schedules-filters"
            form={to_form(@filters, as: nil)}
            source={
              page.routines_count > 0 or page.watch_total > 0 or page.pr_total > 0 or
                @filters != %{"state" => "", "agent" => ""}
            }
            clear={JS.push("clear_filters")}
            phx-change="filter"
          >
            <:filter
              field={:state}
              label="State"
              options={[
                {"Every state", ""},
                {"Active", "active"},
                {"Paused", "paused"},
                {"Needs attention", "attention"}
              ]}
            />
            <:filter
              :if={length(page.agents) > 1}
              field={:agent}
              label="Agent"
              options={[{"Every agent", ""} | Enum.map(page.agents, &{&1.name, &1.id})]}
            />
          </.filter_bar>
          <.row_menus
            id="schedules-menus"
            rows="li:is([id^=routine-], [id^=command-], [id^=starter-], [id^=watch-], [id^=pr-watch-], [id^=maintenance-])"
            class="grid gap-8"
          >
            <section id="routines" aria-labelledby="routines-title" class="grid gap-2">
              <.section_head id="routines-title" title="Routines" count={page.routines_count} />
              <%= if page.routines_count == 0 do %>
                <p id="routines-empty" class="px-1 text-body-sm text-ink-2">
                  No routines yet. Start from one of these or make your own.
                </p>
                <ul class="divide-y divide-line rounded-xl border border-line bg-raised">
                  <.starter_row
                    :for={starter <- @starters}
                    starter={starter}
                    agent={Enum.find(page.agents, &(&1.id == page.default_agent))}
                  />
                </ul>
              <% else %>
                <ul
                  id="routines-list"
                  phx-update="stream"
                  data-rows
                  class="divide-y divide-line rounded-xl border border-line bg-raised"
                >
                  <%= for {_dom_id, routine} <- @streams.routines do %>
                    <.routine_row
                      :if={routine[:schedule]}
                      routine={routine}
                      focus={@domain_focus}
                      now={@now}
                    />
                    <.command_row
                      :if={routine[:command]}
                      command={routine}
                      focus={@domain_focus}
                      now={@now}
                    />
                  <% end %>
                </ul>
              <% end %>
            </section>

            <section id="agent-watches" aria-labelledby="agent-watches-title" class="grid gap-2">
              <.section_head
                id="agent-watches-title"
                title="Agent watches"
                count={page.watch_total}
              />
              <p
                :if={page.watches_count == 0}
                id="agent-watches-empty"
                class="px-1 text-body-sm text-ink-2"
              >
                No agent is watching anything. Ask an agent to check back on something.
              </p>
              <ul
                :if={page.watches_count > 0}
                id="agent-watches-list"
                phx-update="stream"
                data-rows
                class="grid gap-2"
              >
                <.watch_row :for={{_dom_id, watch} <- @streams.watches} watch={watch} />
              </ul>
              <nav
                :if={page.watch_pages > 1}
                aria-label="Agent watches"
                class="flex items-center justify-between gap-2"
              >
                <.button
                  id="watches-prev"
                  intent={:tertiary}
                  size="sm"
                  phx-click="watch_page"
                  phx-value-direction="prev"
                  disabled={page.watch_page == 1}
                >
                  Previous
                </.button>
                <span id="watches-position" aria-live="polite" class="text-meta text-ink-2">
                  Page {page.watch_page} of {page.watch_pages}
                </span>
                <.button
                  id="watches-next"
                  intent={:tertiary}
                  size="sm"
                  phx-click="watch_page"
                  phx-value-direction="next"
                  disabled={page.watch_page == page.watch_pages}
                >
                  Next
                </.button>
              </nav>
            </section>

            <section id="pr-watches" aria-labelledby="pr-watches-title" class="grid gap-2">
              <div class="flex items-center justify-between gap-2">
                <.section_head id="pr-watches-title" title="PR watches" count={page.pr_total} />
                <.button
                  :if={page.pr_total > 0}
                  id="pr-watches-all"
                  intent={:tertiary}
                  size="xs"
                  navigate="/prs"
                >
                  View all on Pull requests
                </.button>
              </div>
              <p :if={page.prs_count == 0} id="pr-watches-empty" class="px-1 text-body-sm text-ink-2">
                No pull request is being watched. An agent watches its own after it opens one.
              </p>
              <ul
                :if={page.prs_count > 0}
                id="pr-watches-list"
                phx-update="stream"
                data-rows
                class="divide-y divide-line rounded-xl border border-line bg-raised"
              >
                <.pr_row :for={{_dom_id, pr} <- @streams.prs} pr={pr} now={@now} />
              </ul>
              <nav
                :if={page.pr_pages > 1}
                aria-label="PR watches"
                class="flex items-center justify-between gap-2"
              >
                <.button
                  id="pr-watches-prev"
                  intent={:tertiary}
                  size="sm"
                  phx-click="pr_page"
                  phx-value-direction="prev"
                  disabled={page.pr_page == 1}
                >
                  Previous
                </.button>
                <span id="pr-watches-position" aria-live="polite" class="text-meta text-ink-2">
                  Page {page.pr_page} of {page.pr_pages}
                </span>
                <.button
                  id="pr-watches-next"
                  intent={:tertiary}
                  size="sm"
                  phx-click="pr_page"
                  phx-value-direction="next"
                  disabled={page.pr_page == page.pr_pages}
                >
                  Next
                </.button>
              </nav>
            </section>

            <section id="maintenance" aria-labelledby="maintenance-title" class="grid gap-2">
              <.section_head id="maintenance-title" title="Maintenance" />
              <p
                :if={page.maintenance == []}
                id="maintenance-empty"
                class="px-1 text-body-sm text-ink-2"
              >
                Not scheduled on this Mac.
              </p>
              <ul
                :if={page.maintenance != []}
                class="divide-y divide-line rounded-xl border border-line bg-raised"
              >
                <.maintenance_row :for={row <- page.maintenance} row={row} now={@now} />
              </ul>
            </section>
          </.row_menus>
        </.async_result>
      </.page>

      <.row_context id="schedules-ctx" ctx={@ctx} />
      <.schedule_sheet :if={@sheet} sheet={@sheet} />
      <.live_component
        :if={@command_sheet}
        module={CommandSheet}
        id={CommandSheet.id()}
        routine={@command_sheet.routine}
        draft={@command_sheet.draft}
        agents={@command_sheet.agents}
        stand_in={@command_sheet.stand_in}
        focus={@domain_focus}
      />
      <.history_sheet :if={@history} history={@history} now={@now} />

      <:toast>
        <.toast
          :if={@toast}
          id={@toast.id}
          kind={@toast.kind}
          undo={@toast.undo && elem(@toast.undo, 0)}
          undo_value={if @toast.undo, do: elem(@toast.undo, 1), else: %{}}
          dismiss="dismiss_toast"
        >
          {@toast.text}
          <:action
            :if={@toast.run}
            id="command-toast-run"
            click={JS.push("run_command", value: %{id: @toast.run})}
          >
            Run now
          </:action>
        </.toast>
      </:toast>
    </Layouts.app>
    """
  end

  defp problem(reason) do
    Ontic.Diagnose.failure(
      what: "Reading the schedules",
      error: if(is_binary(reason), do: reason, else: inspect(reason)),
      at: DateTime.utc_now(),
      modules: ["Ontic.Schedules", "OnticWeb.SchedulesLive"],
      page: "/schedules"
    )
  end
end
