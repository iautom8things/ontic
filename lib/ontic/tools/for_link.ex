defmodule Ontic.Tools.ForLink do
  @moduledoc """
  The reads of agents' tools that this machine answers for an agent on a linked one
  (ontic.tools.reads_elsewhere). `tools/0` is the whole list. They come in at
  `GET /peer/v1/agent/tools/:tool` or over the stream that the other machine holds open
  (`Ontic.Fleet.Line`), and `Ontic.Tools.Status.Elsewhere.read/5` asks for them.

  A `:work_only` caller, or a personal one, sees what its domain reads here. `:link` is the one
  domain that the link serves, if it serves one. Then only what is known to be of that domain
  goes out, and of a project of the other one that the owner opened to it
  (`Ontic.Projects.Shared`) its name and its lead. What stays closed reads as what is not here.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{
    Bw,
    Domains,
    Flows,
    HostCatalog,
    Memory,
    Projects,
    PrWatcher,
    Repo,
    Secrets,
    Watches
  }

  alias Ontic.Accounts.UserToken
  alias Ontic.Agents.{Agent, Version}
  alias Ontic.Helpers.Guest
  alias Ontic.HostCatalog.Mcp
  alias Ontic.Memory.Linked
  alias Ontic.Ontology.Fact
  alias Ontic.Projects.{Project, Shared}
  alias Ontic.Tools
  alias Ontic.Tools.{Logs, Render, Schema, Status}
  alias Ontic.Tools.Routines.Saved
  alias Ontic.Tools.Status.Machine
  alias OnticWeb.{DomainFocus, LinkedSchedules}
  alias OnticWeb.Peer.Scope

  @tools ~w(projects.list status.project status.agents agents.get recall
             bw.list bw.show bw.history
             pr.status flows.status watches.list routines.list routines.read
             status.machine logs.files logs.read
             status.since shared.list)

  # What this Ontic itself asks for the helpers that its agents have here. No agent calls it.
  @own ~w(helpers.asked)

  # A query carries them as words.
  @flags ~w(all include_unopened_repos)

  @recall_limit 8
  @recall_max 30
  @question_max 2_000

  @doc "The tools that read here for an agent on another machine, and what its Ontic itself asks."
  @spec tools() :: [String.t()]
  def tools, do: @tools ++ @own

  @doc "What `tool` answers here at `now`. The values of `args` can be the strings of a query."
  @spec read(String.t(), map(), DateTime.t(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def read(tool, args, %DateTime{} = now, opts) when tool in @tools or tool in @own,
    do: answer(tool, Map.new(args, &flag/1), Map.put(seen(opts), :now, now))

  @doc """
  What a caller sees here: `:work_only` for one with the key for work, and the `:link`. With
  `:whole?` the link gets all of the projects opened to it, and so the tickets of their boards.
  """
  @spec seen(keyword()) :: map()
  def seen(opts) do
    scope = {:agent, if(opts[:work_only], do: :work, else: :personal)}
    opts[:link] |> view() |> Map.merge(%{scope: scope, whole?: opts[:whole?] == true})
  end

  defp flag({key, "true"}) when key in @flags, do: {key, true}
  defp flag(pair), do: pair

  @doc "What the owner sees of the agents here over a link that serves `link` alone, or both domains."
  @spec view(:work | :personal | nil) :: map()
  def view(link) do
    %{
      scope: {:agent, :personal},
      link: link,
      opened: Shared.with_link(link),
      marks: link && Domains.snapshot(nil)
    }
  end

  defp answer("helpers.asked", args, %{scope: {:agent, domain}}) do
    requests = String.split(args["requests"] || "", ",", trim: true)
    {:ok, %{helpers: Guest.how(requests, domain)}}
  end

  defp answer("projects.list", args, seen) do
    projects = projects(seen)
    closed = Shared.unnamed(seen.link, for(%{lead_agent_id: "" <> _ = id} <- projects, do: id))
    named = for p <- projects, do: if(p.lead_agent_id in closed, do: unled(p), else: p)

    unopened =
      if args["include_unopened_repos"] == true, do: repos(seen), else: []

    {:ok,
     Tools.Projects.page(
       Tools.Projects.rows(named) ++ Enum.map(opened(seen), &opened_row(&1, seen)) ++ unopened,
       args
     )}
  end

  defp answer("status.project", args, seen) do
    with {:ok, key} <- Schema.required(args, "project") do
      named = &(key in [&1.slug, &1.id])

      cond do
        project = Enum.find(projects(seen), named) ->
          {:ok, project |> Status.glance(seen.scope, seen.now) |> outside(project, seen)}

        project = Enum.find(opened(seen), named) ->
          row = opened_row(project, seen)
          {:ok, %{project: Map.delete(row, :lead), lead: row[:lead]}}

        true ->
          {:error, "Unknown project #{key}."}
      end
    end
  end

  defp answer("status.agents", _args, seen) do
    {own, opened} = agents(seen)
    {:ok, %{agents: Enum.map(own, &agent_row(&1, seen)) ++ Enum.map(opened, &opened_agent/1)}}
  end

  defp answer("agents.get", args, seen) do
    with {:ok, key} <- Schema.required(args, "agent") do
      {own, _opened} = agents(seen)

      case Enum.find(own, fn {a, _v, _p} -> key in [a.slug, a.id] end) do
        nil ->
          {:error, "Unknown agent #{key}."}

        {agent, version, _p} ->
          fenced = fenced(version, seen)
          whole = Tools.Agents.whole(agent, fenced)
          # A Host can be a third machine, which no answer over a link names.
          drop = if fenced.profile == nil, do: [:host, :profile], else: [:host]
          whole = %{whole | definition: Map.drop(whole.definition, drop)}
          {:ok, Map.put(whole, :left_out, ["host"])}
      end
    end
  end

  defp answer("recall", args, seen) do
    limit = (Schema.integer(args, "limit") || @recall_limit) |> max(1) |> min(@recall_max)

    with {:ok, question} <- Schema.required(args, "question"),
         {:ok, project} <- asked_project(Schema.optional(args, "project"), seen) do
      question = String.slice(question, 0, @question_max)

      # One more than asked, to say whether there is more. Over a link for one domain a
      # sentence of every project counts only when it is of that domain.
      over = if project || seen.link == nil, do: limit + 1, else: @recall_max * 2

      {fit, lines} = Memory.recall(question, as: seen.scope, project: project, limit: over)
      lines = if project, do: lines, else: of_link(lines, seen)
      fit = if lines == [], do: :near, else: fit

      {:ok,
       %{sentences: lines |> Enum.take(limit) |> Enum.map(&Linked.told/1)}
       |> put_if(:note, Memory.note({fit, lines}))
       |> put_if(:more, length(lines) > limit || nil)}
    end
  end

  defp answer("bw.list", args, seen) do
    case Schema.optional(args, "board") do
      nil ->
        {:ok, %{boards: boards(seen)}}

      path ->
        with {:ok, board} <- board(path, seen),
             do: Tools.Bw.page(:owner, board, args, board_scope(board, seen))
    end
  end

  defp answer("bw.show", args, seen) do
    with {:ok, _board, ticket} <- ticket(args, seen), do: {:ok, %{ticket: ticket}}
  end

  defp answer("bw.history", args, seen) do
    with {:ok, board, %{"id" => id}} <- ticket(args, seen),
         {:ok, history} <- Bw.history(:owner, board, id, limit: Schema.integer(args, "limit")),
         do: {:ok, %{history: history}}
  end

  defp answer("pr.status", args, seen) do
    with {:ok, wanted?} <- Tools.Pr.wanted(args) do
      watches = PrWatcher.list(work_only: work?(seen), now: seen.now)
      domains = if seen.link, do: Scope.watch_domains(watches), else: %{}

      {:ok,
       %{
         prs:
           for(
             w <- watches,
             seen.link in [nil, domains[w.id]],
             wanted?.({w.repo_slug, w.pr_number}),
             do: w |> PrWatcher.describe() |> Map.delete(:mine)
           )
       }}
    end
  end

  # Without a run it lists those of the whole machine, since the caller has no thread there.
  defp answer("flows.status", args, seen) do
    known? = &((not work?(seen) or &1.domain != :personal) and Scope.flow?(seen.link, &1))

    case Schema.optional(args, "run_id") do
      nil ->
        limit = (Schema.integer(args, "limit") || 20) |> max(1) |> min(50)

        runs =
          [status: Tools.Flows.status(args), limit: 100]
          |> Flows.list_runs()
          |> Enum.filter(known?)
          |> Enum.take(limit)

        {:ok, %{runs: Enum.map(runs, &Tools.Flows.shown/1), total: length(runs)}}

      id ->
        run = Flows.get_run(id)

        if run && known?.(run),
          do: {:ok, Tools.Flows.shown(run)},
          else: {:error, "Unknown flow run #{id}."}
    end
  end

  defp answer("watches.list", _args, seen) do
    watches = Watches.list(work_only: work?(seen), include_paused: true)

    {:ok,
     %{
       watches:
         for(
           w <- watches,
           theirs?(w, seen),
           do: w |> Watches.describe() |> Map.drop([:mine, :prompt])
         )
     }}
  end

  defp answer("routines.list", _args, seen) do
    with {:ok, %{routines: rows}} <- Saved.list(reader(seen), &theirs?(&1, seen)),
         do: {:ok, %{routines: Enum.map(rows, &unsigned(&1, seen))}}
  end

  # What a routine runs, and where, stays on its machine for an agent. Only the owner's page shows it.
  @kept [:script, :left_out, :folder, :environment_names, :instruction, :log_path]
  defp answer("routines.read", args, seen) do
    with {:ok, page} <- Saved.read(args, reader(seen), &theirs?(&1, seen)),
         do: {:ok, page |> Map.drop(@kept) |> unsigned(seen)}
  end

  defp answer("status.machine", _args, seen) do
    machine =
      if seen.link, do: Machine.for_domain(seen.link), else: Machine.read(work?(seen))

    {:ok, Map.put(machine, :reads, @tools)}
  end

  defp answer("status.since", args, seen),
    do: Status.for_link(:since, args, seen.now, work_only: work?(seen), link: seen.link)

  # The names and who wrote each. A path of this machine opens nothing on the other one.
  defp answer("shared.list", args, seen) do
    with {:ok, key} <- Schema.required(args, "project"),
         %Project{} = project <-
           Enum.find(projects(seen), &(key in [&1.slug, &1.id])) ||
             {:error, "No project named #{key}."},
         {:ok, %{files: files} = listing} <- Tools.Shared.listed(project) do
      strange = strangers(project, seen)

      files =
        for file <- files do
          file = Map.delete(file, :path)
          if file[:written_by] in strange, do: Map.delete(file, :written_by), else: file
        end

      {:ok, %{listing | files: files}}
    end
  end

  # A log tells of everything a machine does, and no line says of which domain it is. So it goes
  # only to who reads both, and the refusal is the same whatever this machine holds.
  defp answer("logs." <> _, _args, %{scope: scope, link: link})
       when scope == {:agent, :work} or link != nil do
    {:error,
     "A log tells of work and personal things alike, so a machine sends it only to a personal agent over a link for both."}
  end

  defp answer("logs.files", _args, _seen), do: Logs.files()

  defp answer("logs.read", args, _seen) do
    with {:ok, read} <- Logs.read(args),
         {:ok, entries} <- read.entries |> Enum.map(&without_login/1) |> screened(),
         do: {:ok, %{read | entries: entries}}
  end

  # The names of the writers whose own project the link may not see.
  defp strangers(_project, %{link: nil}), do: []

  defp strangers(project, %{link: link}) do
    writers =
      Repo.all(
        from d in Ontic.Shared.Doc,
          join: a in Agent,
          on: a.id == d.agent_id,
          where: d.project_id == ^project.id,
          distinct: true,
          select: {a.id, a.name}
      )

    closed = Shared.unnamed(link, for({id, _name} <- writers, do: id))
    for {id, name} <- writers, id in closed, do: name
  end

  # No scanner knows the token of a signed-in browser.
  defp without_login(entry), do: %{entry | text: UserToken.redact(entry.text)}

  # The text is screened whole, since a secret can run over more than one entry.
  defp screened(entries) do
    case entries |> Enum.map_join("\n", & &1.text) |> Secrets.screen() do
      :clean -> {:ok, entries}
      {:found, found} -> {:ok, redacted(entries, found)}
      {:error, _why} -> unscreened()
    end
  end

  # Spans count codepoints of the whole text. Each entry takes out its part of them.
  defp redacted(entries, found) do
    {entries, _end} =
      Enum.map_reduce(entries, 0, fn entry, start ->
        size = entry.text |> String.to_charlist() |> length()

        its =
          for span <- found,
              from = max(span.start - start, 0),
              to = min(span.start + span.length - start, size),
              from < to,
              do: %{span | start: from, length: to - from}

        {%{entry | text: Secrets.redact(entry.text, its)}, start + size + 1}
      end)

    entries
  end

  defp unscreened,
    do:
      {:error, "The log could not be checked for secrets, so nothing of it was sent. Try again."}

  defp work?(seen), do: seen.scope == {:agent, :work}
  defp reader(seen), do: %{Status.owner(seen.now) | scope: seen.scope}
  defp theirs?(_thing, %{link: nil}), do: true
  defp theirs?(thing, %{link: link}), do: LinkedSchedules.domain(thing) == link

  # Who paused it can be an agent of the other domain.
  defp unsigned(%{paused_by: by} = row, %{link: link}) when link != nil and by != "owner",
    do: %{row | paused_by: "an agent"}

  defp unsigned(row, _seen), do: row

  ## Boards

  defp boards(%{link: nil, scope: scope}), do: Bw.boards(scope)

  defp boards(%{link: link, scope: scope} = seen) do
    its = for %{path: path, domain: ^link} <- Bw.Boards.entries(), into: MapSet.new(), do: path
    own = Enum.filter(Bw.boards(scope), &(&1 in its))
    Enum.uniq(own ++ opened_boards(seen))
  end

  defp opened_boards(%{link: link, whole?: true}), do: Shared.board_paths(link)
  defp opened_boards(_seen), do: []

  @doc """
  With which scope a `board` that `board/2` gave is read and changed. The key of the caller is
  for the link's own domain, and the owner opened the boards of a shared project to it.
  """
  @spec board_scope(Path.t(), map()) :: {:agent, :work | :personal}
  def board_scope(board, %{link: :work, whole?: true} = seen) do
    if Bw.Boards.domain(board) == :personal, do: {:agent, :personal}, else: seen.scope
  end

  def board_scope(_board, seen), do: seen.scope

  @doc "The board `path`, when `seen` has it."
  @spec board(String.t(), map()) :: {:ok, Path.t()} | {:error, String.t()}
  def board(path, seen) do
    if path in boards(seen),
      do: {:ok, path},
      else:
        {:error,
         "You can use no board #{path} there. bw.list without a board names those you can."}
  end

  @doc """
  The ticket `id` of `args` and its board. Without a `board` it is the one here that has the
  ticket. A board that cannot be read is told, since the ticket may be on it.
  """
  @spec ticket(map(), map()) :: {:ok, Path.t(), map()} | {:error, String.t()}
  def ticket(args, seen) do
    with {:ok, id} <- Schema.required(args, "id"),
         {:ok, boards} <- searched(Schema.optional(args, "board"), id, seen) do
      none = {:error, "You can read no ticket #{id} there."}

      Enum.reduce_while(boards, none, fn board, answer ->
        case Bw.show(:owner, board, id, scope: board_scope(board, seen)) do
          {:ok, ticket} ->
            {:halt, {:ok, board, ticket}}

          {:error, reason} ->
            if Bw.no_ticket?(reason) or reason =~ "is not a ticket id",
              do: {:cont, answer},
              else: {:cont, {:error, unread(id, board, reason, seen)}}
        end
      end)
    end
  end

  defp unread(id, _board, _reason, %{link: link}) when link != nil,
    do: "A board there could not be read, so ticket #{id} may exist. Try again."

  defp unread(id, board, reason, _seen),
    do: "Board #{board} there could not be read, so ticket #{id} may exist. #{reason}"

  defp searched(nil, id, seen) do
    boards = boards(seen)

    case Enum.filter(boards, &Bw.Store.get_summary(&1, id)) do
      [] -> {:ok, boards}
      known -> {:ok, known}
    end
  end

  defp searched(path, _id, seen), do: with({:ok, board} <- board(path, seen), do: {:ok, [board]})

  ## Recall

  defp asked_project(all, _seen) when all in [nil, "all"], do: {:ok, nil}

  defp asked_project(key, seen) do
    case Enum.find(projects(seen), &(key in [&1.slug, &1.id])) do
      nil -> {:error, "Unknown project #{key}."}
      project -> {:ok, project}
    end
  end

  defp of_link(lines, %{link: nil}), do: lines

  defp of_link(lines, seen) do
    ids = for line <- lines, do: line.id
    projects = Projects.list(as: seen.scope, include_archived: true)
    projects = for p <- projects, p.domain == seen.link, do: p.id

    known =
      Repo.all(from f in Fact, where: f.id in ^ids and f.project_id in ^projects, select: f.id)

    Enum.filter(lines, &(&1.id in known))
  end

  defp put_if(map, _key, nil), do: map
  defp put_if(map, key, value), do: Map.put(map, key, value)

  ## Projects

  defp projects(%{link: link} = seen),
    do: for(p <- Projects.list(as: seen.scope), link in [nil, p.domain], do: p)

  defp opened(seen) do
    for({_id, %{archived_at: nil} = p} <- seen.opened.projects, do: p)
    |> Enum.sort_by(& &1.inserted_at, DateTime)
  end

  defp opened_row(project, seen) do
    lead = Shared.lead(seen.opened, project)

    %{
      slug: project.slug,
      path: Render.path(:project, project.slug),
      name: project.name,
      domain: project.domain,
      shared: true,
      lead: lead && lead.slug
    }
  end

  defp unled(project), do: %{project | lead_agent_id: nil}

  # A repository in the folder of any project here is not offered, so it tells of none.
  defp repos(%{link: link, scope: {:agent, reads}}) do
    folders = Repo.all(from p in Project, where: not is_nil(p.workdir), select: p.workdir)
    domain = link || if(reads == :work, do: :work)

    for row <- Tools.Projects.unopened(MapSet.new(folders), domain),
        link in [nil, row.domain],
        do: row
  end

  # The machine that asks reads nothing of a third one, nor who works here for the other domain.
  defp outside(glance, project, seen) do
    ids = Repo.all(from a in Agent, where: a.slug in ^glance.agents, select: {a.slug, a.id})
    ids = Map.new(ids)
    lead = Projects.Lead.chat(project)
    closed = Shared.unnamed(seen.link, List.wrap(project.lead_agent_id) ++ Map.values(ids))
    lead_closed? = lead != nil and lead.agent_id in closed
    away? = Projects.LeadPin.elsewhere(project) != nil

    glance
    |> Map.update!(:project, &Map.drop(&1, [:lead_agent_id, :handover_from]))
    |> Map.update!(:agents, fn slugs -> Enum.reject(slugs, &(ids[&1] in closed)) end)
    |> Map.update!(:lead, &if(lead_closed? or away?, do: nil, else: &1))
    |> Map.update!(:lead_agent, &if(project.lead_agent_id in closed, do: nil, else: &1))
    |> then(&if(away?, do: Map.put(&1, :led_elsewhere, true), else: &1))
  end

  ## Agents

  @doc "Those that `seen` reads whole, each with its version and project, and those of an opened project."
  @spec agents(map()) :: {[{Agent.t(), Version.t(), Project.t() | nil}], [tuple()]}
  def agents(%{link: nil, scope: scope}) do
    own =
      for {_a, _v, p} = row <- all_agents(),
          scope == {:agent, :personal} or p == nil or p.domain == :work,
          do: row

    {own, []}
  end

  # Its projects say whose an agent is, and only without one its login. Ontic's own have neither.
  def agents(%{link: link, marks: marks} = seen) do
    led =
      from(p in Project, where: not is_nil(p.lead_agent_id), select: {p.lead_agent_id, p.domain})
      |> Repo.all()
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    {own, others} =
      Enum.split_with(all_agents(), fn {a, v, p} ->
        domains = if(p, do: [p.domain], else: []) ++ Map.get(led, a.id, [])
        domains = if domains == [], do: [Domains.mapped_domain(marks, login(v))], else: domains
        a.slug not in DomainFocus.own_agents() and Enum.all?(domains, &(&1 == link))
      end)

    open = Shared.open(seen.opened, :agent, for({a, _v, _p} <- others, do: a.id))
    {own, for({a, _v, %Project{}} = row <- others, a.id in open, do: row)}
  end

  defp all_agents do
    Repo.all(
      from a in Agent,
        join: v in Version,
        on: v.agent_id == a.id and v.n == a.version,
        left_join: p in Project,
        on: p.id == a.project_id,
        order_by: [asc: a.inserted_at],
        select: {a, v, p}
    )
  end

  defp agent_row({_a, v, _p} = row, seen) do
    row = Status.agent_row(row)
    if login?(v, seen), do: row, else: Map.delete(row, :profile)
  end

  defp opened_agent({a, _v, p}),
    do: %{slug: a.slug, name: a.name, kind: a.kind, project: p.slug, shared: true}

  @doc """
  `version` as `seen` may read it. A link for one domain names no login of the other, nor what
  only that login reaches: the profile is nil then. It names no machine either.
  """
  @spec fenced(Version.t(), map()) :: Version.t()
  def fenced(version, %{link: nil}), do: version

  def fenced(version, %{link: link, marks: marks} = seen) do
    served =
      for m <- HostCatalog.snapshot().mounts, Mcp.serves?(m.profiles, link, marks), do: m.name

    mounts = Enum.filter(version.mcpd_mounts || [], &(&1 in served))
    version = %{version | mcpd_mounts: mounts, default_instance: nil}

    if login?(version, seen) do
      version
    else
      own = fn names -> Enum.reject(names, &String.starts_with?(&1, "local.")) end
      off = version.tools_off && own.(version.tools_off)
      %{version | profile: nil, tools: own.(version.tools || []), tools_off: off}
    end
  end

  defp login?(_version, %{link: nil}), do: true
  defp login?(version, seen), do: Domains.mapped_domain(seen.marks, login(version)) == seen.link

  defp login(version), do: {version.harness, version.profile}
end
