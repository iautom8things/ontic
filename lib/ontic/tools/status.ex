defmodule Ontic.Tools.Status do
  @moduledoc """
  The status family: what waits, who runs, what changed, which threads
  the owner's sidebar holds. Every tool answers from the database alone,
  starts nothing, calls no model and writes no row, and two calls over the
  same state with the same `now` answer the same. The one call that leaves
  this machine is `status.threads` naming another machine's `instance`: one
  GET to that machine's agent endpoint (`Ontic.Fleet.AgentRpc`), whose
  answer it passes on. A work session sees nothing of a personal project:
  no item, agent, session, thread or change that touches one, and no item
  or change about a fact or node outside its domain (`Ontic.Tools.Visible`).

  `status.threads` builds its rows here, as of `ctx.now`, rather than
  through `Ontic.Agents.Presence.threads/1`, which reads the clock: every
  query is bounded by `inserted_at <= now`, presence comes from
  `Ontic.Agents.Presence.of/2` and settled or snoozed from
  `Ontic.Threads.tucked?/3` at `now`. The domain rule runs before any
  filter and before the count, so `total` never counts a hidden thread.

  A change's reason and an item's summary are free text that can quote a
  fact's value or name a node. So a change about facts or nodes reads as the
  ones that still stand (facts by ref, nodes in brief), never its reason, and
  an item about a fact that no longer stands reads without its summary.

  `status.waiting` also gives home's lead line its two tripwires: how many
  waiting things are older than 3 days, by kind, with the backlog flag above
  20 (ontic.tools.waiting_counts_own_items), and the uncited turns of the
  last 7 days per harness, naming only the harnesses with one (ontic.tools.waiting_names_uncited_harnesses).
  Home calls it through `waiting/1` as the owner, who reads both domains.

  With `instance`, waiting, workers, sessions and usage answer from another of the owner's
  machines (`Ontic.Tools.Status.Elsewhere`), which reads them through `for_link/4`.

  `status.machine` reads this machine and not the database (`Ontic.Tools.Status.Machine`).
  """
  @behaviour Ontic.Tools

  import Ecto.Query, only: [from: 2, select: 3, subquery: 1, union_all: 2]
  import Ontic.Repo.Dialect, only: [json_each: 1, json_items: 1, uuid?: 1]
  import Ontic.Tools.Schema

  alias Ontic.{Agents, Domains, Holds, Instances, Messages, Operator, Projects, Repo}
  alias Ontic.{ThreadGroups, Threads}
  alias Ontic.Agents.{Agent, Presence, Version}
  alias Ontic.Attention.Row
  alias Ontic.Cards.Place
  alias Ontic.Domains.ProfileDomain
  alias Ontic.Holds.Hold
  alias Ontic.Ledger.Change
  alias Ontic.Ontology.{Conflict, FactSource, Node}
  alias Ontic.Pending.Item
  alias Ontic.Projects.{Project, Shared}
  alias Ontic.Sessions.{Session, Turn}
  alias Ontic.Threads.Thread
  alias Ontic.Tools.{Context, Render, Visible}
  alias Ontic.Tools.Status.{Elsewhere, GoOn, Limits, Machine}
  alias Ontic.Workers.Worker

  @list_cap 50
  @threads_default 20
  @thread_statuses ~w(active settled all)
  @session_statuses ~w(all live ended)
  @remote_params ~w(q status project agent limit)
  @elsewhere " Name instance to read another of the owner's machines. Then read_at says when it answered."
  @old_after_days 3
  @backlog_over 20
  @uncited_days 7

  @impl Ontic.Tools
  def tools do
    [
      tool(
        "status.waiting",
        "What waits on #{Ontic.Identity.display_name()} in Ontic: open pending items and holds, oldest first, with counts by kind and each item's age in days. A hold and its own item count once. Also how many are older than 3 days, by kind, with backlog set above 20, and the uncited turns per harness of the last #{@uncited_days} days, as uncited_days says." <>
          @elsewhere,
        %{"instance" => str("The machine to read, by its peers.json name, when not this one.")}
      ),
      tool(
        "status.agents",
        "Every agent with its kind, project and current version: harness, model, profile and permission. agents.get reads one whole." <>
          @elsewhere,
        %{"instance" => Elsewhere.instance()}
      ),
      tool(
        "status.workers",
        "Worker sessions that have not ended: ticket, harness, status and when each started." <>
          @elsewhere,
        %{"instance" => str("The machine to read, by its peers.json name, when not this one.")}
      ),
      tool(
        "status.sessions",
        "Sessions running now, and those that ended in the last 24 hours with why they ended, the newest ended first. Each names its agent, project, thread and title where it has one. limit caps only the ended list; total_live, total_ended and truncated say how many there are. can_go_on says for an ended one: resume (a message starts it again), sign in (its login ran out), after the limit resets (at limit_resets_at), waits for the owner, went on already (in a newer session), or no." <>
          @elsewhere,
        %{
          "instance" => str("The machine to read, by its peers.json name, when not this one."),
          "q" => str("Text to find in a session's title, agent, project or ticket, in any case."),
          "status" =>
            enum(@session_statuses, "all (the default), live, or ended in the last 24 hours."),
          "project" => str("Only this project's sessions, by slug or id."),
          "agent" => str("Only this agent's sessions, by slug or id."),
          "limit" => int("How many ended sessions to list, 1 to 50. Default 50.")
        }
      ),
      tool(
        "status.usage",
        "How full each login's limits are: used_percent and resets_at of each window, and checked_at, when that was measured. A work session sees only work logins. not_read names the programs whose limits could not be read. only_marked means that the other machine names only logins its owner marked with that domain, so an empty list does not mean that it has none." <>
          @elsewhere,
        %{"instance" => str("The machine to read, by its peers.json name, when not this one.")}
      ),
      tool(
        "status.threads",
        "Search the threads in #{Ontic.Identity.display_name()}'s sidebar: canonical agent chats, project and standalone threads, and workers that run, are stuck or wait on them. Each row has its title, its description when it has one, its handle (to, which messages.send takes), its agent, project, presence and last activity, and lead true when it is the PM of its project. Waiting, working and stuck threads come first, then the most recently active. A work session sees only work threads. Name instance to list the threads on another of #{Ontic.Identity.display_name()}'s machines. Then read_at says when it answered, group is the thread's group there and group_here the one it is in on this machine.",
        %{
          "q" =>
            str(
              "Text to find in a thread's title, agent, project, ticket or branch, in any case."
            ),
          "status" =>
            enum(
              @thread_statuses,
              "active (the default) leaves out settled and snoozed threads, settled lists only those, all lists both. Archived threads never show."
            ),
          "project" => str("Only this project's threads, by slug or id."),
          "agent" => str("Only this agent's threads, by slug or id."),
          "instance" => str("The machine to list, by its peers.json name, when not this one."),
          "limit" => int("How many threads to list, 1 to 50. Default 20.")
        }
      ),
      tool(
        "status.since",
        "What changed since a time: each change with when, who and why, newest first, at most 50, plus the total." <>
          @elsewhere,
        %{
          "instance" => Elsewhere.instance(),
          "since" => str("ISO 8601 time. Default: 24 hours ago.")
        }
      ),
      tool(
        "status.project",
        "One project at a glance: its domain, lead, lead agent, agents, open items, standing facts, live sessions and last change. lead is the conversation that is its PM, as messages.send takes it, or null when it has none. It can be another one than its lead agent's own chat. With linked machines, linked names those that have the project and told this one so: machine, project (its slug there), and the name and to of its PM there, or null when it has none. led_by is there only while the PM runs on another machine: that machine, and the name and to of the PM, null while not known here. Then lead was only the PM before. On another instance led_elsewhere says that its PM does not run there, and shared that only its name and its lead are told." <>
          @elsewhere,
        %{"project" => str("The project's slug or id."), "instance" => Elsewhere.instance()},
        ["project"]
      ),
      tool(
        "status.instances",
        "This Ontic machine and every reachable Fleet peer instance allowed for your session's domain: name, self, online status, allowed domains, and last seen time. operator is the to of its Ontic Operator, the agent that sees and does all on that machine, for messages.send. It is missing where your message would not arrive. Use this instead of reading host peer config files directly.",
        %{}
      ),
      tool(
        "status.machine",
        "This machine: the build that runs, the update that waits and why (approval: for the owner's yes, quiet: until no agent works), each health field with what is wrong, and mcpd with its mounts and the logins each one serves (null: all). A work session hears of no personal mount. On another instance reads names the tools that take it as their instance." <>
          @elsewhere,
        %{"instance" => Elsewhere.instance()}
      )
    ]
  end

  @impl Ontic.Tools
  def call("status.waiting", args, ctx) do
    here_or_there(args, ctx, "/waiting", "waiting items", fn -> {:ok, waiting(ctx)} end)
  end

  def call("status.usage", args, ctx) do
    here_or_there(args, ctx, "/usage", "logins", fn ->
      {:ok, Limits.read(Context.work?(ctx))}
    end)
  end

  def call("status.agents", args, ctx) do
    Elsewhere.read("status.agents", args, ctx, "agents", fn ->
      rows =
        from(a in Agent,
          join: v in Version,
          on: v.agent_id == a.id and v.n == a.version,
          left_join: p in Project,
          on: p.id == a.project_id,
          order_by: [asc: a.inserted_at],
          select: {a, v, p}
        )
        |> Repo.all()

      seen = Context.visible_agents(ctx, for({agent, _v, _p} <- rows, do: agent))
      ids = MapSet.new(seen, & &1.id)

      {:ok, %{agents: for({agent, _v, _p} = row <- rows, agent.id in ids, do: agent_row(row))}}
    end)
  end

  def call("status.workers", args, ctx) do
    here_or_there(args, ctx, "/worker-sessions", "workers", fn -> {:ok, worker_sessions(ctx)} end)
  end

  def call("status.sessions", args, ctx) do
    here_or_there(args, ctx, "/sessions", "sessions", fn -> sessions(args, ctx) end)
  end

  def call("status.threads", args, ctx) do
    case optional(args, "instance") do
      nil -> threads(args, ctx)
      instance -> remote_threads(instance, args, ctx)
    end
  end

  def call("status.since", args, ctx),
    do: Elsewhere.read("status.since", args, ctx, "changes", fn -> since(args, ctx, nil) end)

  def call("status.project", args, ctx) do
    with {:ok, key} <- required(args, "project") do
      Elsewhere.read("status.project", args, ctx, "projects", fn ->
        case project(key, ctx) do
          nil ->
            {:error, "Unknown project #{key}."}

          project ->
            {:ok,
             project
             |> at_a_glance(ctx)
             |> Map.merge(linked(project, ctx))
             |> Map.merge(led_by(project))}
        end
      end)
    end
  end

  def call("status.machine", args, ctx) do
    Elsewhere.read("status.machine", args, ctx, "things", fn ->
      {:ok, Machine.read(Context.work?(ctx))}
    end)
  end

  def call("status.instances", _args, ctx) do
    work? = Context.work?(ctx)
    local_name = Instances.name()

    local_domains =
      Instances.local_domains()
      |> visible_instance_domains(work?)

    self_entry = %{
      name: local_name,
      self: true,
      online: true,
      status: "online",
      allowed_domains: local_domains
    }

    self_entry = put_operator(self_entry, Operator.handle())

    peers =
      Instances.peer_statuses()
      |> Enum.filter(&peer_visible?(&1, work?))
      |> Enum.sort_by(& &1.name)
      |> Enum.map(fn peer ->
        peer |> instance_row(work?) |> put_operator(operator_there(peer, ctx))
      end)

    {:ok, %{self: local_name, instances: [self_entry | peers]}}
  end

  defp since(args, ctx, link) do
    with {:ok, since} <- time(args, "since") do
      since = since || DateTime.add(ctx.now, -1, :day)

      query =
        from(c in Change, where: c.at > ^since and c.at <= ^ctx.now)
        |> change_scope(ctx, link)
        |> about_scope(ctx)

      total = Repo.aggregate(query, :count)

      changes =
        from(c in query, order_by: [desc: c.at], limit: @list_cap)
        |> Repo.all()

      names = agent_names(changes, link)
      about = about(Enum.map(changes, & &1.id))
      seen = about |> seen(ctx) |> of_link_nodes(link)

      {:ok,
       %{
         since: since,
         total: total,
         changes:
           Enum.map(changes, fn c ->
             %{at: c.at, who: who(c, names, link), turn: c.turn_seq}
             |> Map.merge(what(c, Map.get(about, c.id), seen))
             |> Map.reject(fn {_k, v} -> is_nil(v) end)
           end)
       }}
    end
  end

  defp operator_there(peer, ctx) do
    if Messages.to_operator?(ctx.session, peer.allowed_domains), do: Operator.handle(peer.name)
  end

  defp put_operator(row, nil), do: row
  defp put_operator(row, handle), do: Map.put(row, :operator, handle)

  # Nothing while this machine leads it, or no machine was made its lead.
  defp led_by(project) do
    case Projects.LeadPin.elsewhere(project) do
      nil -> %{}
      there -> %{led_by: there}
    end
  end

  # Nothing with no linked machine this session may see.
  defp linked(project, ctx) do
    work? = Context.work?(ctx)
    machines = for p <- Instances.peer_statuses(), peer_visible?(p, work?), do: p.name

    if machines == [],
      do: %{},
      else: %{linked: Enum.filter(Projects.Lead.linked(project), &(&1.machine in machines))}
  end

  defp peer_visible?(%{enabled: false}, _work?), do: false

  defp peer_visible?(%{allowed_domains: domains}, true) when is_list(domains),
    do: :work in domains

  defp peer_visible?(%{allowed_domains: domains}, false) when is_list(domains),
    do: domains != []

  defp peer_visible?(_peer, _work?), do: false

  defp instance_row(peer, work?) do
    status = Map.get(peer, :status) || :offline

    %{
      name: peer.name,
      self: false,
      online: status == :online,
      status: Atom.to_string(status),
      allowed_domains: visible_instance_domains(peer.allowed_domains, work?),
      last_seen_at: Map.get(peer, :last_seen_at)
    }
    |> Map.reject(fn {_k, v} -> is_nil(v) end)
  end

  defp visible_instance_domains(domains, true),
    do: domains |> Enum.filter(&(&1 == :work)) |> Enum.map(&Atom.to_string/1)

  defp visible_instance_domains(domains, false),
    do: Enum.map(domains, &Atom.to_string/1)

  ## status.waiting

  @doc """
  What `status.waiting` answers for `ctx`: the open pending items and
  waiting holds, a hold and its own Sign-off item once, with counts by kind;
  how many are older than 3 days as of `ctx.now` (`older_than_3_days`), by
  kind (`old_by_kind`), and `backlog` set above 20; and the uncited turns
  per harness (`uncited`), naming only harnesses with one. mcpd cards, Slack
  and bw never count. Home's lead line calls it with `owner/1`'s context.
  """
  @spec waiting(Context.t(), :work | :personal | nil) :: map()
  def waiting(%Context{} = ctx, link \\ nil) do
    {items, facts} =
      from(i in Item, where: i.status == :open and i.inserted_at <= ^ctx.now)
      |> waiting_rows(ctx)
      |> in_domain_items(ctx)

    held = for %Item{kind: :hold, refs: %{"hold_id" => id}} <- items, into: MapSet.new(), do: id

    {backed, holds} =
      from(h in Hold, where: ^Hold.waiting(), where: h.inserted_at <= ^ctx.now)
      |> waiting_rows(ctx)
      |> Enum.split_with(&MapSet.member?(held, &1.id))

    {items, holds} = waiting_for(items, holds, backed, link)

    questions =
      for %Hold{kind: :question} = h <- backed, into: %{}, do: {h.id, Holds.target_preview(h)}

    waiting =
      Enum.map(items, &{to_string(&1.kind), &1.inserted_at}) ++
        Enum.map(holds, &{"hold", &1.inserted_at})

    cutoff = DateTime.add(ctx.now, -@old_after_days, :day)
    old = for {kind, at} <- waiting, DateTime.before?(at, cutoff), do: kind

    %{
      waiting: length(waiting),
      by_kind: waiting |> Enum.map(&elem(&1, 0)) |> Enum.frequencies(),
      older_than_3_days: length(old),
      old_by_kind: Enum.frequencies(old),
      backlog: length(old) > @backlog_over,
      uncited: if(link, do: %{}, else: uncited(ctx)),
      uncited_days: @uncited_days,
      items:
        items
        |> Enum.take(@list_cap)
        |> Enum.map(fn i ->
          %{
            id: i.id,
            kind: i.kind,
            summary: summary(i, facts, questions),
            offers: i.offers,
            project_id: i.project_id,
            age_days: age_days(i.inserted_at, ctx.now)
          }
        end),
      holds:
        Enum.map(holds, fn h ->
          %{
            ref: h.ref,
            kind: h.kind,
            target: Holds.target_preview(h),
            age_days: age_days(h.inserted_at, ctx.now)
          }
        end)
    }
  end

  # What a link for one domain lists, by the rule of Home over that link. An item of a hold goes
  # by its hold, which knows both sides of a message between the domains.
  defp waiting_for(items, holds, _backed, nil), do: {items, holds}

  defp waiting_for(items, holds, backed, link) do
    backed = Map.new(backed, &{&1.id, &1})
    goes = OnticWeb.Peer.Scope.waiting(items ++ Map.values(backed) ++ holds, link)

    {Enum.filter(items, &((backed[&1.refs["hold_id"]] || &1).id in goes)),
     Enum.filter(holds, &(&1.id in goes))}
  end

  @doc "An agent with its version and project, as `status.agents` lists it."
  @spec agent_row({Agent.t(), Version.t(), Project.t() | nil}) :: map()
  def agent_row({a, v, p}) do
    %{
      slug: a.slug,
      path: Render.path(:agent, a.slug),
      name: a.name,
      kind: a.kind,
      project: p && p.slug,
      version: v.n,
      harness: v.harness,
      model: v.model,
      profile: v.profile,
      permission: v.permission
    }
  end

  @doc "`project` at `now` as `status.project` tells of it, without what other machines have."
  @spec glance(Project.t(), {:agent, :work | :personal}, DateTime.t()) :: map()
  def glance(project, scope, now), do: at_a_glance(project, %{owner(now) | scope: scope})

  defp at_a_glance(project, ctx) do
    lead = project.lead_agent_id && Repo.get(Agent, project.lead_agent_id)

    {open_items, _facts} =
      from(i in Item,
        where: i.project_id == ^project.id and i.status == :open and i.inserted_at <= ^ctx.now
      )
      |> Repo.all()
      |> in_domain_items(ctx)

    node_ids = Projects.node_ids(project)

    facts =
      from([fact: f] in Visible.standing_facts(ctx),
        where:
          (f.project_id == ^project.id or f.subject_id in ^node_ids or
             f.object_node_id in ^node_ids) and f.status != :replaced and
            f.inserted_at <= ^ctx.now
      )
      |> Repo.aggregate(:count)

    live =
      Repo.aggregate(
        from(s in Session,
          where: s.project_id == ^project.id and s.status != :ended and s.inserted_at <= ^ctx.now
        ),
        :count
      )

    last_change =
      Repo.one(
        from r in "change_rows",
          where:
            r.project_id == type(^project.id, Ecto.UUID) and
              r.at <= type(^ctx.now, :utc_datetime_usec),
          select: type(max(r.at), :utc_datetime_usec)
      )

    %{
      project: Render.project(project),
      lead: with(%{slug: slug} <- Projects.Lead.chat(project, lead), do: slug),
      lead_agent: lead && lead.slug,
      agents: for(%{agent: a} <- Agents.of_project(project.id), do: a.slug),
      open_items: length(open_items),
      standing_facts: facts,
      live_sessions: live,
      last_change_at: last_change
    }
  end

  @doc "The owner's context for the status tools as of `now`: no session, both domains."
  @spec owner(DateTime.t()) :: Context.t()
  def owner(%DateTime{} = now) do
    %Context{
      session: nil,
      agent: nil,
      version: nil,
      turn: 0,
      actor: :owner,
      scope: {:agent, :personal},
      now: now
    }
  end

  @doc "How many days back `uncited/1` counts."
  @spec uncited_days() :: pos_integer()
  def uncited_days, do: @uncited_days

  @doc """
  Turns of the last #{@uncited_days} days marked uncited on eval or chat sessions, per
  harness, only harnesses with at least one.
  """
  def uncited(%Context{} = ctx) do
    since = DateTime.add(ctx.now, -@uncited_days, :day)

    from(s in Session,
      join: t in Turn,
      on: t.session_id == s.id,
      where:
        t.uncited and s.kind in [:eval, :chat] and t.inserted_at >= ^since and
          t.inserted_at <= ^ctx.now,
      group_by: s.harness,
      select: {s.harness, count(t.id)}
    )
    |> session_scope(ctx)
    |> Repo.all()
    |> Enum.filter(fn {_harness, n} -> n > 0 end)
    |> Map.new(fn {harness, n} -> {to_string(harness), n} end)
  end

  ## status.threads

  @doc """
  What `status.threads` answers here for a caller on another machine
  (`GET /peer/v1/agent/threads`): the threads a `work_only` caller, or a
  personal one, sees at `now`, filtered by `args` (string keys `q`,
  `status`, `project`, `agent`, `limit`) as the tool filters them. `link` is the one domain
  that the link to that machine serves, if it serves one. Then the threads and workers of the
  projects that the owner opened to it are there too (`Ontic.Projects.Shared`), and a thread
  that waits only for what the link may not see does not read as waiting
  (`OnticWeb.Peer.Scope.unseen/1`).
  """
  @spec list_threads(map(), DateTime.t(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def list_threads(args, %DateTime{} = now, opts) do
    scope = if opts[:work_only], do: {:agent, :work}, else: {:agent, :personal}
    threads(args, %{owner(now) | scope: scope}, opts[:link])
  end

  defp threads(args, ctx, link \\ nil) do
    shared = Shared.with_link(link)
    # A snoozed question still counts here, so it is weighed as well.
    unseen = if link, do: OnticWeb.Peer.Scope.unseen(link, Hold.waiting()), else: MapSet.new()

    with {:ok, filter} <- filter(args, ctx, @thread_statuses, @threads_default, link, shared) do
      {hidden, seen} =
        ctx |> thread_rows(unseen, link) |> Enum.split_with(&hidden?(&1, ctx, link))

      rows =
        (unnamed(seen, link) ++ opened(hidden, shared))
        |> Enum.filter(&thread_wanted?(&1, filter))
        |> Enum.sort_by(
          &{rank(&1.status), -DateTime.to_unix(&1.last_active_at, :microsecond), &1.to}
        )

      shown = Enum.take(rows, filter.limit)

      {:ok,
       %{
         instance: Ontic.Instances.name(),
         total: length(rows),
         truncated: length(rows) > length(shown),
         threads: Enum.map(shown, &thread_out/1)
       }}
    end
  end

  defp thread_wanted?(row, filter) do
    status_ok? =
      case filter.status do
        "active" -> not row.settled
        "settled" -> row.settled
        "all" -> true
      end

    status_ok? and (filter.project == nil or row.project_id == filter.project.id) and
      (filter.agent == nil or row[:agent_id] == filter.agent.id) and
      matches?({nil, row}, filter.q)
  end

  defp rank(status) when status in [:waiting, :working, :stuck], do: 0
  defp rank(_status), do: 1

  defp thread_out(row) do
    row
    |> Map.put(:path, Render.path(:chat, row.to))
    |> Map.take([
      :to,
      :path,
      :kind,
      :title,
      :description,
      :agent,
      :agent_slug,
      :project,
      :lead,
      :thread_id,
      :session_id,
      :status,
      :settled,
      :snoozed_until,
      :worktree_branch,
      :group,
      :last_active_at
    ])
    |> Map.reject(fn {_k, v} -> is_nil(v) end)
  end

  # Every thread the sidebar would hold at `ctx.now`, before the domain
  # rule: each chat agent's canonical chat, each open project or standalone
  # thread, and each worker whose newest session runs, is stuck or has a
  # pending hold. Each row carries its domain for the rule. What waits in a thread of `unseen`
  # stays untold, so such a thread reads as its turn alone does.
  defp thread_rows(ctx, unseen, link) do
    now = ctx.now
    held = now |> held() |> Map.drop(MapSet.to_list(unseen))
    newest = now |> newest_chats() |> Map.new(fn {key, s} -> {key, unasked(s, unseen)} end)
    workers = for {s, w, p, a} <- workers(now, held), do: {unasked(s, unseen), w, p, a}

    activity =
      activity(Enum.map(Map.values(newest) ++ Enum.map(workers, &elem(&1, 0)), & &1.id), now)

    groups =
      for group <- groups(ctx, link),
          member <- group.members,
          into: %{},
          do: {member.key, group.name}

    base = %{
      held: held,
      activity: activity,
      groups: groups,
      leads: Projects.Lead.targets(),
      now: now
    }

    Enum.map(chat_agents(now), &chat_row(&1, newest, base)) ++
      Enum.map(open_threads(now), &thread_row(&1, newest, base)) ++
      Enum.map(workers, &worker_row(&1, base))
  end

  # A group's name speaks for all its threads, so a link that serves one domain gets only the
  # names of groups with nothing else in them.
  defp groups(ctx, nil), do: ThreadGroups.list(work: Context.work?(ctx))

  defp groups(_ctx, link),
    do: Enum.filter(ThreadGroups.list(), fn g -> Enum.all?(g.members, &(&1.domain == link)) end)

  defp unasked(%{status: :waiting} = session, unseen),
    do: if(Presence.key(session) in unseen, do: %{session | status: :running}, else: session)

  defp unasked(session, _unseen), do: session

  defp chat_row({agent, project, domain}, newest, base) do
    session = newest[{agent.id, nil}]
    presence = Presence.of(session, Map.get(base.held, {:chat, agent.id}, 0))

    %{
      to: agent.slug,
      kind: :chat,
      title: agent.name,
      agent: agent.name,
      agent_slug: agent.slug,
      agent_id: agent.id,
      project: project && project.slug,
      project_id: project && project.id,
      lead: if({:agent, agent.id} in base.leads, do: true),
      session_id: session && session.id,
      status: presence,
      settled: Agents.tucked?(agent, presence, base.now),
      snoozed_until: agent.snoozed_until,
      group: base.groups[agent.slug],
      last_active_at: last_active(session, agent, base.activity),
      domain: domain
    }
  end

  defp thread_row({thread, agent, project, profile_domain}, newest, base) do
    session = newest[{agent.id, thread.id}]
    presence = Presence.of(session, Map.get(base.held, {:thread, thread.id}, 0))

    %{
      to: thread.id,
      kind: if(thread.project_id, do: :project_thread, else: :standalone_thread),
      title: Threads.label(thread, agent.name),
      description: thread.description,
      agent: agent.name,
      agent_slug: agent.slug,
      agent_id: agent.id,
      project: project && project.slug,
      project_id: thread.project_id,
      lead: if({:thread, thread.id} in base.leads, do: true),
      thread_id: thread.id,
      session_id: session && session.id,
      status: presence,
      settled: Threads.tucked?(thread, presence, base.now),
      snoozed_until: thread.snoozed_until,
      worktree_branch: thread.worktree_branch,
      group: base.groups[thread.id],
      last_active_at: last_active(session, thread, base.activity),
      domain: Threads.domain(thread, project, profile_domain)
    }
  end

  defp worker_row({session, worker, project, agent}, base) do
    ref = session.ticket_ref

    %{
      to: ref,
      kind: :worker,
      title: (worker && worker.title) || ref,
      agent: agent && agent.name,
      agent_slug: agent && agent.slug,
      agent_id: session.agent_id,
      project: project && project.slug,
      project_id: session.project_id,
      ticket: ref,
      session_id: session.id,
      status: Presence.of_worker(session, worker, Map.get(base.held, {:worker, ref}, 0)),
      settled: false,
      group: base.groups[ref],
      last_active_at: last_active(session, session, base.activity),
      domain: (project && project.domain) || session.domain
    }
  end

  # A work caller never sees a personal thread. A thread with no known
  # domain shows, as a profile with no row counts as work.
  # Over a link for personal alone only what is known to be personal does.
  defp hidden?(%{domain: domain}, _ctx, :personal) when domain != :personal, do: true

  defp hidden?(row, ctx, _link),
    do: not Context.sees?(ctx, row.domain, row.project_id)

  # A row without the name of an agent whose own project the link may not see.
  defp unnamed(rows, link) do
    closed = Shared.unnamed(link, for(%{agent_id: "" <> _ = id} <- rows, do: id))

    for row <- rows do
      if row.agent_id in closed do
        title = if row.title == row.agent, do: row.project, else: row.title
        row |> Map.drop([:agent, :agent_slug, :agent_id]) |> Map.put(:title, title)
      else
        row
      end
    end
  end

  # What is left of a row is what it is filtered by, so no filter tells of the rest.
  @opened [:to, :kind, :title, :project, :project_id, :status, :settled, :last_active_at]
  @opened_chat [:lead, :agent, :agent_slug, :agent_id, :thread_id, :session_id, :description]

  defp opened(hidden, shared) do
    Enum.flat_map([agent: :chat, thread: :project_thread, worker: :worker], fn {is, kind} ->
      rows = for %{kind: ^kind} = row <- hidden, do: row
      open = Shared.open(shared, is, Enum.map(rows, &key/1))
      keys = if is == :worker, do: @opened, else: @opened ++ @opened_chat
      for row <- rows, key(row) in open, do: Map.take(row, keys)
    end)
  end

  defp key(%{kind: :chat, agent_id: id}), do: id
  defp key(%{to: to}), do: to

  # Each chat agent with the project its row names (its own, else the one
  # it leads) and its domain: its project's, else its led project's, else
  # its current version's profile's (as `Ontic.ThreadGroups` reads it).
  defp chat_agents(now) do
    from(a in Agent,
      join: v in Version,
      on: v.agent_id == a.id and v.n == a.version,
      left_join: p in Project,
      on: p.id == a.project_id,
      left_join: l in Project,
      on: l.lead_agent_id == a.id,
      left_join: d in ProfileDomain,
      on: d.harness == v.harness and d.profile == v.profile,
      where: a.kind == :chat and a.inserted_at <= ^now,
      order_by: [asc: a.inserted_at, asc: l.inserted_at],
      select: {a, p, l, d.domain}
    )
    |> Repo.all()
    |> Enum.uniq_by(fn {a, _p, _l, _d} -> a.id end)
    |> Enum.map(fn {a, p, l, d} ->
      {a, p || l, (p && p.domain) || (l && l.domain) || d}
    end)
  end

  defp open_threads(now) do
    Repo.all(
      from t in Thread,
        join: a in Agent,
        on: a.id == t.agent_id,
        left_join: p in Project,
        on: p.id == t.project_id,
        left_join: d in ProfileDomain,
        on: d.harness == t.harness and d.profile == t.profile,
        where: is_nil(t.archived_at) and t.inserted_at <= ^now,
        select: {t, a, p, d.domain}
    )
  end

  # The newest chat session of each canonical chat and project thread, any
  # status, by `{agent_id, thread_id}`.
  defp newest_chats(now) do
    newest =
      from(s in Session, where: s.kind == :chat and s.inserted_at <= ^now)
      |> Repo.newest([:agent_id, :thread_id])

    Repo.all(from s in Session, where: s.id in subquery(newest))
    |> Map.new(&{{&1.agent_id, &1.thread_id}, &1})
  end

  # Each worker's newest session, kept when it runs, ended stuck and is
  # neither merged nor stopped, or its thread has a pending hold, as the
  # sidebar lists workers, with its worker row, project and agent.
  defp workers(now, held) do
    newest =
      from(s in Session,
        where: s.kind == :worker and not is_nil(s.ticket_ref) and s.inserted_at <= ^now
      )
      |> Repo.newest([:ticket_ref])

    sessions =
      Repo.all(
        from s in Session,
          left_join: w in Worker,
          on: w.ticket_ref == s.ticket_ref,
          where: s.id in subquery(newest),
          order_by: s.ticket_ref,
          select: {s, %{stopped_at: w.stopped_at, stage: w.stage, merged_at: w.merged_at}}
      )
      |> Enum.filter(fn {s, worker} ->
        Presence.of_worker(s, worker, Map.get(held, {:worker, s.ticket_ref}, 0)) != :off
      end)
      |> Enum.map(&elem(&1, 0))

    refs = Enum.map(sessions, & &1.ticket_ref)
    projects = Enum.map(sessions, & &1.project_id) |> Enum.reject(&is_nil/1)
    agents = Enum.map(sessions, & &1.agent_id)

    by_ref =
      Repo.all(from w in Worker, where: w.ticket_ref in ^refs) |> Map.new(&{&1.ticket_ref, &1})

    by_project = Repo.all(from p in Project, where: p.id in ^projects) |> Map.new(&{&1.id, &1})
    by_agent = Repo.all(from a in Agent, where: a.id in ^agents) |> Map.new(&{&1.id, &1})

    for s <- sessions,
        do: {s, by_ref[s.ticket_ref], by_project[s.project_id], by_agent[s.agent_id]}
  end

  # Pending holds of the kinds a thread shows, opened by `now`, per thread
  # key, as `Ontic.Agents.Presence` counts them: a helper's toward its
  # parent's thread.
  defp held(now) do
    Repo.all(
      from h in Hold,
        left_join: s in Session,
        on: s.id == h.session_id,
        left_join: p in Session,
        on: p.id == coalesce(s.root_session_id, s.parent_session_id) and s.kind == :helper,
        where: ^Hold.waiting(),
        where: h.kind in ^Presence.hold_kinds() and h.inserted_at <= ^now,
        select:
          {%{
             agent_id: h.agent_id,
             kind: s.kind,
             ticket_ref: s.ticket_ref,
             thread_id: s.thread_id
           },
           %{agent_id: p.agent_id, kind: p.kind, ticket_ref: p.ticket_ref, thread_id: p.thread_id}}
    )
    |> Enum.reduce(%{}, fn {own, parent}, acc ->
      owner = if parent.agent_id, do: parent, else: own
      Map.update(acc, Presence.key(owner), 1, &(&1 + 1))
    end)
  end

  # Per session: its newest turn's end, or a running turn's start, among
  # the turns that began by `now`.
  defp activity([], _now), do: %{}

  defp activity(ids, now) do
    Repo.all(
      from t in Turn,
        where: t.session_id in ^ids and t.inserted_at <= ^now,
        group_by: t.session_id,
        select: {t.session_id, type(max(coalesce(t.ended_at, t.started_at)), :utc_datetime_usec)}
    )
    |> Map.new()
  end

  defp last_active(nil, owner, _activity), do: owner.inserted_at
  defp last_active(session, _owner, activity), do: activity[session.id] || session.inserted_at

  # The answer of this machine, or of the one that `instance` names, as it came but for the paths,
  # which lead there from here.
  defp here_or_there(args, ctx, path, what, here) do
    case optional(args, "instance") do
      instance when instance in [nil, ""] ->
        here.()

      instance ->
        if instance == Instances.name() do
          here.()
        else
          with {:ok, answer} <- Elsewhere.ask(instance, path, remote_params(args), ctx, what),
               do: {:ok, Map.new(answer, &there(&1, instance))}
        end
    end
  end

  defp remote_params(args),
    do: for(key <- @remote_params, args[key] not in [nil, ""], into: %{}, do: {key, args[key]})

  defp there({key, rows}, instance) when key in ["live", "ended", "workers"] and is_list(rows),
    do: {key, Enum.map(rows, &session_there(&1, instance))}

  defp there(pair, _instance), do: pair

  defp session_there(%{"id" => "" <> _ = id} = row, instance),
    do: Map.put(row, "path", Render.path(:session, {instance, id}))

  defp session_there(row, _instance), do: row

  # The same list on another of the owner's machines. Every handle comes back named
  # `<instance>/<to>`, so messages.send reaches it there.
  defp remote_threads(instance, args, ctx) do
    if instance == Instances.name() do
      threads(args, ctx)
    else
      with {:ok, answer} <-
             Elsewhere.ask(instance, "/threads", remote_params(args), ctx, "threads") do
        case answer do
          %{"threads" => rows} when is_list(rows) ->
            groups = ThreadGroups.there(instance, work: Context.work?(ctx))
            {:ok, %{answer | "threads" => Enum.map(rows, &prefixed(&1, instance, groups))}}

          _none ->
            {:error, "#{instance} answered with no list of threads."}
        end
      end
    end
  end

  defp prefixed(%{"to" => to} = row, instance, groups) when is_binary(to) do
    named = %{"to" => instance <> "/" <> to, "path" => Render.path(:chat, {instance, to})}
    row = Map.merge(row, named)
    if group = groups[to], do: Map.put(row, "group_here", group), else: row
  end

  defp prefixed(row, _instance, _groups), do: row

  ## What another machine reads here

  @doc """
  What `tool` (waiting, workers, sessions, usage or since) answers here for a caller on another machine
  (`/peer/v1/agent`): what a `work_only` caller, or a personal one, sees at `now`. `link` is the
  one domain that the link to that machine serves, if it serves one. Then nothing goes out that
  is not known to be of that domain, and no name of an agent or a login that is not.
  """
  @spec for_link(
          :waiting | :workers | :sessions | :usage | :since,
          map(),
          DateTime.t(),
          keyword()
        ) ::
          {:ok, map()} | {:error, String.t()}
  def for_link(tool, args, %DateTime{} = now, opts) do
    scope = if opts[:work_only], do: {:agent, :work}, else: {:agent, :personal}
    ctx = %{owner(now) | scope: scope}

    case tool do
      :waiting -> {:ok, waiting(ctx, opts[:link])}
      :workers -> {:ok, worker_sessions(ctx, opts[:link])}
      :sessions -> sessions(args, ctx, opts[:link])
      :since -> since(args, ctx, opts[:link])
      :usage -> {:ok, Limits.read_for(opts[:link] || if(opts[:work_only], do: :work))}
    end
  end

  ## status.workers

  defp worker_sessions(ctx, link \\ nil) do
    workers =
      from(s in Session,
        where: s.kind == :worker and s.status != :ended and s.inserted_at <= ^ctx.now
      )
      |> session_scope(ctx)
      |> order(:started_at)
      |> Repo.all()
      |> of_link(link)

    logins = link && Domains.snapshot(nil)
    %{workers: Enum.map(workers, &(&1 |> session() |> login_for(&1, link, logins)))}
  end

  defp of_link(sessions, nil), do: sessions
  defp of_link(sessions, link), do: OnticWeb.Peer.Scope.of_domain(sessions, link)

  # A link for one domain names no login of the other, also not that of a session it shares.
  defp login_for(row, _session, nil, _logins), do: row

  defp login_for(row, session, link, logins) do
    if Domains.mapped_domain(logins, {session.harness, session.profile}) == link,
      do: row,
      else: Map.delete(row, :profile)
  end

  # How many holds wait per thread, as far as the link may see what waits there.
  defp held_for(now, nil), do: held(now)

  defp held_for(now, link) do
    unseen = OnticWeb.Peer.Scope.unseen(link, Hold.waiting())
    now |> held() |> Map.drop(MapSet.to_list(unseen))
  end

  ## status.sessions

  defp sessions(args, ctx, link \\ nil) do
    with {:ok, filter} <- filter(args, ctx, @session_statuses, @list_cap, link) do
      day_ago = DateTime.add(ctx.now, -1, :day)

      found =
        from(s in Session,
          where: s.inserted_at <= ^ctx.now and (s.status != :ended or s.ended_at >= ^day_ago)
        )
        |> session_scope(ctx)
        |> owned_by(filter)
        |> enriched()
        |> Repo.all()
        |> shared_rows(link)

      weighed = GoOn.weigh(Enum.map(found, &elem(&1, 0)), held_for(ctx.now, link), ctx.now)

      logins = link && Domains.snapshot(nil)

      {live, ended} =
        found
        |> Enum.map(fn {s, row} -> {s, login_for(row, s, link, logins)} end)
        |> Enum.filter(&matches?(&1, filter.q))
        |> Enum.split_with(fn {s, _row} -> s.status != :ended end)

      live = if filter.status == "ended", do: [], else: live
      ended = if filter.status == "live", do: [], else: Enum.sort(ended, &newer_end?/2)
      shown = Enum.take(ended, filter.limit)

      {:ok,
       %{
         live: Enum.map(live, &elem(&1, 1)),
         ended: for({s, row} <- shown, do: Map.put(row, :can_go_on, GoOn.words(s, weighed))),
         total_live: length(live),
         total_ended: length(ended),
         truncated: length(ended) > length(shown)
       }}
    end
  end

  # Over a link for one domain an agent whose own project it may not see goes without a name.
  defp shared_rows(found, nil), do: Enum.map(found, &session_row/1)

  defp shared_rows(found, link) do
    of_link = found |> Enum.map(&elem(&1, 0)) |> of_link(link) |> MapSet.new(& &1.id)
    found = Enum.filter(found, fn row -> elem(row, 0).id in of_link end)
    closed = Shared.unnamed(link, for({_s, %Agent{id: id}, _p, _t, _w} <- found, do: id))

    for {s, agent, project, thread, worker} <- found do
      agent = if agent && agent.id not in closed, do: agent
      session_row({s, agent, project, thread, worker})
    end
  end

  # Narrows to one project's or agent's sessions.
  defp owned_by(query, %{project: project, agent: agent}) do
    query = if project, do: from(s in query, where: s.project_id == ^project.id), else: query
    if agent, do: from(s in query, where: s.agent_id == ^agent.id), else: query
  end

  # Each session with its agent, project slug, thread and worker title, in
  # the one query.
  defp enriched(query) do
    from(s in query,
      left_join: a in Agent,
      as: :agent,
      on: a.id == s.agent_id,
      left_join: p in Project,
      as: :project,
      on: p.id == s.project_id,
      left_join: t in Thread,
      as: :thread,
      on: t.id == s.thread_id,
      left_join: w in Worker,
      as: :worker,
      on: w.ticket_ref == s.ticket_ref and s.kind == :worker,
      order_by: [asc: s.inserted_at],
      select: {s, a, p.slug, t, w.title}
    )
  end

  # A session's title is its thread's, else its worker's. Any other session
  # (a side chat, a helper, an eval) has none, so it never reads as its
  # agent's canonical chat.
  defp session_row({s, agent, project, thread, worker_title}) do
    title =
      cond do
        thread -> Threads.label(thread, agent && agent.name)
        s.kind == :worker -> worker_title
        true -> nil
      end

    row =
      s
      |> session()
      |> Map.merge(%{
        agent: agent && agent.name,
        agent_slug: agent && agent.slug,
        project: project,
        thread_id: s.thread_id,
        title: title
      })
      |> Map.reject(fn {_k, v} -> is_nil(v) end)

    {s, row}
  end

  defp newer_end?({a, _}, {b, _}) do
    case DateTime.compare(a.ended_at, b.ended_at) do
      :gt -> true
      :lt -> false
      :eq -> a.id >= b.id
    end
  end

  ## Filters

  # The filters status.threads and status.sessions share: `q`, `status`
  # (one of `statuses`, the first by default for sessions, active for
  # threads), `project` and `agent` the caller can see, and `limit` within
  # 1..50.
  defp filter(args, ctx, statuses, limit, link, shared \\ Shared.with_link(nil)) do
    default = if statuses == @thread_statuses, do: "active", else: hd(statuses)
    status = optional(args, "status") || default
    q = optional(args, "q")

    with :ok <- one_of(status, statuses),
         {:ok, project} <-
           scoped(
             args,
             "project",
             &(project(&1, ctx, link) || opened_project(&1, shared)),
             "project"
           ),
         {:ok, agent} <-
           scoped(
             args,
             "agent",
             &(visible_agent(&1, ctx, link) || opened_agent(&1, shared)),
             "agent"
           ) do
      {:ok,
       %{
         q: q && String.downcase(q),
         status: status,
         project: project,
         agent: agent,
         limit: (integer(args, "limit") || limit) |> max(1) |> min(@list_cap)
       }}
    end
  end

  defp one_of(value, values) do
    if value in values,
      do: :ok,
      else: {:error, "status must be one of #{Enum.join(values, ", ")}."}
  end

  defp scoped(args, key, find, noun) do
    case optional(args, key) do
      nil ->
        {:ok, nil}

      value ->
        if found = find.(value), do: {:ok, found}, else: {:error, "Unknown #{noun} #{value}."}
    end
  end

  defp opened_project(key, %{projects: opened}),
    do: opened[key] || Enum.find(Map.values(opened), &(&1.slug == key))

  defp opened_agent(key, shared) do
    with %Agent{} = agent <- Agents.get(key),
         do: if(Shared.open?(shared, :agent, agent.id), do: agent)
  end

  # What a link for personal alone may not see reads as unknown.
  defp project(key, ctx, link) do
    with %{domain: domain} = project <- project(key, ctx),
         do: if(link != :personal or domain == :personal, do: project)
  end

  defp visible_agent(key, ctx, link) do
    with %Agent{} = agent <- visible_agent(key, ctx) do
      if link != :personal or ThreadGroups.domain({:agent, agent.id}) == :personal, do: agent
    end
  end

  # An agent the caller may see: a work caller gets the same answer for a
  # personal agent as for one that does not exist.
  defp visible_agent(key, ctx) do
    with %Agent{} = agent <- Agents.get(key),
         true <- DateTime.compare(agent.inserted_at, ctx.now) != :gt,
         true <-
           Context.sees?(ctx, ThreadGroups.domain({:agent, agent.id}), agent.project_id) do
      agent
    else
      _hidden -> nil
    end
  end

  @matched [:title, :agent, :agent_slug, :project, :ticket, :worktree_branch]

  defp matches?(_row, nil), do: true

  defp matches?({_s, row}, q) do
    Enum.any?(@matched, fn key ->
      value = Map.get(row, key)
      is_binary(value) and String.contains?(String.downcase(value), q)
    end)
  end

  ## Scoping

  # The items or holds of `query` that the caller may see, oldest first. A work session gets those
  # of work projects, and of those without a project the ones known to be of work.
  defp waiting_rows(query, ctx) do
    if Context.work?(ctx) do
      from(r in query,
        left_join: p in Project,
        on: p.id == r.project_id,
        where: is_nil(r.project_id) or p.domain == :work
      )
      |> order(:inserted_at)
      |> Repo.all()
      |> known_work(ctx)
    else
      query |> order(:inserted_at) |> Repo.all()
    end
  end

  # An item of a hold goes by its hold, which knows both sides of a message between the domains.
  defp known_work(things, ctx) do
    loose = Enum.filter(things, &is_nil(&1.project_id))
    ids = for %Item{refs: %{"hold_id" => id}} <- loose, do: id
    holds = Map.new(Repo.all(from h in Hold, where: h.id in ^ids), &{&1.id, &1})

    rows =
      for thing <- loose do
        data =
          case thing do
            %Hold{} = hold -> %{hold: hold}
            item -> if hold = holds[item.refs["hold_id"]], do: %{hold: hold}, else: %{item: item}
          end

        %Row{id: thing.id, group: nil, kind: nil, source: :ontic, title: "", data: data}
      end

    domains = Place.domains(rows)
    cites = Visible.facts(ctx, Enum.flat_map(rows, &cites/1))

    work =
      for row <- rows,
          domains[row.id] == :work,
          not names_personal?(row),
          Enum.all?(cites(row), &Map.has_key?(cites, &1)),
          into: MapSet.new(),
          do: row.id

    Enum.filter(things, &(&1.project_id != nil or &1.id in work))
  end

  defp cites(%Row{data: %{hold: hold}}), do: hold.cites || []
  defp cites(_row), do: []

  defp names_personal?(%Row{data: %{hold: %Hold{payload: %{} = payload}}}),
    do: "personal" in [payload["sender_domain"], payload["target_domain"]]

  defp names_personal?(_row), do: false

  # A session of a work project, or with no project on a work profile, whose
  # thread (when it has one) still sits in work now (Threads.domain/1). A
  # plain thread that ran on a work profile and was later attached to a
  # personal project keeps its old work sessions, which would otherwise
  # carry the thread's new title across.
  defp session_scope(query, ctx) do
    if Context.work?(ctx) do
      from(s in query,
        left_join: p in Project,
        on: p.id == s.project_id,
        left_join: t in Thread,
        on: t.id == s.thread_id,
        left_join: tp in Project,
        on: tp.id == t.project_id,
        left_join: td in ProfileDomain,
        on: td.harness == t.harness and td.profile == t.profile,
        where:
          ((not is_nil(p.id) and (p.domain == :work or p.id in ^List.wrap(ctx.shared_project_id))) or
             (is_nil(p.id) and s.domain == :work)) and
            (is_nil(t.id) or
               (not is_nil(t.project_id) and
                  (tp.domain == :work or tp.id in ^List.wrap(ctx.shared_project_id))) or
               (is_nil(t.project_id) and (is_nil(t.domain) or t.domain != :personal) and
                  (is_nil(td.domain) or td.domain == :work)))
      )
    else
      query
    end
  end

  # A session sees a change only when it wrote a row. One that wrote none (a
  # repeated assert, say) shows nothing, and its reason can quote a value
  # the owner has since retired. A work session also needs every row in a work
  # project.
  defp change_scope(query, ctx, link) do
    only = link || if(Context.work?(ctx), do: :work)

    query =
      from(c in query,
        where: fragment("EXISTS (SELECT 1 FROM change_rows r WHERE r.change_id = ?)", c.id)
      )

    if only do
      from(c in query,
        where:
          fragment(
            "NOT EXISTS (SELECT 1 FROM change_rows r LEFT JOIN projects p ON p.id = r.project_id WHERE r.change_id = ? AND (p.id IS NULL OR p.domain <> ?))",
            c.id,
            ^to_string(only)
          )
      )
    else
      query
    end
  end

  # A work session sees no change about a fact or node outside its domain,
  # whatever project its rows sit in. The database applies the rule, so no
  # change outside the page is loaded.
  defp about_scope(query, ctx) do
    if Context.work?(ctx) do
      window = select(query, [c], c.id)

      facts =
        from(a in subquery(named_facts(window)),
          as: :named,
          where:
            not exists(
              from([fact: f] in Visible.domain_facts(ctx), where: f.id == parent_as(:named).id)
            ),
          select: a.change_id
        )

      nodes =
        from(a in subquery(named_nodes(window)),
          as: :named,
          where:
            not exists(
              from([node: n] in Visible.domain_nodes(ctx), where: n.id == parent_as(:named).id)
            ),
          select: a.change_id
        )

      from(c in query, where: c.id not in subquery(union_all(facts, ^nodes)))
    else
      query
    end
  end

  # The items whose facts all sit in the session's domain, and those facts.
  defp in_domain_items(items, ctx) do
    facts = Visible.facts(ctx, Enum.flat_map(items, &item_fact_ids/1))
    {Enum.filter(items, fn i -> Enum.all?(item_fact_ids(i), &Map.has_key?(facts, &1)) end), facts}
  end

  defp project(key, ctx) do
    Projects.get_by_id_or_slug(key, as: Context.read_scope(ctx))
  end

  ## Rendering

  defp order(query, field), do: from(r in query, order_by: [asc_nulls_last: field(r, ^field)])

  defp session(%Session{} = s) do
    %{
      id: s.id,
      path: Render.path(:session, s.id),
      kind: s.kind,
      harness: s.harness,
      model: s.model,
      profile: s.profile,
      status: s.status,
      ticket: s.ticket_ref,
      project_id: s.project_id,
      started_at: s.started_at,
      ended_at: s.ended_at,
      end_reason: s.end_reason,
      limit_resets_at: if(s.end_reason == :quota, do: s.reset_at)
    }
    |> Map.reject(fn {_k, v} -> is_nil(v) end)
  end

  # What each change is about: the facts and nodes it wrote, and the facts
  # named by the source links, conflicts and pending items it wrote, as
  # %{change_id => %{facts: [id], nodes: [id]}} for the changes about any.
  defp about([]), do: %{}

  defp about(change_ids) do
    window = from(c in Change, where: c.id in ^change_ids, select: c.id)

    Enum.concat(
      for(r <- Repo.all(named_facts(window)), do: {r.change_id, :facts, r.id}),
      for(r <- Repo.all(named_nodes(window)), do: {r.change_id, :nodes, r.id})
    )
    |> Enum.reduce(%{}, fn {change, key, id}, acc ->
      acc
      |> Map.put_new(change, %{facts: [], nodes: []})
      |> update_in([change, key], &[id | &1])
    end)
  end

  # change_rows keeps each row's key as text, and some tables key by name,
  # so a key is read as a uuid only on a row of the table named.
  defmacrop key(row, table) do
    quote do
      type(
        fragment(
          "CASE WHEN ? = ? THEN ? END",
          unquote(row).table_name,
          unquote(table),
          type(unquote(row).row_id, Ecto.UUID)
        ),
        Ecto.UUID
      )
    end
  end

  @fact_keys ["fact_id", "fact_a_id", "fact_b_id", "previous_fact_id"]
  @fact_lists ["fact_ids", "rule_ids"]

  # The facts the changes in `window`, a query of change ids, are about, as
  # %{change_id, id}: those they wrote, and those named by the source links,
  # conflicts and pending items they wrote.
  defp named_facts(window) do
    rows = from(r in "change_rows", where: r.change_id in subquery(window))

    wrote =
      from(r in rows,
        where: r.table_name == "facts",
        select: %{change_id: type(r.change_id, Ecto.UUID), id: key(r, "facts")}
      )

    sources =
      from(r in rows,
        join: s in FactSource,
        on: s.id == key(r, "fact_sources"),
        select: %{change_id: type(r.change_id, Ecto.UUID), id: s.fact_id}
      )

    conflicts =
      for side <- [:fact_a_id, :fact_b_id] do
        from(r in rows,
          join: c in Conflict,
          on: c.id == key(r, "conflicts"),
          select: %{change_id: type(r.change_id, Ecto.UUID), id: field(c, ^side)}
        )
      end

    # The facts a pending item's refs name, one id per row: under each of
    # @fact_keys, and in the lists under @fact_lists. Text that is not a uuid
    # names no fact.
    items =
      from(r in rows,
        join: i in Item,
        on: i.id == key(r, "pending_items"),
        join: e in json_each(i.refs),
        on: e.key in ^(@fact_lists ++ @fact_keys),
        join: v in json_items(e.value),
        on: uuid?(v.value),
        select: %{
          change_id: type(r.change_id, Ecto.UUID),
          id: type(v.value, Ecto.UUID)
        }
      )

    Enum.reduce([sources | conflicts] ++ [items], wrote, &union_all(&2, ^&1))
  end

  # The nodes the changes in `window` wrote, as %{change_id, id}.
  defp named_nodes(window) do
    from(r in "change_rows",
      where: r.change_id in subquery(window) and r.table_name == "nodes",
      select: %{change_id: type(r.change_id, Ecto.UUID), id: key(r, "nodes")}
    )
  end

  # The facts and nodes the changes are about that sit in the session's
  # domain.
  defp in_domain(about, ctx) do
    %{
      facts: Visible.facts(ctx, Enum.flat_map(Map.values(about), & &1.facts)),
      nodes: Visible.nodes(ctx, Enum.flat_map(Map.values(about), & &1.nodes))
    }
  end

  # The standing facts and nodes the changes are about, as the session sees
  # them: facts by ref, nodes in brief.
  defp seen(about, ctx) do
    %{facts: facts, nodes: nodes} = in_domain(about, ctx)

    %{
      facts: for({id, %{ref: ref, standing?: true}} <- facts, into: %{}, do: {id, ref}),
      nodes:
        for({id, %Node{retired_at: nil} = n} <- nodes, into: %{}, do: {id, Render.node_brief(n)})
    }
  end

  # A link for one domain gets no name of a node that is not known to be of it.
  defp of_link_nodes(seen, nil), do: seen

  defp of_link_nodes(seen, link) do
    ids = Map.keys(seen.nodes)
    known = Repo.all(from n in Node, where: n.id in ^ids and n.domain == ^link, select: n.id)
    %{seen | nodes: Map.take(seen.nodes, known)}
  end

  # A change about nothing reads as its reason. One about facts or nodes
  # reads as the ones that still stand, since its reason can quote a value
  # or a name the owner has since retired.
  defp what(%Change{reason: reason}, nil, _seen), do: %{reason: reason}

  defp what(_change, about, seen) do
    for {key, ids} <- about, ids != [], into: %{} do
      {key,
       ids |> Enum.uniq() |> Enum.map(&seen[key][&1]) |> Enum.reject(&is_nil/1) |> Enum.sort()}
    end
  end

  # The facts an item's refs name.
  defp item_fact_ids(%Item{refs: refs}) do
    for id <- Enum.flat_map(@fact_lists ++ @fact_keys, &List.wrap(refs[&1])),
        is_binary(id),
        {:ok, uuid} <- [Ecto.UUID.cast(id)],
        uniq: true,
        do: uuid
  end

  # A summary can quote a fact's value, so an item about a fact that no
  # longer stands keeps its summary to itself.
  defp summary(%Item{} = item, facts, questions) do
    if Enum.all?(item_fact_ids(item), &facts[&1].standing?),
      do: waiting_summary(item, questions),
      else: "#{item.kind} on a fact #{Ontic.Identity.display_name()} has since corrected."
  end

  defp waiting_summary(%Item{kind: :hold, refs: %{"hold_id" => id}} = item, questions) do
    Map.get(questions, id, item.summary)
  end

  defp waiting_summary(item, _questions), do: item.summary

  defp age_days(at, now), do: div(DateTime.diff(now, at, :second), 86_400)

  defp agent_names(changes, link) do
    refs = for %Change{actor_kind: :agent, actor_id: id} <- changes, do: id
    actors = Agents.actors(refs)
    closed = Shared.unnamed(link, for({_ref, agent} <- actors, do: agent.id))
    for {ref, agent} <- actors, agent.id not in closed, into: %{}, do: {ref, agent.name}
  end

  # Another machine never reads the name of a third one.
  defp who(%Change{actor_kind: :remote_agent}, _names, link) when link != nil,
    do: "An agent on another machine"

  defp who(change, names, _link), do: who(change, names)

  defp who(%Change{actor_kind: :owner}, _names),
    do: "#{Ontic.Identity.display_name()}"

  defp who(%Change{actor_kind: :system}, _names), do: "Ontic"
  defp who(%Change{actor_kind: :backfill}, _names), do: "The backfill"
  defp who(%Change{actor_kind: :agent, actor_id: id}, names), do: Map.get(names, id, "An agent")

  defp who(%Change{actor_kind: :remote_agent, actor_id: id}, _names), do: Change.remote_agent(id)
end
