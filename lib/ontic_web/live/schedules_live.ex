defmodule OnticWeb.SchedulesLive do
  @moduledoc """
  /schedules (ontic.web.shell.req.schedules_page): everything that runs on a clock,
  under the domain focus. Once an agent subscribed to something it is one of two tabs
  (`OnticWeb.WatchesLive` is the other). Routines are the owner's own prompts on a
  cadence (`Ontic.Schedules`) and the commands Ontic runs with no agent
  (`Ontic.CommandRoutines`), what fails first; agent watches and PR watches
  are what their agents asked Ontic to check back on; Maintenance is Ontic's
  own nightly work, read only.

  The first paint runs no query: the connected mount reads the page
  through `start_async/3` and streams routines, agent watches, and bounded
  PR watches (15 to a page, without their details, linking to `/prs`). Each
  row names its project, its domain and since when it stands, and the filters
  narrow all three lists before they are counted and paged.
  PubSub bursts coalesce across 150 ms, and a new log line of a command that
  runs draws its row alone. New schedule and Edit open one drawer over the
  page, whose preview recomputes the next three runs on every keystroke: a
  prompt's here, a command's in `OnticWeb.CommandSheet`, which a new routine
  switches between. Delete lives in the drawer and leaves a toast with Undo.
  A prompt's run history opens a drawer, a command's its own page.

  The routines and watches of linked machines stand in the same lists
  (`OnticWeb.LinkedSchedules`). Each machine is asked on its own, so a slow one
  holds up nothing, and what a row there does goes over the link.
  """
  use OnticWeb, :live_view

  import Ecto.Query, only: [from: 2]

  import OnticWeb.ShellComponents,
    only: [linked_machines: 0, not_listed: 1, page: 1, page_head: 1]

  import OnticWeb.AskPage, only: [page_ask_button: 1]
  import OnticWeb.Components.EventComponents, only: [watches_tabs: 1]
  import OnticWeb.Components.ScheduleComponents

  alias Ontic.{Agents, CommandRoutines, Domains, Events, PrWatcher, Repo, Schedules, Watches}
  alias Ontic.Agents.Icon
  alias Ontic.CommandRoutines.{Log, Routine, Run}
  alias Ontic.Fleet.{Remote, Store}
  alias Ontic.PrWatcher.Watch, as: PrWatch
  alias Ontic.Projects.Project
  alias Ontic.Schedules.Schedule
  alias Ontic.Watches.Watch

  alias OnticWeb.{
    AskPage,
    CadenceForm,
    CommandSheet,
    DomainFocus,
    LinkedScheduleEdits,
    LinkedSchedules,
    Nav,
    WakePlaces
  }

  alias OnticWeb.Components.{CommandComponents, ScheduleComponents}
  alias OnticWeb.ProjectLive.Linked
  alias Phoenix.LiveView.AsyncResult

  @no_filters %{"domain" => "", "project" => "", "state" => "", "agent" => ""}
  @no_project ":none"
  @empty_context %{routines: [], watches: [], prs: [], maintenance: []}
  @watch_page_size 25
  @pr_page_size 15
  @coalesce_ms 150
  @strip_runs 14

  # A linked machine says nothing when a routine changes there, so an open page asks again.
  @ask_again_ms 30_000
  # Sooner while a run goes on there, since its line and its end show here.
  @ask_going_ms 5_000
  # What a tap started there shows soon after.
  @look_again_ms 3_000

  # What a linked machine's row does here.
  @linked_events ~w(run_now toggle set_enabled run_command stop_command toggle_command
                    enable_command keep_watch stop_watch stop_pr_watch delete delete_command)
  # The script does not come with a row. Its page has it.
  @own_picks ["Copy command"]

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
        filters: @no_filters,
        linked: %{},
        page: AsyncResult.loading()
      )
      |> put_private(:schedules_taps, MapSet.new())
      |> put_private(:schedules_look, nil)
      |> put_private(:schedules_ctx_data, @empty_context)
      |> put_private(:schedules_refresh_timer, nil)
      |> put_private(:schedules_skip_broadcast, nil)
      |> init_schedule_streams()

    if connected?(socket) do
      for topic <- [
            Schedules.topic(),
            CommandRoutines.topic(),
            Watches.topic(),
            PrWatcher.topic(),
            Events.topic()
          ],
          do: Phoenix.PubSub.subscribe(Ontic.PubSub, topic)

      Process.send_after(self(), :ask_linked_again, @ask_again_ms)
      {:ok, socket |> ask_linked(:all) |> load()}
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
    |> attach_hook(:linked_rows, :handle_event, &linked_event/3)
  end

  defp init_schedule_streams(socket), do: socket

  defp routine_dom_id(%{schedule: schedule}), do: "routine-" <> schedule.id
  defp routine_dom_id(%{command: command}), do: "command-" <> command.id

  defp change_results(socket) do
    socket
    |> assign(ctx: nil, page: AsyncResult.loading(socket.assigns.page))
    |> load()
  end

  defp load(socket) do
    %{domain_focus: focus, watch_page: watch_page, pr_page: pr_page, filters: filters} =
      socket.assigns

    linked = linked_rows(socket.assigns.linked)

    # One task name lets LiveView discard replies superseded by a newer read.
    start_async(socket, :load_schedules, fn ->
      read(focus, watch_page, filters, pr_page, linked)
    end)
  end

  ## Linked machines

  # What each linked machine shows, by name: its `rows`, and in `note` why there are none.
  # `:all` asks each again, `:new` only one that has come, gone or been updated.
  defp ask_linked(socket, which) do
    was = socket.assigns.linked

    linked =
      Map.new(LinkedSchedules.machines(), fn {name, silent} ->
        rows = if silent == nil, do: was[name][:rows]
        {name, %{silent: silent, rows: rows, note: silent || late(was[name])}}
      end)

    for {name, %{silent: nil}} <- linked,
        which == :all or not match?(%{silent: nil}, was[name]),
        reduce: assign(socket, linked: linked) do
      socket -> start_async(socket, {:linked, name}, fn -> LinkedSchedules.read(name) end)
    end
  end

  # A machine that did not answer keeps its line until it does.
  defp late(%{silent: nil, note: note}), do: note
  defp late(_was), do: nil

  defp linked_rows(linked) do
    rows = for {_name, %{rows: %{} = rows}} <- linked, do: rows

    %{
      routines: Enum.flat_map(rows, & &1.routines),
      watches: Enum.flat_map(rows, & &1.watches),
      prs: if(linked == %{}, do: [], else: LinkedSchedules.prs()),
      maintenance: Enum.flat_map(rows, &(&1.maintenance || [])),
      subscriptions: Enum.flat_map(rows, & &1.subscriptions)
    }
  end

  # The machines whose nightly jobs are not on the page: an older Ontic, or one that is away.
  defp jobless(linked),
    do:
      for(
        name <- linked_machines(),
        !match?(%{rows: %{maintenance: [_ | _]}}, linked[name]),
        do: name
      )

  defp going?(rows), do: Enum.any?(rows.routines, &match?(%{run: %Run{finished_at: nil}}, &1))

  defp linked_notes(linked),
    do: for({name, %{note: note}} when note != nil <- linked, do: {name, note})

  # The prompt and the runs of a linked machine's routine are asked for as the drawer opens.
  defp linked_event("history", params, socket) do
    case linked_row("history", params, socket.private.schedules_ctx_data) do
      %{instance: name, remote_id: id, schedule: %{name: title}} ->
        history = %{
          id: {name, id},
          name: title,
          instance: name,
          remote_id: id,
          prompt: nil,
          runs: nil,
          note: nil
        }

        {:halt,
         socket
         |> assign(history: history, ctx: nil)
         |> start_async({:history, history.id}, fn -> LinkedSchedules.routine(name, id) end)}

      _own ->
        {:cont, socket}
    end
  end

  # The form needs what that machine holds and offers, so it opens once both are here.
  defp linked_event(event, params, socket) when event in ["edit", "edit_command"] do
    case linked_row(event, params, socket.private.schedules_ctx_data) do
      %{instance: name, remote_id: id} = row ->
        {:halt,
         socket
         |> assign(ctx: nil, toast: nil)
         |> start_async({:edit_there, name}, fn -> read_there(linked_kind(row), name, id) end)}

      _own ->
        {:cont, socket}
    end
  end

  # Delete stands in the form too, whose id is the one there.
  defp linked_event(
         "delete",
         %{"id" => id},
         %{assigns: %{sheet: %{at: %{name: name}, id: id}}} = socket
       ) do
    row = %{instance: name, remote_id: id, schedule: socket.assigns.sheet.base}
    {:halt, socket |> assign(sheet: nil) |> tap(row, "delete", %{})}
  end

  # A tap on a linked machine's row goes there, once until it answers.
  defp linked_event(event, params, socket) when event in @linked_events do
    case linked_row(event, params, socket.private.schedules_ctx_data) do
      %{instance: _machine} = row -> {:halt, tap(socket, row, event, params)}
      _own -> {:cont, socket}
    end
  end

  defp linked_event(_event, _params, socket), do: {:cont, socket}

  defp linked_row("stop_command", %{"run" => id}, %{routines: routines}),
    do: Enum.find(routines, &match?(%{run: %Run{id: ^id}}, &1))

  defp linked_row("stop_pr_watch", %{"id" => id}, %{prs: prs}),
    do: Enum.find(prs, &(&1.watch.id == id))

  defp linked_row(event, %{"id" => id}, %{watches: watches})
       when event in ["keep_watch", "stop_watch"],
       do: Enum.find(watches, &(&1.watch.id == id))

  defp linked_row(_event, %{"id" => id}, %{routines: routines}),
    do: Enum.find(routines, &(routine(&1).id == id))

  defp linked_row(_event, _params, _rows), do: nil

  defp tap(socket, %{instance: name, remote_id: id} = row, event, params) do
    taps = socket.private.schedules_taps

    if id in taps do
      socket
    else
      {ask, said} = linked_ask(event, row, params)

      socket
      |> put_private(:schedules_taps, MapSet.put(taps, id))
      |> start_async({:linked_tap, name, id, said}, ask)
    end
  end

  defp linked_ask("stop_pr_watch", %{instance: name, remote_id: id}, _params) do
    {fn ->
       case Remote.operate_pr_watch(name, :stop, %{"watch_id" => id}) do
         {:ok, _stopped} -> :ok
         {:error, {:refused, why}} -> {:error, why}
         {:error, reason} -> {:error, OnticWeb.WorkerCards.peer_error(reason, name)}
       end
     end, command_toast("Stopped watching on #{name}.")}
  end

  defp linked_ask(event, %{remote_id: id, instance: name} = row, params) do
    {action, said} = linked_action(event, row, params)

    ask =
      Map.merge(
        %{"kind" => linked_kind(row), "id" => id, "action" => action},
        Map.take(params, ["run"])
      )

    said = String.replace(said, "%", name)

    toast =
      if action == "delete",
        do: %{command_toast(said) | undo: undo_there(name, ask)},
        else: command_toast(said)

    {fn -> LinkedSchedules.act(row, ask) end, toast}
  end

  defp undo_there(name, %{"kind" => kind, "id" => id}),
    do: {"undo_delete_there", %{machine: name, kind: kind, id: id}}

  defp read_there("routine", name, id) do
    with {:ok, choices} <- LinkedScheduleEdits.choices(name),
         {:ok, %{schedule: schedule}} <- LinkedSchedules.routine(name, id),
         do: {:ok, choices, %{schedule | id: id}, nil}
  end

  defp read_there("command", name, id) do
    with {:ok, %{why_not: nil} = choices} <- LinkedScheduleEdits.choices(name),
         {%{routine: routine, run: run}, _log} <- LinkedSchedules.command(name, id, nil, false) do
      {:ok, choices, routine, run}
    else
      {:ok, %{why_not: why}} -> {:error, why}
      {_error_or_gone, why} -> {:error, why}
    end
  end

  defp linked_kind(%{schedule: _}), do: "routine"
  defp linked_kind(%{command: _}), do: "command"
  defp linked_kind(%{watch: _}), do: "watch"

  defp linked_action(event, row, _params) when event in ["run_now", "run_command"],
    do: {"run", "Started #{routine(row).name} on %."}

  defp linked_action(event, row, _params) when event in ["delete", "delete_command"],
    do: {"delete", "Deleted #{routine(row).name} on %."}

  defp linked_action("stop_command", row, _params),
    do: {"stop", "Asked #{row.command.name} on % to stop."}

  defp linked_action("keep_watch", _row, _params), do: {"keep", "Kept the watch on %."}
  defp linked_action("stop_watch", _row, _params), do: {"stop", "Stopped the watch on %."}

  defp linked_action(_switch, row, params) do
    on? = Map.get(params, "enabled", not routine(row).enabled)
    name = routine(row).name
    if on?, do: {"on", "Resumed #{name} on %."}, else: {"off", "Paused #{name} on %."}
  end

  ## Reading the page

  @no_rows %{routines: [], watches: [], prs: [], maintenance: [], subscriptions: []}

  @doc false
  def read(focus, watch_page \\ 1, filters \\ %{}, pr_page \\ 1, linked \\ @no_rows) do
    filters = Map.merge(@no_filters, filters)
    projects = projects_read()

    {watches, {chat_agents, agents}, schedules, commands, prs, maintenance, subscriptions} =
      Repo.read_many([
        fn -> watch_items(Watches.list(include_paused: true), projects) end,
        &agents_read/0,
        &schedules_read/0,
        &commands_read/0,
        fn -> pr_items(projects) end,
        &Schedules.maintenance/0,
        fn -> if Events.used?(), do: Events.open_domains() end
      ])

    # nil while nobody, here or on a linked machine, listens to a service.
    subscriptions =
      if subscriptions || linked.subscriptions != [],
        do: (subscriptions || []) ++ linked.subscriptions

    jobs_there = linked.maintenance
    linked = as_here(linked, agents, projects)

    # What the focus and the domain leave names the projects to pick from.
    [routines, watches, prs] =
      sections =
      for rows <- [
            own_routines(agents, schedules, commands, projects) ++ linked.routines,
            watches ++ linked.watches,
            prs ++ linked.prs
          ],
          do: Enum.filter(rows, &(focused?(&1, focus) and domain_ok?(&1, filters["domain"])))

    routines =
      routines
      |> Enum.filter(&matches?(&1, filters))
      |> Enum.sort_by(
        &{not failing?(&1), DateTime.to_unix(routine(&1).inserted_at, :microsecond)}
      )

    {watches, total, page, pages} =
      watches |> Enum.filter(&matches?(&1, filters)) |> page_of(watch_page, @watch_page_size)

    {prs, pr_total, pr_page_num, pr_pages} =
      prs |> Enum.filter(&matches?(&1, filters)) |> page_of(pr_page, @pr_page_size)

    %{
      subscriptions: subscriptions && Enum.count(subscriptions, &DomainFocus.matches?(&1, focus)),
      routines: routines,
      routines_count: length(routines),
      projects: sections |> Enum.concat() |> project_choices(),
      agents: agents,
      agent_choices: agents |> Enum.map(&{&1.name, &1.id}) |> Kernel.++(only_there(sections)),
      default_agent: chat_agents |> Schedules.default_agent() |> then(&(&1 && &1.id)),
      watches: watches,
      watch_total: total,
      watch_page: page,
      watch_pages: pages,
      prs: prs,
      pr_total: pr_total,
      pr_page: pr_page_num,
      pr_pages: pr_pages,
      maintenance: maintenance ++ jobs_there
    }
  end

  @doc "Every routine and agent watch here, for the same page on a linked machine."
  @spec own_rows() :: %{routines: [map()], watches: [map()]}
  def own_rows do
    projects = projects_read()

    {watches, {_chat_agents, agents}, schedules, commands} =
      Repo.read_many([
        fn -> watch_items(Watches.list(include_paused: true), projects) end,
        &agents_read/0,
        &schedules_read/0,
        &commands_read/0
      ])

    %{routines: own_routines(agents, schedules, commands, projects), watches: watches}
  end

  defp projects_read do
    Repo.all(
      from p in Project,
        order_by: p.inserted_at,
        select: map(p, [:id, :slug, :name, :repo_key, :lead_agent_id])
    )
  end

  # The project of a row: the first of `ids` that names one, else the one `agent_id` leads.
  # `LinkedSchedules` reads the same places for the domain a row is shared under.
  defp project_of(projects, ids, agent_id) do
    found =
      Enum.find_value(ids, fn id -> id && Enum.find(projects, &(&1.id == id)) end) ||
        (agent_id && Enum.find(projects, &(&1.lead_agent_id == agent_id)))

    found && project_view(found)
  end

  defp project_view(%{slug: slug, name: name}), do: %{key: slug, slug: slug, name: name}

  # A linked machine's row of a project or an agent that this machine has too takes the name and
  # the filter of the one here, so one pick shows both machines. A project is the same by the
  # rule of the sidebar.
  defp as_here(%{routines: [], watches: [], prs: []} = linked, _agents, _projects), do: linked

  defp as_here(linked, agents, projects) do
    rows = Enum.concat([linked.routines, linked.watches, linked.prs])
    pms = pms_there(rows)
    of_rows = for %{project: %{instance: at, slug: slug}} <- rows, do: {at, slug}
    of_pms = for {{at, _agent}, slug} <- pms, do: {at, slug}

    own = %{
      projects: Linked.here(Enum.uniq(of_rows ++ of_pms)),
      names: Map.new(projects, &{&1.slug, &1.name}),
      leads: Map.new(projects, &{&1.slug, &1.lead_agent_id}),
      agents: Map.new(agents, &{&1.slug, {&1.id, project_of(projects, [&1.project_id], &1.id)}}),
      pms: pms
    }

    linked
    |> Map.take([:routines, :watches, :prs])
    |> Map.new(fn {kind, rows} ->
      {kind, Enum.map(rows, &(&1 |> project_here(own) |> agent_here(own)))}
    end)
  end

  # The project that an agent of these rows is the PM of on its machine.
  defp pms_there(rows) do
    agents = for %{instance: at, by: %{slug: slug}} <- rows, uniq: true, do: {at, slug}

    for at <- agents |> Enum.map(&elem(&1, 0)) |> Enum.uniq(),
        %{snapshot: %{"leads" => leads}} <- [Store.get(at)],
        %{"slug" => project, "lead" => %{"slug" => slug}} <- List.wrap(leads),
        {at, slug} in agents,
        into: %{},
        do: {{at, slug}, project}
  end

  defp project_here(%{project: %{instance: at, slug: slug} = project} = row, own) do
    case own.projects do
      %{{^at, ^slug} => here} ->
        project =
          project |> Map.delete(:instance) |> Map.merge(%{key: here, name: own.names[here]})

        %{row | project: project}

      _only_there ->
        row
    end
  end

  defp project_here(row, _own), do: row

  defp agent_here(%{by: %{slug: slug} = by, instance: at} = row, own) do
    if id = agent_id_here(row, own),
      do: %{row | by: %{key: id}},
      else: %{row | by: %{key: Remote.key(at, slug), only_there: "#{by.name} (#{at})"}}
  end

  defp agent_here(row, _own), do: row

  # The PM of a project is one agent on every machine that has the project. Any other agent is the
  # one with its address here, when that belongs to no project or to the row's.
  defp agent_id_here(%{by: %{slug: slug}, instance: at} = row, own) do
    case own.pms do
      %{{^at, ^slug} => project} ->
        own.leads[own.projects[{at, project}]]

      _no_pm ->
        with {id, project} <- own.agents[slug],
             true <- project == nil or project.key == project_key(row.project),
             do: id,
             else: (_another -> nil)
    end
  end

  # The agents of these rows that only a linked machine has, with that machine's name.
  defp only_there(sections) do
    choices =
      for rows <- sections,
          %{by: %{only_there: name, key: key}} <- rows,
          uniq: true,
          do: {name, key}

    Enum.sort_by(choices, fn {name, _key} -> String.downcase(name) end)
  end

  defp agents_read do
    chat_agents = Schedules.agents()
    {chat_agents, agent_views(chat_agents)}
  end

  defp schedules_read do
    schedules = Schedules.list()
    {schedules, Schedules.latest_runs(Enum.map(schedules, & &1.id))}
  end

  defp commands_read do
    commands = CommandRoutines.list()
    ids = Enum.map(commands, & &1.id)
    {commands, CommandRoutines.latest_runs(ids), CommandRoutines.recent_runs(ids, @strip_runs)}
  end

  defp own_routines(agents, {schedules, last}, {commands, latest, recent}, projects) do
    by_id = Map.new(agents, &{&1.id, &1})

    # A routine of an agent with no project, such as the chief of staff,
    # shows under every focus, as that agent does.
    prompts =
      Enum.map(schedules, fn s ->
        %{
          schedule: s,
          agent: by_id[s.agent_id] || %{name: "Unknown agent", mark: :unknown},
          last: last[s.id],
          project:
            project_of(projects, [s.project_id, by_id[s.agent_id][:project_id]], s.agent_id),
          domain: if(s.project_id, do: s.domain)
        }
      end)

    prompts ++
      Enum.map(commands, fn r ->
        r
        |> command_view(latest[r.id], recent[r.id] || [], agents)
        |> Map.put(
          :project,
          project_of(projects, [r.project_id, by_id[r.agent_id][:project_id]], r.agent_id)
        )
      end)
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
      by: WakePlaces.whose(Enum.find(agents, &(&1.id == r.agent_id))),
      # Who can say more about it, by the thread it tells or the agent.
      asks:
        with(
          %{name: name, slug: slug} <- Enum.find(agents, &(&1.id == r.agent_id)),
          do: %{name: name, slug: r.thread_id || slug},
          else: (_nobody -> nil)
        ),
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
        project_id: a.project_id,
        slug: a.slug,
        name: a.name,
        mark: Icon.mark_for(a),
        version: Map.take(version, [:harness, :model, :effort, :profile, :permission]),
        domain: projects[a.project_id],
        profile_domain: Domains.mapped_domain(profiles, profile) || :work
      }
    end
  end

  defp watch_items(watches, projects) do
    targets = WakePlaces.read(Enum.map(watches, &{&1.target_type, &1.target_id}))

    for w <- watches do
      target = targets[{w.target_type, w.target_id}]
      ids = [target.project_id, w.project_id]
      Map.merge(target, %{watch: w, project: project_of(projects, ids, target[:lead_id])})
    end
  end

  # What a PR watch's row shows, without the heavy `details`: /prs has the full board. A PR is
  # its repository's project, as there, else that of what it wakes.
  defp pr_items(projects) do
    watches =
      Repo.all(
        from w in PrWatch,
          where: w.status in [:active, :paused, :errored],
          order_by: [desc: w.inserted_at],
          select:
            map(w, [
              :id,
              :repo_slug,
              :pr_number,
              :domain,
              :target_kind,
              :target_ref,
              :status,
              :checks_state,
              :review_state,
              :mergeable,
              :wake_on,
              :last_checked_at,
              :checks_count,
              :checks_since,
              :next_check_at,
              :updated_at,
              :error,
              :inserted_at
            ])
      )

    by_repo =
      for %{repo_key: "" <> _ = repo} = p <- projects,
          into: %{},
          do: {repo |> String.trim() |> String.downcase(), project_view(p)}

    targets = WakePlaces.read(Enum.map(watches, &{&1.target_kind, &1.target_ref}))

    for w <- watches do
      target = targets[{w.target_kind, w.target_ref}]

      project =
        by_repo[String.downcase(w.repo_slug)] ||
          project_of(projects, [target.project_id], target[:lead_id])

      Map.merge(target, %{watch: w, project: project})
    end
  end

  defp page_of(rows, requested, size) do
    total = length(rows)
    pages = max(div(total + size - 1, size), 1)
    page = requested |> max(1) |> min(pages)
    {Enum.slice(rows, (page - 1) * size, size), total, page, pages}
  end

  ## Filters

  defp focused?(row, focus), do: DomainFocus.matches?(row_domain(row), focus)

  # A row with no domain shows under each, as it does under every focus.
  defp domain_ok?(_row, ""), do: true
  defp domain_ok?(row, domain), do: to_string(row_domain(row)) in ["", domain]

  defp row_domain(%{watch: watch}), do: watch.domain
  defp row_domain(%{domain: domain}), do: domain

  defp matches?(row, %{"state" => state, "agent" => agent, "project" => project}) do
    (agent == "" or row_agent(row) == agent) and
      (project == "" or project_key(row.project) == project) and
      (state == "" or state_ok?(row, state))
  end

  defp row_agent(%{by: by}), do: by && by.key
  defp row_agent(row), do: routine(row).agent_id

  defp project_key(%{key: key}), do: key
  defp project_key(nil), do: @no_project
  # An older Ontic on a linked machine does not say.
  defp project_key(:unknown), do: nil

  defp state_ok?(%{watch: %Watch{} = w}, "active"), do: w.status == :active and is_nil(w.held)
  defp state_ok?(%{watch: %Watch{} = w}, _state), do: w.status == :paused or not is_nil(w.held)

  defp state_ok?(%{watch: w}, "active"), do: w.status == :active and is_nil(w.error)
  defp state_ok?(%{watch: w}, "paused"), do: w.status == :paused

  defp state_ok?(%{watch: w}, _attention),
    do: w.status in [:paused, :errored] or w.error not in [nil, ""] or w.checks_state == :failure

  defp state_ok?(row, "active"), do: routine(row).enabled and not failing?(row)
  defp state_ok?(row, "paused"), do: not routine(row).enabled
  defp state_ok?(row, _attention), do: failing?(row)

  # The projects of these rows by name, one that only a linked machine has with that machine's
  # name, then No project where a row has none.
  defp project_choices(rows) do
    projects = for %{project: %{} = project} <- rows, uniq: true, do: project

    choices =
      for %{name: name} = project <-
            projects |> Enum.uniq_by(& &1.key) |> Enum.sort_by(&String.downcase(&1.name)) do
        {if(project[:instance], do: "#{name} (#{project.instance})", else: name), project.key}
      end

    if Enum.any?(rows, &is_nil(&1.project)),
      do: choices ++ [{"No project", @no_project}],
      else: choices
  end

  ## Async callbacks

  @impl Phoenix.LiveView
  def handle_async(:load_schedules, {:ok, data}, socket) do
    filtered? = socket.assigns.filters != @no_filters
    has_rows? = data.routines_count > 0 or data.watch_total > 0 or data.pr_total > 0

    page_meta = %{
      filtered?: filtered?,
      has_rows?: has_rows?,
      no_matches?: not has_rows? and filtered?,
      starters?: data.routines_count == 0 and not filtered?,
      routines_count: data.routines_count,
      projects: data.projects,
      agents: data.agents,
      agent_choices: data.agent_choices,
      default_agent: data.default_agent,
      watch_total: data.watch_total,
      watch_page: data.watch_page,
      watch_pages: data.watch_pages,
      watches_count: length(data.watches),
      subscriptions: data.subscriptions,
      pr_total: data.pr_total,
      pr_page: data.pr_page,
      pr_pages: data.pr_pages,
      prs_count: length(data.prs),
      maintenance: data.maintenance
    }

    socket =
      socket
      |> assign(page: AsyncResult.ok(page_meta))
      |> replace_rows(Map.take(data, [:routines, :watches, :prs, :maintenance]))

    {:noreply, socket}
  end

  def handle_async(:load_schedules, {:exit, reason}, socket) do
    {:noreply, assign(socket, page: AsyncResult.failed(socket.assigns.page, reason))}
  end

  def handle_async({:linked, name}, result, socket) do
    case {socket.assigns.linked, result} do
      {%{^name => %{silent: nil} = was} = linked, _answered} ->
        now =
          case result do
            {:ok, {:ok, rows}} -> %{was | rows: rows, note: nil}
            {:ok, {:error, why}} -> %{was | rows: nil, note: why}
            {:exit, _why} -> %{was | rows: nil, note: "Ontic could not read #{name}."}
          end

        {:noreply,
         socket |> assign(linked: %{linked | name => now}) |> look_while_going(now.rows) |> load()}

      _gone ->
        {:noreply, socket}
    end
  end

  def handle_async({:history, id}, result, %{assigns: %{history: %{id: id}}} = socket) do
    now =
      case result do
        {:ok, {:ok, read}} -> read
        {:ok, {:error, why}} -> %{note: why}
        {:exit, _why} -> %{note: "Ontic could not read them."}
      end

    {:noreply, update(socket, :history, &Map.merge(&1, now))}
  end

  # They closed it, or opened another one meanwhile.
  def handle_async({:history, _id}, _result, socket), do: {:noreply, socket}

  # They can have opened another form since, and what they typed in it stays.
  def handle_async({:edit_there, _name}, _late, %{assigns: assigns} = socket)
      when assigns.sheet != nil or assigns.command_sheet != nil,
      do: {:noreply, socket}

  def handle_async({:edit_there, name}, result, socket) do
    socket =
      case result do
        {:ok, {:ok, choices, %Schedule{} = schedule, _run}} ->
          open_sheet(socket, schedule.id, draft(schedule, socket), at: choices, base: schedule)

        {:ok, {:ok, choices, %Routine{} = routine, run}} ->
          open_command(socket, routine, nil, at: choices, running?: run != nil and Run.open?(run))

        {:ok, {:error, why}} ->
          assign(socket, toast: command_toast(why, kind: :error))

        {:exit, _why} ->
          assign(socket, toast: command_toast("Ontic could not ask #{name}.", kind: :error))
      end

    {:noreply, socket}
  end

  # They can have picked another machine, switched to a command or closed the form since.
  def handle_async(
        {:choices, name},
        result,
        %{assigns: %{sheet: %{id: nil, machine: name}}} = socket
      ) do
    case result do
      {:ok, {:ok, choices}} ->
        {:noreply, socket |> update(:sheet, &%{&1 | note: nil}) |> move_to(choices)}

      {:ok, {:error, why}} ->
        {:noreply, update(socket, :sheet, &%{&1 | note: why})}

      {:exit, _why} ->
        {:noreply, update(socket, :sheet, &%{&1 | note: "Ontic could not ask #{name}."})}
    end
  end

  def handle_async({:choices, _name}, _result, socket), do: {:noreply, socket}

  # Only the form that saved closes. They can have opened another one since.
  def handle_async({:save_there, name, form}, {:ok, {:ok, %{name: title}}}, socket) do
    sheet = socket.assigns.sheet

    {:noreply,
     socket
     |> assign(sheet: if(sheet && sheet.ref != form, do: sheet))
     |> assign(toast: command_toast("Saved #{title} on #{name}."))
     |> ask_linked(:all)}
  end

  def handle_async(
        {:save_there, name, form},
        result,
        %{assigns: %{sheet: %{ref: form}}} = socket
      ) do
    socket = update(socket, :sheet, &%{&1 | saving?: false})

    case result do
      {:ok, {:refused, {:secret, field, text}}} ->
        {:noreply, update(socket, :sheet, &%{&1 | found: {field, text}})}

      {:ok, {:refused, {:fields, errors}}} ->
        {:noreply, update(socket, :sheet, &with_errors(&1, errors))}

      {:ok, {_refused_or_error, why}} when is_binary(why) ->
        {:noreply, update(socket, :sheet, &%{&1 | refusal: why})}

      {:ok, {:refused, {:refused, why}}} ->
        {:noreply, update(socket, :sheet, &%{&1 | refusal: why})}

      {:exit, _why} ->
        {:noreply, update(socket, :sheet, &%{&1 | refusal: "That did not reach #{name}."})}
    end
  end

  def handle_async({:save_there, name, _form}, _result, socket),
    do: {:noreply, assign(socket, toast: command_toast("#{name} did not save it.", kind: :error))}

  def handle_async({:linked_tap, name, id, said}, result, socket) do
    toast =
      case result do
        {:ok, :ok} -> said
        {:ok, {:error, why}} -> command_toast(why, kind: :error)
        {:exit, _why} -> command_toast("Ontic could not ask #{name}.", kind: :error)
      end

    Process.send_after(self(), :look_linked_again, @look_again_ms)

    {:noreply,
     socket
     |> tap_answered(id)
     |> assign(toast: toast)
     |> ask_linked(:all)}
  end

  # One timer at a time, whatever the number of machines.
  defp look_while_going(socket, rows) do
    if rows != nil and going?(rows) and socket.private.schedules_look == nil,
      do:
        put_private(
          socket,
          :schedules_look,
          Process.send_after(self(), :look_while_going, @ask_going_ms)
        ),
      else: socket
  end

  defp replace_rows(socket, rows) do
    socket
    |> put_private(:schedules_ctx_data, rows)
    |> stream(:routines, rows.routines, reset: true)
    |> stream(:watches, rows.watches, reset: true)
    |> stream(:prs, rows.prs, reset: true)
  end

  defp tap_answered(socket, id),
    do: put_private(socket, :schedules_taps, MapSet.delete(socket.private.schedules_taps, id))

  ## Events

  @impl Phoenix.LiveView
  def handle_event("new", _params, socket),
    do: {:noreply, open_sheet(socket, nil, draft(nil, socket))}

  def handle_event("retry", _params, socket), do: {:noreply, change_results(socket)}

  def handle_event("ask_page", _params, socket) do
    %{routines: routines, watches: watches, prs: prs} = socket.private.schedules_ctx_data
    now = DateTime.utc_now()

    total =
      if socket.assigns.page.ok? do
        page = socket.assigns.page.result
        page.routines_count + page.watch_total + page.pr_total
      end

    AskPage.open("schedules-ask", %{
      name: "Schedules",
      hint: "Which of these can go, and why?",
      rows:
        Enum.map(routines, &{routine_dom_id(&1), ScheduleComponents.row_text(&1, now)}) ++
          Enum.map(watches, &{"watch-" <> &1.watch.id, ScheduleComponents.row_text(&1, now)}) ++
          Enum.map(prs, &{"pr-watch-" <> &1.watch.id, ScheduleComponents.row_text(&1, now)}),
      total: total
    })

    {:noreply, socket}
  end

  def handle_event("ctx_open", %{"row" => row} = params, socket) do
    ctx =
      if socket.assigns.page.ok? && !socket.assigns.page.loading do
        schedule_context(row, params, socket.private.schedules_ctx_data)
      end

    {:noreply, assign(socket, :ctx, ctx)}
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

  def handle_event("validate", %{"schedule" => %{"machine" => name} = params}, socket)
      when name != socket.assigns.sheet.machine,
      do: {:noreply, socket |> redraft(params, :keep) |> pick_machine(name)}

  def handle_event("validate", %{"schedule" => params}, socket),
    do: {:noreply, redraft(socket, params, :validate)}

  # Switching keeps the name and the time. A routine that exists keeps its kind.
  def handle_event("pick_kind", %{"kind" => "command"}, %{assigns: %{sheet: %{id: nil}}} = socket) do
    kept = Map.take(socket.assigns.sheet.params, ["name" | CadenceForm.keys()])
    at = socket.assigns.sheet.at
    {:noreply, open_command(socket, nil, kept, stand_in: "schedule-sheet", at: at)}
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

  def handle_event("undo_delete_there", %{"machine" => name, "kind" => kind, "id" => id}, socket) do
    ask = %{"kind" => kind, "id" => id, "action" => "restore"}

    {:noreply,
     socket
     |> assign(toast: nil)
     |> start_async({:linked_tap, name, id, nil}, fn ->
       LinkedSchedules.act(%{instance: name}, ask)
     end)}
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
        history = %{id: s.id, name: s.name, prompt: s.prompt, runs: Schedules.runs(s.id)}
        {:noreply, assign(socket, history: history)}

      nil ->
        {:noreply, socket}
    end
  end

  def handle_event("close_history", _params, socket), do: {:noreply, assign(socket, history: nil)}

  def handle_event("filter", params, socket) do
    filters = Map.merge(socket.assigns.filters, Map.take(params, Map.keys(@no_filters)))

    {:noreply, socket |> assign(filters: filters, watch_page: 1, pr_page: 1) |> change_results()}
  end

  def handle_event("clear_filters", _params, socket) do
    {:noreply,
     socket
     |> assign(filters: @no_filters, watch_page: 1, pr_page: 1)
     |> change_results()}
  end

  def handle_event("watch_page", %{"direction" => direction}, socket) do
    case loaded(socket) do
      %{} = page ->
        step = if direction == "next", do: 1, else: -1
        number = (page.watch_page + step) |> max(1) |> min(page.watch_pages)
        {:noreply, socket |> assign(watch_page: number) |> change_results()}

      nil ->
        {:noreply, socket}
    end
  end

  def handle_event("pr_page", %{"direction" => direction}, socket) do
    case loaded(socket) do
      %{} = page ->
        step = if direction == "next", do: 1, else: -1
        number = (page.pr_page + step) |> max(1) |> min(page.pr_pages)
        {:noreply, socket |> assign(pr_page: number) |> change_results()}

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

  # The shell says so when a linked machine comes, goes or changes, a PR watch there too.
  @impl Phoenix.LiveView
  def handle_info(:fleet_refreshed, socket),
    do: {:noreply, socket |> ask_linked(:new) |> coalesce_refresh()}

  def handle_info(:ask_linked_again, socket) do
    Process.send_after(self(), :ask_linked_again, @ask_again_ms)
    {:noreply, ask_linked(socket, :all)}
  end

  def handle_info(:look_linked_again, socket), do: {:noreply, ask_linked(socket, :all)}

  def handle_info(:look_while_going, socket),
    do: {:noreply, socket |> put_private(:schedules_look, nil) |> ask_linked(:all)}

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

  # The tab beside this one has a count.
  def handle_info({:events_changed, _source_id}, socket), do: {:noreply, coalesce_refresh(socket)}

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
    {:noreply,
     socket
     |> cancel_refresh_timer()
     |> update(:filters, &%{&1 | "domain" => ""})
     |> assign(watch_page: 1, pr_page: 1, ctx: nil, page: AsyncResult.loading())
     |> replace_rows(@empty_context)
     |> load()}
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

  # `stand_in` is the sheet a new one takes the place of, so the drawer stays still. `at` is what a
  # linked machine offers (`LinkedScheduleEdits.choices/1`) for a routine there, which is `base`.
  defp open_sheet(socket, id, params, opts \\ []) do
    at = opts[:at]

    sheet = %{
      ref: make_ref(),
      id: id,
      params: params,
      agents: if(at, do: at.agents, else: agents(socket)),
      form: nil,
      preview: nil,
      refusal: nil,
      found: nil,
      action: nil,
      unused: %{},
      stand_in: opts[:stand_in],
      at: at,
      base: opts[:base] || %Schedule{},
      machine: if(at, do: at.name, else: ""),
      machines: if(id, do: [], else: LinkedScheduleEdits.machines()),
      note: nil,
      saving?: false
    }

    socket |> assign(sheet: sheet) |> redraft(%{}, :keep)
  end

  defp pick_machine(socket, "") do
    socket
    |> update(:sheet, &%{&1 | machine: "", at: nil, note: nil, agents: agents(socket)})
    |> redraft(%{"agent_id" => loaded(socket) && loaded(socket).default_agent}, :keep)
  end

  # Until it answers there is no agent to pick.
  defp pick_machine(socket, name) do
    at = %{name: name, agents: []}

    socket
    |> update(:sheet, &%{&1 | machine: name, at: at, note: nil, agents: []})
    |> redraft(%{"agent_id" => ""}, :keep)
    |> start_async({:choices, name}, fn -> LinkedScheduleEdits.choices(name) end)
  end

  defp move_to(socket, choices) do
    socket
    |> update(:sheet, &%{&1 | at: choices, agents: choices.agents})
    |> redraft(%{"agent_id" => choices.default || ""}, :keep)
  end

  defp agents(socket),
    do: (loaded(socket) && loaded(socket).agents) || agent_views(Schedules.agents())

  defp open_command(socket, routine, draft \\ nil, opts \\ []) do
    assign(socket,
      sheet: nil,
      command_sheet: %{
        routine: routine,
        draft: draft,
        agents: agents(socket),
        stand_in: opts[:stand_in],
        at: opts[:at],
        running?: opts[:running?] == true
      }
    )
  end

  defp after_command_sheet(socket, :closed), do: socket

  defp after_command_sheet(socket, {:to_prompt, kept, at}) do
    draft = Map.merge(draft(nil, socket), kept)
    draft = if at, do: %{draft | "agent_id" => at.default || ""}, else: draft
    open_sheet(socket, nil, draft, stand_in: "command-form-sheet", at: at)
  end

  defp after_command_sheet(socket, {:deleted_there, name, routine}) do
    undo = undo_there(name, %{"kind" => "command", "id" => routine.id})
    toast = %{command_toast("Deleted #{routine.name} on #{name}.") | undo: undo}
    socket |> assign(toast: toast) |> ask_linked(:all)
  end

  defp after_command_sheet(socket, {:saved_there, _name, words}),
    do: socket |> assign(toast: command_toast(words)) |> ask_linked(:all)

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

    base =
      if sheet.at, do: sheet.base, else: (sheet.id && Schedules.get(sheet.id)) || %Schedule{}

    changeset = %{Schedules.change(base, Map.merge(attrs(params), unused)) | action: action}
    # This machine does not know the agents of a linked one, which looks at them itself.
    changeset = if sheet.at, do: without_error(changeset, :agent_id), else: changeset

    refusal =
      case sheet.at == nil && Schedules.agent(params["agent_id"]) &&
             Schedules.place(params["agent_id"]) do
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

  defp without_error(changeset, field),
    do: %{changeset | errors: Keyword.delete(changeset.errors, field)}

  defp with_errors(%{form: %{source: changeset}} = sheet, errors) do
    changeset =
      Enum.reduce(errors, %{changeset | errors: []}, fn {field, text}, acc ->
        Ecto.Changeset.add_error(acc, field, text)
      end)

    %{
      sheet
      | form: to_form(%{changeset | action: :save}, as: "schedule"),
        refusal: if(text = errors[:agent_id], do: text)
    }
  end

  defp save(%{assigns: %{sheet: %{saving?: true}}} = socket, _opts), do: socket

  # Only what they changed goes there, so nothing that changed meanwhile is undone.
  defp save(%{assigns: %{sheet: %{at: %{name: name}} = sheet}} = socket, opts) do
    attrs = attrs(sheet.params)
    was = if sheet.id, do: attrs(draft(sheet.base, socket)), else: %{}
    changed = Map.reject(attrs, fn {field, value} -> sheet.id != nil and was[field] == value end)

    if attrs["agent_id"] in [nil, ""] do
      update(socket, :sheet, &%{&1 | refusal: "Pick the agent on #{name} that gets it."})
    else
      socket
      |> update(:sheet, &%{&1 | saving?: true, refusal: nil, found: nil})
      |> start_async({:save_there, name, sheet.ref}, fn ->
        LinkedScheduleEdits.save(name, "routine", {sheet.id, changed}, opts)
      end)
    end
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

  # Run now has the play icon, so a schedule that starts to wake agents again has the alarm clock.
  defp pause_icon(true), do: "hero-pause-mini"
  defp pause_icon(false), do: Ontic.Icons.of(:wakes, :mini)

  defp schedule_context("routine-" <> id, params, %{routines: routines}) do
    with %{schedule: schedule} = row <-
           Enum.find(routines, &match?(%{schedule: %{id: ^id}}, &1)) do
      own_context(row, params, schedule.name, [
        schedule_pick("Run history", Ontic.Icons.of(:time, :mini), "history", id, :open),
        schedule_pick("Edit schedule", "hero-pencil-mini", "edit", id, :act),
        schedule_pick("Run now", "hero-play-mini", "run_now", id, :act),
        %{
          label: if(schedule.enabled, do: "Pause schedule", else: "Resume schedule"),
          icon: pause_icon(schedule.enabled),
          on_pick: JS.push("set_enabled", value: %{id: id, enabled: not schedule.enabled})
        },
        schedule_pick("Delete schedule", "hero-trash-mini", "delete", id, :danger)
      ])
    end
  end

  defp schedule_context("command-" <> id, params, %{routines: routines}) do
    with %{command: r, run: run} = row <-
           Enum.find(routines, &match?(%{command: %{id: ^id}}, &1)) do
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
        icon: pause_icon(r.enabled),
        on_pick: JS.push("enable_command", value: %{id: id, enabled: not r.enabled})
      }

      own_context(
        row,
        params,
        r.name,
        [
          %{
            label: "Open",
            icon: "hero-arrow-right-mini",
            navigate: linked_path(row) || Routine.path(r)
          },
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
          do: [schedule_pick("Keep timer", "hero-play-mini", "keep_watch", id, :act)],
          else: []

      row_context(
        params,
        watch.label,
        open ++ keep ++ [schedule_pick("Stop timer", "hero-stop-mini", "stop_watch", id, :danger)]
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

  defp own_context(row, params, name, picks) do
    picks = if row[:instance], do: Enum.reject(picks, &(&1.label in @own_picks)), else: picks
    row_context(params, name, picks)
  end

  defp schedule_pick(label, icon, event, id, group),
    do: %{label: label, icon: icon, group: group, on_pick: JS.push(event, value: %{id: id})}

  defp agent_options(page, selected) do
    options = if page.ok?, do: page.result.agent_choices, else: []

    if selected != "" and not List.keymember?(options, selected, 1),
      do: [{"Selected agent", selected} | options],
      else: options
  end

  defp project_options(page, selected) do
    options = if page.ok?, do: page.result.projects, else: []

    if selected != "" and not List.keymember?(options, selected, 1),
      do: [{"Selected project", selected} | options],
      else: options
  end

  defp schedule_failure(assigns) do
    ~H"""
    <.failure id="schedules-failed" failure={problem(@reason)} class="mb-4">
      {@message}
      <:retry>
        <.button intent={:secondary} size="sm" phx-click="retry">Retry</.button>
      </:retry>
    </.failure>
    """
  end

  ## Render

  @impl Phoenix.LiveView
  def render(assigns) do
    assigns =
      assign(assigns,
        now: DateTime.utc_now(),
        starters: @starters,
        filtered?: assigns.filters != @no_filters,
        agent_options: agent_options(assigns.page, assigns.filters["agent"]),
        project_options: project_options(assigns.page, assigns.filters["project"]),
        list_class:
          "divide-y divide-line desk:rounded-xl desk:border desk:border-line desk:bg-raised"
      )

    ~H"""
    <Layouts.app
      chords={@chords}
      flash={@flash}
      look={@look}
      nav_active={@nav_active}
      current_path={@current_path}
      waiting={@waiting}
    >
      <.page id="schedules-page">
        <.page_head crumbs={@crumbs} title={Nav.place(:schedules).label}>
          <:actions>
            <.page_ask_button id="schedules-ask" />
            <.button id="open-prs" intent={:tertiary} navigate="/prs">
              Pull requests
            </.button>
            <.button
              id="schedule-new"
              intent={if @sheet || @command_sheet, do: :secondary, else: :primary}
              phx-click="new"
            >
              <.icon name="hero-plus" class="size-4" /> New schedule
            </.button>
          </:actions>
        </.page_head>
        <.watches_tabs
          :if={Events.shown?()}
          tab={:schedules}
          count={@page.ok? && @page.result.subscriptions}
        />

        <.filter_bar
          id="schedules-filters"
          form={to_form(@filters, as: nil)}
          source={@filtered? or (@page.ok? and (@page.result.has_rows? or @page.result.filtered?))}
          clear={JS.push("clear_filters")}
          phx-change="filter"
        >
          <:filter
            :if={@domain_focus == :all}
            field={:domain}
            label="Domain"
            options={[{"All domains", ""}, {"Work", "work"}, {"Personal", "personal"}]}
          />
          <:filter
            :if={length(@project_options) > 1 or @filters["project"] != ""}
            field={:project}
            label="Project"
            options={[{"Every project", ""} | @project_options]}
          />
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
            :if={length(@agent_options) > 1 or @filters["agent"] != ""}
            field={:agent}
            label="Agent"
            options={[{"Every agent", ""} | @agent_options]}
          />
        </.filter_bar>
        <.linked_note
          :for={{name, text} <- linked_notes(@linked)}
          name={name}
          text={text}
        />
        <.zone_note linked?={Enum.any?(@linked, &match?({_name, %{rows: %{routines: [_ | _]}}}, &1))} />
        <.async_result :let={page} assign={@page}>
          <:loading>
            <p id="schedules-loading" class="flex items-center gap-2 px-1 text-body-sm text-graphite">
              <.spinner /> Reading schedules
            </p>
          </:loading>
          <:failed :let={reason}>
            <.schedule_failure reason={reason} message="Could not read the schedules." />
          </:failed>
          <.schedule_failure
            :if={@page.failed}
            reason={@page.failed}
            message="Could not refresh schedules. Showing the last results."
          />
          <.row_menus
            id="schedules-menus"
            rows="li:is([id^=routine-], [id^=command-], [id^=starter-], [id^=watch-], [id^=pr-watch-], [id^=maintenance-])"
            class={["grid grid-cols-1 gap-8", @page.loading && "opacity-50"]}
            aria-busy={to_string(!!@page.loading)}
            inert={@page.loading}
          >
            <.empty_state :if={page.no_matches?} id="schedules-empty" icon="hero-funnel">
              No schedules match these filters. Change or clear them to see more.
            </.empty_state>

            <section
              :if={!page.no_matches?}
              id="routines"
              aria-labelledby="routines-title"
              class="grid grid-cols-1 gap-2"
            >
              <.section_head id="routines-title" title="Routines" count={page.routines_count} />
              <%= cond do %>
                <% page.starters? and !@page.failed -> %>
                  <p id="routines-empty" class="px-1 text-body-sm text-ink-2">
                    No routines yet. Start from one of these or make your own.
                  </p>
                  <ul class={@list_class}>
                    <.starter_row
                      :for={starter <- @starters}
                      starter={starter}
                      agent={Enum.find(page.agents, &(&1.id == page.default_agent))}
                    />
                  </ul>
                <% page.routines_count == 0 -> %>
                  <p id="routines-empty" class="px-1 text-body-sm text-ink-2">
                    <%= if page.filtered? do %>
                      No routines match these filters.
                    <% else %>
                      No routines yet. Use New schedule to create one.
                    <% end %>
                  </p>
                <% true -> %>
                  <ul
                    id="routines-list"
                    phx-update="stream"
                    data-rows
                    class={@list_class}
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

            <section
              :if={!page.no_matches?}
              id="agent-watches"
              aria-labelledby="agent-watches-title"
              class="grid grid-cols-1 gap-2"
            >
              <.section_head
                id="agent-watches-title"
                title="Timers"
                count={page.watch_total}
              />
              <p
                :if={page.watches_count == 0}
                id="agent-watches-empty"
                class="px-1 text-body-sm text-ink-2"
              >
                <%= if page.filtered? do %>
                  No timers match these filters.
                <% else %>
                  No agent has set a timer. Ask an agent to check back on something.
                <% end %>
              </p>
              <ul
                :if={page.watches_count > 0}
                id="agent-watches-list"
                phx-update="stream"
                data-rows
                class={@list_class}
              >
                <.watch_row
                  :for={{_dom_id, watch} <- @streams.watches}
                  watch={watch}
                  focus={@domain_focus}
                  now={@now}
                />
              </ul>
              <nav
                :if={page.watch_pages > 1}
                aria-label="Timers"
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
                <span
                  id="watches-position"
                  aria-live="polite"
                  class="text-meta font-semibold text-graphite tabular-nums"
                >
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

            <section
              :if={!page.no_matches?}
              id="pr-watches"
              aria-labelledby="pr-watches-title"
              class="grid grid-cols-1 gap-2"
            >
              <.section_head id="pr-watches-title" title="PR watches" count={page.pr_total} />
              <p
                :if={page.prs_count == 0}
                id="pr-watches-empty"
                class="px-1 text-body-sm text-ink-2"
              >
                <%= if page.filtered? do %>
                  No PR watches match these filters.
                <% else %>
                  No pull request is being watched. An agent watches its own after it opens one.
                <% end %>
              </p>
              <ul
                :if={page.prs_count > 0}
                id="pr-watches-list"
                phx-update="stream"
                data-rows
                class={@list_class}
              >
                <.pr_row
                  :for={{_dom_id, pr} <- @streams.prs}
                  pr={pr}
                  focus={@domain_focus}
                  now={@now}
                />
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
                <span
                  id="pr-watches-position"
                  aria-live="polite"
                  class="text-meta font-semibold text-graphite tabular-nums"
                >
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

            <section
              id="maintenance"
              aria-labelledby="maintenance-title"
              class="grid grid-cols-1 gap-2"
            >
              <.section_head id="maintenance-title" title="Maintenance" />
              <p
                :if={page.maintenance == []}
                id="maintenance-empty"
                class="px-1 text-body-sm text-ink-2"
              >
                Not scheduled on this machine.
              </p>
              <ul
                :if={page.maintenance != []}
                class={@list_class}
              >
                <.maintenance_row :for={row <- page.maintenance} row={row} now={@now} />
              </ul>
              <.not_listed
                id="maintenance-not-listed"
                what="Maintenance jobs"
                machines={jobless(@linked)}
                class="px-1"
              />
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
        at={@command_sheet.at}
        running?={@command_sheet.running?}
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
