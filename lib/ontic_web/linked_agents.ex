defmodule OnticWeb.LinkedAgents do
  @moduledoc """
  The agents of a linked machine, both ends of it (ontic.agents.linked_pages).

  The machine that has them answers with `list/1`, `page/2`, `versions/3` and `changes/3`. The
  link's domain narrows each by the rule of `Ontic.Tools.ForLink`: an agent of the other domain
  is not here, one of a project that the owner opened is a name with its thread, and a login of
  the other domain is left out with what only it reaches.

  The machine the owner looks from reads with `read_list/1`, `read_page/2`, `read_versions/3` and
  `read_changes/3`. A field that an older or newer Ontic there does not send, or sends in words
  this one does not know, is nil.
  """
  import Ecto.Query, only: [from: 2]
  import OnticWeb.LinkedAsk, only: [struct_of: 3]

  alias Ontic.{Agents, Domains, Repo, Threads}
  alias Ontic.Agents.{Blueprints, Icon, Version}
  alias Ontic.Fleet.Remote
  alias Ontic.Ledger.Change
  alias Ontic.Projects.Project
  alias Ontic.Schedules.Schedule
  alias Ontic.Tools.ForLink
  alias Ontic.Watches.Watch
  alias OnticWeb.AgentLive.{Diff, History, Loops, Sent}
  alias OnticWeb.Components.Marks
  alias OnticWeb.{AgentHosts, DomainFocus, LinkedSchedules}
  alias OnticWeb.Peer.Scope

  @versions 10
  @threads 20
  @kinds [:chat, :worker_template, :system]
  @harnesses [:claude, :codex, :antigravity, :grok]
  @domains [:work, :personal]
  @permissions [:run_free, :ask]
  @routine ~w(id name cron enabled next_run_at)a
  @watch ~w(id kind status label next_run_at)a

  @type only :: :work | :personal | nil

  ## The machine that has the agents

  @doc "The agents here, archived ones too, for a link that serves `only` one domain."
  @spec list(only()) :: map()
  def list(only) do
    view = ForLink.view(only)
    {own, opened} = agents(view)
    picks = Icon.picks(for {agent, _v, _p} <- own ++ opened, do: agent)
    led = led()
    marks = Domains.snapshot(nil)

    rows =
      for {agent, version, project} <- own do
        runs = version |> ForLink.fenced(view) |> runs(marks)
        agent |> row(project || led[agent.id], picks, runs) |> Map.put("project", tag(project))
      end

    names =
      for {agent, _version, project} <- opened,
          do: agent |> row(project, picks, nil) |> Map.put("shared", true)

    %{"agents" => rows ++ names}
  end

  @doc """
  The agent `slug` here with its definition, threads and newest versions, or nil. `asker` is the
  linked machine that asks (`OnticWeb.AgentHosts`).
  """
  @spec page(String.t(), only(), String.t() | nil) :: map() | nil
  def page(slug, only, asker \\ nil) do
    view = ForLink.view(only)
    {own, _opened} = agents(view)

    with {agent, version, project} <- Enum.find(own, fn {a, _v, _p} -> a.slug == slug end) do
      picks = Icon.picks(for {a, _v, _p} <- own, do: a)
      fenced = ForLink.fenced(version, view)

      runs =
        Map.take(Marks.runs(fenced), ~w(harness model effort profile account domain permission)a)

      agent
      |> row(project || led()[agent.id], picks, runs)
      |> Map.merge(%{
        "project" => tag(project),
        "version" => version.n,
        "instructions" => version.instructions,
        "tools" => fenced.tools,
        "tools_off" => Agents.tools_off(fenced),
        "builtin_tools" => version.builtin_tools,
        "skills" => version.skills,
        "mounts" => fenced.mcpd_mounts,
        "autonomy" => version.autonomy,
        "blueprint" => version.blueprint_role && Blueprints.label(version.blueprint_role),
        "instance" => AgentHosts.shown(version.default_instance, only, asker),
        "threads" => threads(agent, version, only),
        "edits" => Scope.edits?(only, agent),
        "chats" => chat?(agent),
        "loops" => loops(agent, version, only),
        "sent" => agent |> Sent.load(only, first_version(agent, only)) |> Sent.json()
      })
      |> Map.merge(history(agent, nil, view, own))
    end
  end

  # What wakes it, by the rule for the schedules of this link. A routine is added with the id.
  defp loops(agent, version, only) do
    routines = Loops.routines(agent)
    watches = Loops.watches(agent)
    shared = LinkedSchedules.domains(routines ++ watches, List.wrap(only || @domains))
    told = fn rows, fields -> for(r <- rows, shared[r.id], do: Map.take(r, fields)) end

    %{
      "agent_id" => agent.id,
      "role" => version.blueprint_role,
      "routines" => told.(routines, @routine),
      "watches" => told.(watches, @watch)
    }
  end

  @doc "The versions of the agent `slug` before version `before`, or nil without such an agent."
  @spec versions(String.t(), pos_integer(), only()) :: map() | nil
  def versions(slug, before, only) do
    view = ForLink.view(only)
    {own, _opened} = agents(view)

    with {agent, _v, _p} <- Enum.find(own, fn {a, _v, _p} -> a.slug == slug end),
         do: history(agent, before, view, own)
  end

  @doc "The agent `slug` here when a link that serves `only` one domain may change it, or nil."
  @spec edited(String.t(), only()) :: Agents.Agent.t() | nil
  def edited(slug, only) do
    {own, _opened} = only |> ForLink.view() |> agents()

    Enum.find_value(own, fn {agent, _v, _p} ->
      if agent.slug == slug and Scope.edits?(only, agent), do: agent
    end)
  end

  @doc "The agent `slug` here when a link that serves `only` one domain may open a thread with it, or nil."
  @spec chats(String.t(), only()) :: Agents.Agent.t() | nil
  def chats(slug, only) do
    {own, _opened} = only |> ForLink.view() |> agents()

    Enum.find_value(own, fn {agent, _v, _p} ->
      if agent.slug == slug and chat?(agent), do: agent
    end)
  end

  defp chat?(agent), do: agent.kind == :chat and agent.archived_at == nil

  @doc "What version `n` of the agent `slug` changed, as lines, or nil when the link may not see it."
  @spec changes(String.t(), pos_integer(), only(), String.t() | nil) :: map() | nil
  def changes(slug, n, only, asker \\ nil) do
    view = ForLink.view(only)
    {own, _opened} = agents(view)

    with {agent, _v, _p} <- Enum.find(own, fn {a, _v, _p} -> a.slug == slug end),
         true <- n > first_version(agent, only),
         [before, version] <-
           Repo.all(
             from v in Version,
               where: v.agent_id == ^agent.id and v.n in ^[n - 1, n],
               order_by: v.n
           ) do
      read = fn version ->
        host = AgentHosts.shown(version.default_instance, only, asker)
        %{ForLink.fenced(version, view) | default_instance: host}
      end

      lines = Diff.diff(read.(before), read.(version))
      %{"lines" => for({kind, text} <- lines, do: [kind, text])}
    else
      _none -> nil
    end
  end

  # The plain chat agent is no agent the owner edits: a New thread talks to it.
  defp agents(view) do
    {own, opened} = ForLink.agents(view)
    {Enum.reject(own, fn {a, _v, _p} -> a.slug == Threads.plain_slug() end), opened}
  end

  # The project that an agent without one of its own leads.
  defp led do
    for project <- Repo.all(from p in Project, where: not is_nil(p.lead_agent_id)),
        into: %{},
        do: {project.lead_agent_id, project}
  end

  defp row(agent, project, picks, runs) do
    icon = if pick = picks[agent.id], do: Icon.to_fields(pick), else: %{}

    %{
      "slug" => agent.slug,
      "name" => agent.name,
      "kind" => agent.kind,
      "archived" => agent.archived_at != nil,
      "icon_shape" => icon[:icon_shape],
      "icon_hue" => icon[:icon_hue],
      "project" => tag(project),
      "domain" => domain(agent, project, runs),
      "runs" => runs
    }
  end

  defp tag(nil), do: nil

  defp tag(project),
    do: %{"slug" => project.slug, "name" => project.name, "domain" => project.domain}

  # As /agents there puts it under a domain.
  defp domain(_agent, %Project{domain: domain}, _runs), do: domain

  defp domain(agent, nil, runs),
    do: if(agent.slug not in DomainFocus.own_agents() and runs.domain == :personal, do: :personal)

  defp runs(version, marks) do
    login = {version.harness, version.profile}

    version
    |> Map.take(~w(harness model profile permission)a)
    |> Map.put(:domain, version.profile && (Domains.mapped_domain(marks, login) || :work))
  end

  # The newest open ones that run this agent. One without a login takes the agent's.
  defp threads(agent, version, only) do
    rows =
      Repo.all(
        from t in Threads.Thread,
          left_join: p in Project,
          on: p.id == t.project_id,
          where: t.agent_id == ^agent.id and is_nil(t.archived_at),
          order_by: [desc: t.updated_at],
          select: {t, p.domain}
      )

    seen =
      for {thread, domain} <- rows,
          login = {thread.harness || version.harness, thread.profile || version.profile},
          only in [nil, domain || Domains.domain_of(login)],
          do: %{"id" => thread.id, "title" => Threads.Thread.display_title(thread.title)}

    %{"rows" => Enum.take(seen, @threads), "more" => max(length(seen) - @threads, 0)}
  end

  defp history(agent, before, %{link: only}, own) do
    first = first_version(agent, only)
    ids = MapSet.new(own, fn {a, _v, _p} -> a.id end)
    named = &(only == nil or &1.id in ids)
    {rows, more?, before} = History.page(agent, before, @versions, from: first, named: named)

    versions =
      for row <- rows,
          do: %{
            "n" => row.n,
            "at" => row.at,
            "who" => row.who,
            "what" => row.what,
            "changes" => row.n > first
          }

    %{"versions" => versions, "next" => if(more?, do: before)}
  end

  @doc """
  The version of `agent` that a link for `only` one domain begins at. What stood before the agent
  was of its domain may be of the other one, so it begins after the last time that the agent moved
  to another project, that its project moved to another domain, or, without a project, that it ran
  on a login of the other domain. The rows' old values tell of a move. A Restore of a version from
  before counts as one.
  """
  @spec first_version(Agents.Agent.t(), only()) :: pos_integer()
  def first_version(_agent, nil), do: 1

  def first_version(agent, only) do
    versions =
      Repo.all(
        from v in Version,
          left_join: c in Change,
          on: c.id == v.change_id,
          where: v.agent_id == ^agent.id,
          order_by: v.n,
          select: %{
            n: v.n,
            change: v.change_id,
            at: v.inserted_at,
            restores: c.restores_ref,
            login: {v.harness, v.profile}
          }
      )

    begun = for move <- moves(agent), do: after_move(versions, move)

    ran =
      for %{n: n, login: login} <- versions,
          agent.project_id == nil and not Domains.shown?(only, login),
          do: n + 1

    first = [1 | begun ++ ran] |> Enum.max() |> min(agent.version)

    Enum.reduce(versions, first, fn version, first ->
      if version.n > first and before?(version.restores, first), do: version.n, else: first
    end)
  end

  # The version that the move wrote, else the next one after it, else the one of today.
  defp after_move(versions, {change, at}) do
    Enum.find_value(versions, List.last(versions).n, fn version ->
      if version.change == change or DateTime.after?(version.at, at), do: version.n
    end)
  end

  defp moves(%{project_id: nil} = agent) do
    led = Repo.all(from p in Project, where: p.lead_agent_id == ^agent.id)

    changed("agents", agent, :project_id) ++
      Enum.flat_map(
        led,
        &(changed("projects", &1, :lead_agent_id) ++ changed("projects", &1, :domain))
      )
  end

  defp moves(agent) do
    project = Repo.get!(Project, agent.project_id)
    changed("agents", agent, :project_id) ++ changed("projects", project, :domain)
  end

  # The changes that gave `field` of a row another value, each with its time.
  defp changed(table, row, field) do
    rows =
      Repo.all(
        from r in "change_rows",
          where: r.table_name == ^table and r.row_id == ^row.id and r.op == "UPDATE",
          order_by: [asc: r.at],
          select: %{
            change: type(r.change_id, Ecto.UUID),
            at: type(r.at, :utc_datetime_usec),
            old: type(r.old, :map)
          }
      )

    now = with value when value != nil <- Map.fetch!(row, field), do: to_string(value)
    values = Enum.map(rows, & &1.old[to_string(field)])

    for {row, value, next} <- Enum.zip([rows, values, Enum.drop(values, 1) ++ [now]]),
        value != next,
        do: {row.change, row.at}
  end

  defp before?("agent_versions:" <> ref, first) do
    case ref |> String.split(":") |> List.last() |> Integer.parse() do
      {n, ""} -> n < first
      _other -> true
    end
  end

  defp before?(_none, _first), do: false

  ## The machine the owner looks from

  @doc "The agents of `instance`, or why they cannot be read (`why/2`)."
  @spec read_list(String.t()) :: {:ok, [map()]} | {:error, term()}
  def read_list(instance) do
    with {:ok, json} <- Remote.get_agents(instance) do
      case json do
        %{"agents" => rows} when is_list(rows) -> {:ok, Enum.flat_map(rows, &read_row/1)}
        _other -> {:error, :unreadable}
      end
    end
  end

  @doc "The agent `slug` of `instance` as its page shows it, or why it cannot be read."
  @spec read_page(String.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def read_page(instance, slug) do
    with {:ok, json} <- Remote.get_agent(instance, slug) do
      with %{"version" => n, "instructions" => "" <> _ = text} when is_integer(n) <- json,
           [row] <- read_row(json) do
        {:ok,
         row
         |> Map.merge(read_history(json))
         |> Map.merge(%{
           version: n,
           instructions: text,
           tools: texts(json["tools"]),
           tools_off: texts(json["tools_off"]) || [],
           builtin_tools: json["builtin_tools"] != false,
           skills: texts(json["skills"]),
           mounts: texts(json["mounts"]),
           autonomy: if(is_map(json["autonomy"]), do: json["autonomy"], else: %{}),
           blueprint: text(json["blueprint"]),
           instance: text(json["instance"]),
           threads: read_threads(json["threads"]),
           # false from an Ontic that opens none from here.
           chats?: json["chats"] == true,
           loops: read_loops(json["loops"]),
           sent: Sent.read(json["sent"]),
           # An older Ontic does not say whether there is anything.
           sent?: is_map_key(json, "sent"),
           # nil from an Ontic that is changed only there.
           edits?: if(is_boolean(json["edits"]), do: json["edits"])
         })}
      else
        _other -> {:error, :unreadable}
      end
    end
  end

  # nil from an Ontic that does not send them.
  defp read_loops(
         %{"agent_id" => "" <> _ = id, "routines" => routines, "watches" => watches} = json
       )
       when is_list(routines) and is_list(watches) do
    rows = fn struct, rows, fields ->
      for %{} = row <- rows, %{id: "" <> _} = read <- [struct_of(struct, row, fields)], do: read
    end

    %{
      agent_id: id,
      role: text(json["role"]),
      routines: rows.(%Schedule{}, routines, @routine),
      watches: rows.(%Watch{}, watches, @watch)
    }
  end

  defp read_loops(_older), do: nil

  @doc "The versions of the agent `slug` of `instance` before `before`."
  @spec read_versions(String.t(), String.t(), pos_integer()) :: {:ok, map()} | {:error, term()}
  def read_versions(instance, slug, before) do
    with {:ok, %{} = json} <- Remote.get_agent_versions(instance, slug, before),
         do: {:ok, read_history(json)}
  end

  @doc "What version `n` of the agent `slug` of `instance` changed, as `Diff` draws it."
  @spec read_changes(String.t(), String.t(), pos_integer()) ::
          {:ok, [Diff.line()]} | {:error, term()}
  def read_changes(instance, slug, n) do
    with {:ok, json} <- Remote.get_agent_changes(instance, slug, n) do
      lines =
        for [kind, "" <> _ = line] <- List.wrap(json["lines"]),
            kind = one_of(kind, [:removed, :added]),
            do: {kind, line}

      {:ok, lines}
    end
  end

  @doc "Whether that machine shows it to this one no more, so nothing of it stays on the page."
  @spec gone?(term()) :: boolean()
  def gone?({:closed, _words}), do: true
  def gone?(why), do: why in [:not_found, :gone]

  @doc "Why `what` of `instance` is not shown, in one or two sentences."
  @spec why(term(), String.t(), String.t()) :: String.t()
  def why(:updating, instance, what),
    do: "#{instance} runs an older Ontic, so #{what} not shown. Update it there."

  def why({kind, words}, _instance, _what) when kind in [:refused, :closed] and is_binary(words),
    do: words

  def why(why, instance, what) when why in [:not_found, :gone],
    do: "#{instance} no longer has it, so #{what} not shown."

  def why(:unreadable, instance, _what), do: "Ontic could not read what #{instance} sent."

  def why(_away, instance, what),
    do: "#{instance} did not answer, so #{what} not shown."

  defp read_row(%{"slug" => "" <> _ = slug, "name" => "" <> _ = name} = json) do
    case one_of(json["kind"], @kinds) do
      nil ->
        []

      kind ->
        [
          %{
            slug: slug,
            name: name,
            kind: kind,
            archived?: json["archived"] == true,
            shared?: json["shared"] == true,
            icon_shape: text(json["icon_shape"]),
            icon_hue: text(json["icon_hue"]),
            project: read_project(json["project"]),
            domain: one_of(json["domain"], @domains),
            runs: read_runs(json["runs"])
          }
        ]
    end
  end

  defp read_row(_unknown), do: []

  defp read_project(%{"name" => "" <> _ = name} = json),
    do: %{name: name, domain: one_of(json["domain"], @domains)}

  defp read_project(_none), do: nil

  defp read_runs(%{} = json) do
    %{
      harness: one_of(json["harness"], @harnesses),
      model: text(json["model"]),
      effort: text(json["effort"]),
      profile: text(json["profile"]),
      account: text(json["account"]),
      domain: one_of(json["domain"], @domains),
      permission: one_of(json["permission"], @permissions)
    }
  end

  defp read_runs(_none), do: nil

  defp read_threads(%{"rows" => rows} = json) when is_list(rows) do
    %{
      rows: for(%{"id" => "" <> _ = id} = row <- rows, do: %{id: id, title: text(row["title"])}),
      more: if(is_integer(json["more"]), do: json["more"], else: 0)
    }
  end

  defp read_threads(_none), do: %{rows: [], more: 0}

  defp read_history(json) do
    versions =
      for %{"n" => n, "at" => at} = row when is_integer(n) and is_binary(at) <-
            List.wrap(json["versions"]),
          {:ok, at, _offset} <- [DateTime.from_iso8601(at)],
          do: %{
            n: n,
            at: at,
            who: text(row["who"]) || "Unknown",
            what: text(row["what"]),
            diff?: row["changes"] == true
          }

    %{versions: versions, next: if(is_integer(json["next"]), do: json["next"])}
  end

  defp texts(list) when is_list(list), do: Enum.filter(list, &is_binary/1)
  defp texts(_none), do: nil

  defp text("" <> _ = text) when text != "", do: text
  defp text(_none), do: nil

  defp one_of(value, allowed), do: Enum.find(allowed, &(to_string(&1) == value))
end
