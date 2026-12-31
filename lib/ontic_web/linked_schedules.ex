defmodule OnticWeb.LinkedSchedules do
  @moduledoc """
  The routines and watches of linked machines on /schedules
  (ontic.web.shell.req.linked_schedules).

  `OnticWeb.Peer.SchedulesController` answers with `answer/1` and `run/2`, in the
  domains the link serves. `read/1` and `act/2` ask it from the other side. What comes
  back takes the shape `OnticWeb.SchedulesLive.read/5` gives its own rows, with the
  machine's name as `instance` and an id that names the machine too, so the same
  components draw both. Only what a row shows crosses with the rows: no prompt, no script and no
  folder.

  A prompt with its runs (`routine/2`) and the page of a command with a log (`command/4`) are
  asked for one at a time, when the owner opens them.

  PR watches are in the snapshot already, and `Ontic.Fleet.Remote` stops them.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Agents, CommandRoutines, Instances, Repo, Schedules, Threads, Watches}
  alias Ontic.CommandRoutines.{Environment, Routine, Run}
  alias Ontic.Fleet.{Remote, Shown}
  alias Ontic.Projects.{Project, Shared}
  alias Ontic.Schedules.Schedule
  alias Ontic.Watches.Watch
  alias Ontic.Workers.Worker
  alias OnticWeb.Components.CommandComponents
  alias OnticWeb.{CommandPage, DomainFocus, LinkedAsk, LinkedSubscriptions, SchedulesLive}

  import LinkedAsk, only: [struct_of: 3]

  @path "/peer/v1/operator/schedules"

  @schedule ~w(id name domain cron delivery enabled next_run_at inserted_at
               runs_count runs_since)a
  @sent ~w(id status error thread_id started_at)a
  @command ~w(id name domain cron enabled pause_note next_run_at failing_since inserted_at
              runs_count runs_since)a
  @run ~w(id attempt pid started_at retry_at stop_requested_at stopped_by finished_at outcome
          exit_code reason last_line result time_limit_minutes)a
  @watch ~w(id kind status domain label stop_condition next_run_at interval_seconds backoff
            max_interval_seconds runs_count max_runs quiet_streak held budget_until budget_count
            inserted_at)a

  # What the page of a command and the history of a prompt show beyond a row.
  @command_page @command ++
                  ~w(paused_by agent_id proposed_by_agent_id failed_runs missed_runs last_success_at
                     failure_told_at told_at script folder environment time_limit_minutes
                     retries retry_minutes instruction delivery)a
  @listed ~w(id routine_id trigger asked_by_agent_id scheduled_for inserted_at attempt retries pid
             started_at retry_at stop_requested_at stopped_by finished_at outcome exit_code reason)a
  @picked @listed ++
            ~w(name script folder environment time_limit_minutes restarts slots_passed last_line
               result tell tell_note told_at tell_thread_id tell_error seen_at)a
  @form ~w(name cron agent_id delivery)a
  @history ~w(id status error thread_id trigger started_at)a

  @job ~w(key name cron status at error)a

  @said 300

  @typedoc "What a machine shows: its rows, or why there are none."
  @type rows :: %{
          routines: [map()],
          watches: [map()],
          maintenance: [map()] | nil,
          subscriptions: [:work | :personal]
        }

  ## The machine that answers

  @doc """
  The routines and watches here that a link for `domains` shares, as JSON-ready maps, each
  with the domain it is shared under.
  """
  @spec answer([:work | :personal]) :: map()
  def answer(domains) do
    %{routines: routines, watches: watches} = SchedulesLive.own_rows()
    rows = routines ++ watches
    domain = rows |> Enum.map(&thing/1) |> domains(domains)
    rows = for row <- rows, shared = domain[thing(row).id], do: put_domain(row, shared)
    one = if match?([_one], Enum.uniq(domains)), do: hd(domains)
    unnamed = Shared.unnamed(one, for(%{by: %{key: id}} <- rows, do: id))
    strange = strange(one, rows)

    %{
      "routines" => for(%{schedule: _} = row <- rows, do: routine_json(row)),
      "commands" =>
        for(%{command: _} = row <- rows, do: row |> without(strange) |> command_json(unnamed)),
      "watches" => for(%{watch: _} = row <- rows, do: watch_json(row, unnamed)),
      "maintenance" => for(row <- Schedules.maintenance(), do: job_json(row, domains)),
      # For the number at the other tab of Watches.
      "subscriptions" => LinkedSubscriptions.open_domains(domains)
    }
  end

  @doc """
  A line of Ontic's own nightly work, which has no domain. Its details name parts of Ontic and stay
  here. Why it failed can name a folder or a project, so a link for one domain hears only where the
  reason is.
  """
  @spec job_json(map(), [:work | :personal]) :: map()
  def job_json(row, domains) do
    job = Map.take(row, @job)

    if job.error == nil or length(Enum.uniq(domains)) == 2,
      do: job,
      else: %{job | error: "The reason is on #{Instances.name()}."}
  end

  # The slugs of the agents that stopped a run or paused a command, whose own project the link
  # may not see.
  defp strange(one, rows) do
    slugs =
      for %{command: command, runs: runs, run: run} <- rows,
          slug <- [command.paused_by | Enum.map(List.wrap(run) ++ runs, & &1.stopped_by)],
          slug not in [nil, "owner"],
          uniq: true,
          do: slug

    agents =
      if one && slugs != [],
        do:
          Repo.all(from a in Agents.Agent, where: a.slug in ^slugs, select: map(a, [:id, :slug])),
        else: []

    unnamed = Shared.unnamed(one, Enum.map(agents, & &1.id))
    for agent <- agents, agent.id in unnamed, into: MapSet.new(), do: agent.slug
  end

  defp without(%{command: command, run: run, runs: runs} = row, strange) do
    nameless = fn run ->
      if run && run.stopped_by in strange,
        do: %{run | stopped_by: "agent", reason: "Stopped by an agent."},
        else: run
    end

    paused = if command.paused_by in strange, do: "another agent", else: row.paused_by
    %{row | run: nameless.(run), runs: Enum.map(runs, nameless), paused_by: paused}
  end

  defp thing(%{schedule: schedule}), do: schedule
  defp thing(%{command: command}), do: command
  defp thing(%{watch: watch}), do: watch

  defp put_domain(%{schedule: s} = row, domain), do: %{row | schedule: %{s | domain: domain}}
  defp put_domain(%{command: r} = row, domain), do: %{row | command: %{r | domain: domain}}
  defp put_domain(%{watch: w} = row, domain), do: %{row | watch: %{w | domain: domain}}

  @doc """
  The domain a routine or a watch is shared under on a link for one domain, or nil when it
  is not. Home's row of it follows the same rule (`OnticWeb.Peer.Scope.row_domain/2`).
  """
  @spec domain(Schedule.t() | Watch.t()) :: :work | :personal | nil
  def domain(thing), do: domain_of(thing, read_places([thing]), true)

  @doc """
  The domain of each thing a link for `domains` shares, by its id. A thing keeps the domain of
  a login, but its project counts first, as it is now: its own, that of the thread or worker it
  wakes and that of its agent. Where those differ, and for Ontic's own agents, it has none. A
  link for one domain does not share what has none.
  """
  @spec domains([Schedule.t() | Watch.t()], [:work | :personal]) :: map()
  def domains(things, domains) do
    read = read_places(things)
    one? = match?([_one], Enum.uniq(domains))

    for thing <- things,
        domain = domain_of(thing, read, one?),
        domain in domains,
        into: %{},
        do: {thing.id, domain}
  end

  defp read_places(things) do
    wakes = fn type -> for %Watch{target_type: ^type, target_id: id} <- things, do: id end
    threads = Repo.all(from t in Threads.Thread, where: t.id in ^wakes.(:thread))
    workers = Repo.all(from w in Worker, where: w.ticket_ref in ^wakes.(:worker))
    asked = for %{agent_id: "" <> _ = id} <- things ++ threads, do: id

    %{
      projects: Repo.all(from p in Project, select: map(p, [:id, :domain, :lead_agent_id])),
      threads: Map.new(threads, &{&1.id, &1}),
      workers: Map.new(workers, &{&1.ticket_ref, &1}),
      agents: Agents.by_ids(wakes.(:agent) ++ asked)
    }
  end

  defp domain_of(thing, read, one?) do
    {wakes, agent, login} = woken(thing, read)
    ids = [thing.project_id, wakes && wakes.project_id, agent && agent.project_id]
    its? = &(&1.id in ids or (agent != nil and &1.lead_agent_id == agent.id))
    own? = agent != nil and agent.slug in DomainFocus.own_agents()

    case Enum.uniq(for p <- read.projects, its?.(p), do: p.domain) do
      [domain] -> domain
      [] when not own? -> login
      _none_or_both -> if not one?, do: login
    end
  end

  # What a thing wakes: the thread or worker, the agent, and the domain of the login. A thread
  # in a project is that project's, whoever answers in it.
  defp woken(%Watch{target_type: :thread, target_id: id} = watch, read) do
    case read.threads[id] do
      nil ->
        {nil, nil, watch.domain}

      %{project_id: nil} = thread ->
        {thread, read.agents[thread.agent_id], Threads.domain(thread)}

      thread ->
        {thread, nil, watch.domain}
    end
  end

  defp woken(%Watch{target_type: :worker, target_id: ref} = watch, read) do
    worker = read.workers[ref]
    {worker, nil, (worker && worker.domain) || watch.domain}
  end

  defp woken(%Watch{target_id: id} = watch, read), do: {nil, read.agents[id], watch.domain}
  defp woken(routine, read), do: {nil, read.agents[routine.agent_id], routine.domain}

  defp routine_json(%{schedule: schedule, agent: agent, last: last} = row) do
    %{
      "schedule" => Map.take(schedule, @schedule),
      "project" => project_json(row),
      "agent" => agent.name,
      "agent_slug" => agent[:slug],
      "mark" => pick(agent.mark),
      "last" => last && Map.take(last, @sent)
    }
  end

  defp command_json(%{command: command} = row, unnamed) do
    %{
      "command" => Map.take(command, @command),
      "project" => project_json(row),
      "run" => row.run && run_json(row.run),
      "runs" => Enum.map(row.runs, &run_json/1),
      "line" => row.line && String.slice(row.line, 0, @said),
      "tells" => row.tells,
      "asks" => row.asks,
      "agent" => agent_json(row.by, unnamed),
      "paused_by" => row.paused_by
    }
  end

  # The line shows the first line of a result, never the rest.
  defp run_json(run) do
    said = CommandComponents.headline(run.result)
    %{Map.take(run, @run) | result: said && String.slice(said, 0, @said)}
  end

  defp watch_json(%{watch: watch} = row, unnamed) do
    %{
      "watch" => Map.take(watch, @watch),
      "project" => project_json(row),
      "name" => row.name,
      "agent" => agent_json(row.by, unnamed),
      "mark" => pick(row.mark),
      "thread" => row.path && String.replace_prefix(row.path, "/chat/", "")
    }
  end

  # Its place is one the link shares, or the row would not be here.
  defp project_json(%{project: %{slug: slug, name: name}}), do: %{"slug" => slug, "name" => name}
  defp project_json(_none), do: nil

  # Whose row it is, unless the link may not see that agent's own project.
  defp agent_json(%{key: id, slug: slug, name: name}, unnamed),
    do: if(id not in unnamed, do: %{"slug" => slug, "name" => name})

  defp agent_json(nil, _unnamed), do: nil

  defp pick(%{shape: shape, hue: hue}), do: %{"shape" => shape, "hue" => hue}
  defp pick(_mark), do: nil

  @doc "The prompt and the newest runs of the routine `id` here, for a link for `domains`."
  @spec told_routine(String.t(), [:work | :personal]) :: {:ok, map()} | {:error, String.t()}
  def told_routine(id, domains) do
    with {:ok, schedule, _domain} <- shared("routine", id, domains) do
      runs = Schedules.runs(schedule.id)

      {:ok,
       %{
         "prompt" => schedule.prompt,
         "runs" => Enum.map(runs, &Map.take(&1, @history)),
         "schedule" => Map.take(schedule, @form)
       }}
    end
  end

  @doc """
  The page of the command `id` here, for a link for `domains`. `params` pick a `run` and `earlier`
  lines of its log. No value of its environment crosses, only the names. Over a link for one domain
  a folder goes by its name, and an agent whose own project the link may not see has none.
  """
  @spec told_command(String.t(), map(), [:work | :personal]) ::
          {:ok, map()} | {:error, String.t()}
  def told_command(id, params, domains) do
    with {:ok, command, domain} <- shared("command", id, domains),
         {%{} = page, tail} <- CommandPage.read(id, params["run"], params["earlier"] == "true") do
      one = if match?([_one], Enum.uniq(domains)), do: hd(domains)
      row = %{command: command, run: page.run, runs: page.runs, paused_by: page.paused_by}
      row = without(row, strange(one, [row]))
      unnamed = Shared.unnamed(one, Map.keys(page.people))

      {:ok,
       %{
         "routine" =>
           %{page.routine | domain: domain} |> Map.take(@command_page) |> crossing(one, true),
         "run" => row.run && row.run |> unnamed_run(one, unnamed) |> run_page(one),
         "runs" =>
           for(run <- row.runs, do: run |> unnamed_run(one, unnamed) |> Map.take(@listed)),
         "gone" => page.gone?,
         "usual_ms" => page.usual_ms,
         "paused_by" => row.paused_by,
         "updating" => page.updating?,
         "people" =>
           for {id, %{name: name, mark: mark}} <- page.people do
             if id in unnamed,
               do: %{"id" => id, "name" => "Another agent"},
               else: %{"id" => id, "name" => name, "mark" => pick(mark)}
           end,
         "log" =>
           tail &&
             %{"text" => tail.text, "more" => tail.more?, "cut" => tail.cut?}
             |> Map.merge(%{"bytes" => tail.bytes, "at" => tail.at})
       }}
    else
      nil -> gone()
      {:error, _why} = error -> error
    end
  end

  # What an ended run keeps of its environment are the names already.
  defp run_page(run, one), do: run |> Map.take(@picked) |> crossing(one, Run.open?(run))

  defp crossing(fields, one, values?) do
    folder = if one, do: Path.basename(fields.folder), else: fields.folder
    names = if values?, do: Environment.names(fields.environment), else: fields.environment
    %{fields | folder: folder, environment: names}
  end

  # Whom an unnamed agent's run told, and where, says who it is.
  defp unnamed_run(run, nil, _unnamed), do: run

  defp unnamed_run(run, _one, unnamed) do
    run = Run.unnamed(run)

    if run.asked_by_agent_id in unnamed,
      do: %{run | tell_thread_id: nil, tell_error: nil},
      else: run
  end

  @doc "The routine or command `id` here with its domain, when a link for `domains` shares it."
  @spec shared(String.t(), term(), [:work | :personal]) ::
          {:ok, struct(), :work | :personal} | {:error, String.t()}
  def shared(kind, id, domains) when is_binary(id) do
    with %{} = row <- found(kind, id),
         %{} = shared <- domains([row], domains),
         domain when domain != nil <- shared[row.id] do
      {:ok, row, domain}
    else
      nil -> gone()
    end
  end

  def shared(_kind, _id, _domains), do: gone()

  @doc """
  Does what the owner asked for from a linked machine: `kind` and `id` name the row and
  `action` is run, on, off, stop, send_again, keep, delete or restore. A row the link does not share
  reads as gone.
  """
  @spec run(map(), [:work | :personal]) :: :ok | {:error, String.t()}
  def run(%{"kind" => kind, "id" => id, "action" => action} = params, domains)
      when is_binary(id) do
    row = if action == "restore", do: kept(kind, id), else: found(kind, id)

    if row && domains([row], domains)[row.id],
      do: do_it(row, action, params),
      else: gone()
  end

  def run(_params, _domains), do: {:error, "Name a routine or a watch, and what to do."}

  defp found("routine", id), do: standing(Schedules.get(id))
  defp found("command", id), do: standing(CommandRoutines.get(id))
  defp found("watch", id), do: Enum.find(Watches.list(include_paused: true), &(&1.id == id))
  defp found(_kind, _id), do: nil

  # A deleted one is kept for a day.
  defp kept("routine", id), do: Schedules.get(id)
  defp kept("command", id), do: CommandRoutines.get(id)
  defp kept(_kind, _id), do: nil

  defp standing(%{deleted_at: nil} = row), do: row
  defp standing(_gone), do: nil

  defp do_it(%Schedule{} = schedule, "run", _params), do: done(Schedules.run_now(schedule))
  defp do_it(%Schedule{} = schedule, "delete", _params), do: done(Schedules.delete(schedule))
  defp do_it(%Schedule{id: id}, "restore", _params), do: done(Schedules.restore(id))
  defp do_it(%Routine{} = routine, "delete", _params), do: done(CommandRoutines.delete(routine))
  defp do_it(%Routine{id: id}, "restore", _params), do: done(CommandRoutines.restore(id))

  defp do_it(%Schedule{} = schedule, action, _params) when action in ["on", "off"],
    do: done(Schedules.set_enabled(schedule, action == "on"))

  defp do_it(%Routine{} = routine, "run", _params),
    do: done(CommandRoutines.run_now(routine, :owner))

  defp do_it(%Routine{} = routine, action, _params) when action in ["on", "off"],
    do: done(CommandRoutines.set_enabled(routine, action == "on", by: "owner"))

  defp do_it(%Routine{id: id}, action, %{"run" => run})
       when is_binary(run) and action in ["stop", "send_again"] do
    case CommandRoutines.get_run(run) do
      %Run{routine_id: ^id} when action == "stop" -> done(CommandRoutines.stop(run, :owner))
      %Run{routine_id: ^id} -> done(CommandRoutines.send_again(run))
      _another -> gone()
    end
  end

  defp do_it(%Watch{id: id}, "stop", _params), do: done(Watches.cancel_by_owner(id))
  defp do_it(%Watch{id: id}, "keep", _params), do: done(Ontic.Jobs.WatchReaper.keep(id))
  defp do_it(_row, _action, _params), do: {:error, "#{Instances.name()} cannot do that."}

  defp done(:ok), do: :ok
  defp done({:ok, _row}), do: :ok
  defp done({:error, {:running, _run}}), do: {:error, "It is already running."}
  defp done({:error, {:refused, why}}), do: {:error, why}
  defp done({:error, gone}) when gone in [:ended, :not_active, :not_paused], do: gone()
  defp done({:error, _why}), do: {:error, "#{Instances.name()} could not do that."}

  defp gone, do: {:error, "That is not there any more."}

  ## The machine that asks

  @doc "Every linked machine, with nil when it can be asked now, else why its rows are not here."
  @spec machines() :: [{String.t(), String.t() | nil}]
  def machines,
    do: LinkedAsk.machines("schedules", "schedules", "routines and agent watches")

  @doc "The routines and watches of the machine `name`, or why there are none."
  @spec read(String.t()) :: {:ok, rows()} | {:error, String.t()}
  def read(name) do
    with %{allowed_domains: domains} <- Shown.get(name),
         {:ok, body} <- LinkedAsk.get(name, @path) do
      {:ok, rows(name, domains, body)}
    else
      nil -> {:error, LinkedAsk.away(name, "schedules")}
      {:error, why} -> {:error, LinkedAsk.unread(name, why, "schedules")}
    end
  end

  @doc "The prompt and the newest runs of the routine `id` on the machine `name`."
  @spec routine(String.t(), String.t()) ::
          {:ok, %{prompt: String.t() | nil, runs: [Schedules.Run.t()], schedule: Schedule.t()}}
          | {:error, String.t()}
  def routine(name, id) do
    case detail(name, "routines", id, []) do
      {:ok, body} ->
        runs = for run <- List.wrap(body["runs"]), do: struct_of(%Schedules.Run{}, run, @history)
        prompt = if is_binary(body["prompt"]), do: body["prompt"]
        schedule = struct_of(%Schedule{prompt: prompt}, body["schedule"] || %{}, @form)
        {:ok, %{prompt: prompt, runs: whole(runs), schedule: schedule}}

      {_error_or_gone, why} ->
        {:error, why}
    end
  end

  @doc """
  The page of the command `id` on the machine `name`, as `OnticWeb.CommandPage.read/3` answers one
  of this machine. `gone` says that the machine has none for this link, so what was shown of it has
  to go, and `error` that it could not be asked now.
  """
  @spec command(String.t(), String.t(), String.t() | nil, boolean()) ::
          {CommandPage.page(), Ontic.CommandRoutines.Log.tail() | nil}
          | {:gone | :error, String.t()}
  def command(name, id, run, earlier?) do
    params = [{:earlier, earlier?} | if(run, do: [run: run], else: [])]

    with {:ok, body} <- detail(name, "commands", id, params),
         %{allowed_domains: domains} <- Shown.get(name),
         %{domain: domain, script: "" <> _} = routine <-
           struct_of(%Routine{}, body["routine"] || %{}, @command_page),
         true <- domain in domains do
      run = if is_map(body["run"]), do: struct_of(%Run{}, body["run"], @picked)
      runs = for run <- List.wrap(body["runs"]), do: struct_of(%Run{}, run, @listed)

      {%{
         routine: routine,
         runs: whole(runs),
         run: run && List.first(whole([run])),
         gone?: body["gone"] == true,
         usual_ms: if(is_integer(body["usual_ms"]), do: body["usual_ms"]),
         people:
           for(
             %{"id" => id, "name" => "" <> _ = person} = json <- List.wrap(body["people"]),
             into: %{},
             do: {id, %{name: person, mark: Remote.mark_of(json["mark"]) || :unknown}}
           ),
         paused_by: if(is_binary(body["paused_by"]), do: body["paused_by"]),
         updating?: body["updating"] == true
       }, log(body["log"])}
    else
      {kind, why} when kind in [:gone, :error] -> {kind, why}
      # The link does not serve its domain here, or not any more.
      _other_domain -> {:gone, "That is not there any more."}
    end
  end

  defp whole(runs), do: Enum.filter(runs, & &1.id)

  @doc "The end of a run's log as a machine sent it, and an empty one where it sent none."
  @spec log(term()) :: Ontic.CommandRoutines.Log.tail()
  def log(json) do
    json = if is_map(json), do: json, else: %{}

    %{
      text: if(is_binary(json["text"]), do: json["text"], else: ""),
      more?: json["more"] == true,
      cut?: json["cut"] == true,
      bytes: if(is_integer(json["bytes"]), do: json["bytes"], else: 0),
      at: time(json["at"])
    }
  end

  # The id can come from the address of a page.
  defp detail(name, kind, id, params) do
    what = "prompts, run histories and logs"
    path = "#{@path}/#{kind}/#{URI.encode(id, &URI.char_unreserved?/1)}"

    with %{^name => nil} <- Map.new(LinkedAsk.machines("schedule_details", what, what)),
         {:ok, body} <- LinkedAsk.get(name, path, params) do
      {:ok, body}
    else
      %{^name => why} -> {:error, why}
      %{} -> {:gone, LinkedAsk.away(name, what)}
      {:error, {:refused, why}} -> {:gone, why}
      {:error, why} -> {:error, LinkedAsk.unread(name, why, what)}
    end
  end

  @doc "Sends the owner's tap to the machine of `row`. It is never sent twice."
  @spec act(map(), map()) :: :ok | {:error, String.t()}
  def act(%{instance: name}, params) do
    case LinkedAsk.post(name, @path, params) do
      {:ok, _done} -> :ok
      {:error, why} -> {:error, LinkedAsk.undone(name, why)}
    end
  end

  defp rows(name, domains, body) do
    routines =
      for %{"schedule" => %{"id" => id} = json} = row <- List.wrap(body["routines"]),
          schedule = struct_of(%Schedule{runs_count: nil}, json, @schedule),
          schedule.domain in domains do
        %{
          instance: name,
          remote_id: id,
          schedule: %{schedule | id: Remote.key(name, id)},
          agent: %{
            name: text(row["agent"]),
            slug: slug(row["agent_slug"]),
            mark: Remote.mark_of(row["mark"]) || :unknown
          },
          by: by(%{"slug" => row["agent_slug"], "name" => row["agent"]}),
          last: row["last"] && struct_of(%Schedules.Run{}, row["last"], @sent),
          project: project(name, row),
          domain: schedule.domain
        }
      end

    commands =
      for %{"command" => %{"id" => id} = json} = row <- List.wrap(body["commands"]),
          command = struct_of(%Routine{runs_count: nil}, json, @command),
          command.domain in domains do
        %{
          instance: name,
          remote_id: id,
          command: %{command | id: Remote.key(name, id)},
          run: row["run"] && struct_of(%Run{}, row["run"], @run),
          runs: for(run <- List.wrap(row["runs"]), do: struct_of(%Run{}, run, @run)),
          line: row["line"],
          tells: row["tells"],
          asks: asks(row["asks"]),
          by: by(row["agent"]),
          paused_by: row["paused_by"],
          project: project(name, row),
          domain: command.domain
        }
      end

    watches =
      for %{"watch" => %{"id" => id} = json} = row <- List.wrap(body["watches"]),
          watch = struct_of(%Watch{}, json, @watch),
          watch.domain in domains do
        %{
          instance: name,
          remote_id: id,
          watch: %{watch | id: Remote.key(name, id)},
          by: by(row["agent"]),
          project: project(name, row),
          name: text(row["name"]),
          title: text(row["name"]),
          mark: Remote.mark_of(row["mark"]) || :unknown,
          path: if(is_binary(row["thread"]), do: Remote.thread_path(name, row["thread"]))
        }
      end

    subscriptions =
      for name <- List.wrap(body["subscriptions"]),
          domain <- domains,
          to_string(domain) == name,
          do: domain

    %{
      routines: routines ++ commands,
      watches: watches,
      # nil from an older Ontic, which does not send them.
      maintenance: if(is_list(body["maintenance"]), do: jobs(name, body["maintenance"])),
      subscriptions: subscriptions
    }
  end

  defp jobs(machine, rows) do
    for %{"key" => "" <> _ = key, "name" => "" <> _ = name, "cron" => "" <> _ = cron} = row <-
          rows do
      at = time(row["at"])
      status = if at, do: %{"done" => :done, "stuck" => :stuck}[row["status"]]

      %{
        key: Remote.key(machine, key),
        job: key,
        instance: machine,
        name: name,
        cron: cron,
        status: status,
        at: at,
        error: if(is_binary(row["error"]), do: row["error"])
      }
    end
  end

  defp time(json), do: struct_of(%Run{}, %{"told_at" => json}, [:told_at]).told_at

  # A machine on an older Ontic does not say which project a row has.
  defp project(machine, %{"project" => %{"slug" => "" <> _ = slug, "name" => "" <> _ = name}}),
    do: %{key: Remote.key(machine, slug), slug: slug, name: name, instance: machine}

  defp project(_machine, %{"project" => nil}), do: nil
  defp project(_machine, _older), do: :unknown

  defp asks(%{"name" => "" <> _ = name, "slug" => "" <> _ = slug}), do: %{name: name, slug: slug}
  defp asks(_nobody), do: nil

  # Whose row it is, for the Agent filter. An older Ontic does not say it.
  defp by(%{"slug" => slug, "name" => name})
       when is_binary(slug) and slug != "" and is_binary(name),
       do: %{slug: slug, name: name}

  defp by(_older), do: nil

  defp slug("" <> _ = slug) when slug != "", do: slug
  defp slug(_none), do: nil

  defp text(value) when is_binary(value), do: value
  defp text(_none), do: "Unknown agent"

  @doc "The PR watches that run on the linked machines in reach, from their snapshots."
  @spec prs() :: [map()]
  def prs do
    for %{down: false, watches: watches, instance: name} <- Remote.pr_watches(),
        w <- watches,
        w.status in [:active, :paused, :errored] do
      %{
        instance: name,
        remote_id: w.remote_id,
        by: by(w.target_agent),
        project:
          if(w.project,
            do: project(name, %{"project" => %{"slug" => w.project, "name" => w.project}}),
            else: :unknown
          ),
        title: w.target_name,
        mark: w.target_mark || :remote,
        path: w.target_path,
        watch:
          Map.put(w, :error, if(w.has_error, do: "#{name} could not check this pull request."))
      }
    end
  end
end
