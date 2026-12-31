defmodule OnticWeb.Entities do
  @moduledoc """
  What the links in an agent's prose point at (ontic.web.threads.req.entity_links).

  `OnticWeb.Markdown` finds them and stays pure: a page hands it the
  vocabulary, the slugs it may link bare, and draws each part it answers
  from what `resolve/2` knows. The page filters cached destinations by focus.

  A page holds one `t:links/0` map: the vocabulary and the entities it has
  looked up, nil for a key nothing matches, so a key is read once.
  """
  import Ecto.Query, only: [from: 2, union_all: 2]
  import Ontic.Threads.Thread, only: [own_domain: 2]

  use OnticWeb, :verified_routes

  alias Ontic.{Helpers, Repo, Threads}
  alias Ontic.Agents.Version
  alias Ontic.Domains.ProfileDomain
  alias OnticWeb.{BuildLinks, CardLinks, CommitLinks, DomainFocus, Markdown}
  alias OnticWeb.{OutsideLinks, PageLinks, PullLinks}
  alias Ontic.Agents.{Agent, Icon, Presence}
  alias Ontic.Projects.Project
  alias Ontic.Sessions.Session
  alias Ontic.Threads.Thread
  alias Ontic.Workers.Worker

  @type key ::
          {:project
           | :agent
           | :chat
           | :session
           | :uuid
           | :pull
           | :card
           | :commit
           | :build
           | :outside, String.t()}

  @type entity :: %{
          required(:kind) => :project | :agent | :thread | :session | :page,
          required(:name) => String.t(),
          required(:href) => String.t(),
          optional(:id) => String.t(),
          optional(:scope) => atom() | {atom(), String.t() | nil},
          optional(:project_id) => String.t() | nil,
          optional(:mark) => term(),
          optional(:harness) => atom() | nil,
          optional(:presence) => Presence.t() | nil,
          optional(:ended_at) => DateTime.t() | nil
        }

  @type links :: %{
          optional(:focus) => DomainFocus.focus(),
          optional(:instance) => String.t(),
          optional(:named) => true,
          optional(:repo) => String.t() | nil,
          vocab: %{(String.t() | {:machine, String.t()}) => :project | :agent | :machine},
          known: %{key() => entity() | nil}
        }

  @title 40

  @doc "No vocabulary and nothing known: prose with no links."
  @spec none() :: links()
  def none, do: %{vocab: %{}, known: %{}}

  @doc """
  The links of a thread or session that the linked machine `instance` runs. What its agents
  link by hand is that machine's. `names` are what it says of the things a message names
  (`OnticWeb.ThreadLive.RemoteNames.read/2`). From an older Ontic there are none, and then no bare
  slug links and a link by hand opens the page it writes.
  """
  @spec linked(String.t(), map() | nil) :: links()
  def linked(instance, names \\ nil),
    do:
      none()
      |> Map.merge(names || %{})
      |> Map.put(:instance, instance)
      |> Map.update!(:vocab, &Map.merge(&1, machines(instance)))

  # The names of the machines but `own`, whose prose it is, for the refs of their cards.
  defp machines(own) do
    names = [Ontic.Instances.name() | Enum.map(Ontic.Fleet.Store.list(), & &1.name)]
    for name <- names, name != own, into: %{}, do: {{:machine, String.downcase(name)}, :machine}
  end

  @doc """
  The slugs prose may link: every project and every chat agent but the
  plain one, a project winning when both hold a slug.
  """
  @spec vocabulary() :: map()
  def vocabulary, do: load().vocab

  @doc """
  The vocabulary with every project and agent in it already known, in one
  read: what a page builds once when it mounts.
  """
  @spec load() :: links()
  def load do
    projects =
      from p in Project,
        select: %{
          kind: type(^"project", :string),
          id: p.id,
          slug: p.slug,
          name: p.name,
          project_id: p.id,
          domain: p.domain,
          space_id: p.space_id,
          icon_shape: type(^nil, :string),
          icon_hue: type(^nil, :string)
        }

    agents = from a in agent_query(), where: a.slug != ^Threads.plain_slug()

    # Agents first, so a project that shares a slug wins.
    rows = Enum.sort_by(Repo.all(union_all(agents, ^projects)), &(&1.kind == "project"))

    none = %{none() | vocab: machines(Ontic.Instances.name())}

    Enum.reduce(rows, none, fn
      %{kind: "agent"} = a, links ->
        agent = Map.put(a, :kind, :chat)

        %{
          vocab: Map.put(links.vocab, a.slug, :agent),
          known: Map.put(links.known, {:agent, a.slug}, agent(agent))
        }

      p, links ->
        %{
          vocab: Map.put(links.vocab, p.slug, :project),
          known: Map.put(links.known, {:project, p.slug}, project(p))
        }
    end)
  end

  defp agent_query do
    from a in Agent,
      left_join: p in Project,
      on: p.id == a.project_id,
      left_join: l in Project,
      on: l.lead_agent_id == a.id,
      left_join: v in Version,
      on: v.agent_id == a.id and v.n == a.version,
      left_join: d in ProfileDomain,
      on: d.harness == v.harness and d.profile == v.profile,
      where: a.kind == :chat,
      select: %{
        kind: type(^"agent", :string),
        id: a.id,
        slug: a.slug,
        name: a.name,
        project_id: coalesce(p.id, l.id),
        domain: coalesce(p.domain, coalesce(l.domain, d.domain)),
        space_id:
          type(
            fragment("CASE WHEN ? IS NULL THEN ? ELSE ? END", p.id, l.space_id, p.space_id),
            :binary_id
          ),
        icon_shape: a.icon_shape,
        icon_hue: a.icon_hue
      }
  end

  @doc """
  `links` with each of `keys` it has not read yet looked up: a project or
  agent by slug, `/chat/<key>` as a thread id, a chat agent's slug or a
  worker's ticket, a session by id, and a bare UUID as a thread, else a
  session. A key nothing matches is kept as nil.
  """
  @spec resolve(links(), [key()]) :: links()
  def resolve(%{instance: _} = links, _keys), do: links

  def resolve(links, keys) do
    case Enum.reject(Enum.uniq(keys), &Map.has_key?(links.known, &1)) do
      [] -> links
      new -> %{links | known: Map.merge(links.known, find(new, links[:repo]))}
    end
  end

  @doc """
  `links` for prose in which the number of a pull request or the hash of a commit alone means
  `repo`, or nothing.
  """
  @spec in_repo(links(), String.t() | nil) :: links()
  def in_repo(links, repo) do
    if links[:repo] == repo,
      do: links,
      else:
        %{
          links
          | known: Map.reject(links.known, fn {{kind, _}, _} -> kind in [:pull, :commit] end)
        }
        |> Map.put(:repo, repo)
  end

  @doc "`links` with the state that each pull request and decision card in it has now."
  @spec refresh(links()) :: links()
  def refresh(links) do
    case for({kind, _key} = key when kind in [:pull, :card] <- Map.keys(links.known), do: key) do
      [] -> links
      keys -> %{links | known: Map.merge(links.known, find(keys, links[:repo]))}
    end
  end

  defp kind(kind, found), do: Map.new(found, fn {key, entity} -> {{kind, key}, entity} end)

  defp pulls(keys, repo),
    do: for({key, pull} <- PullLinks.find(keys, repo), into: %{}, do: {{:pull, key}, pull})

  defp cards(keys) do
    found = CardLinks.find(for {:card, ref} <- keys, do: ref)
    Map.new(found, fn {ref, card} -> {{:card, ref}, card} end)
  end

  @doc "`resolve/2` for every key `text` names (`OnticWeb.Markdown.entity_keys/1`)."
  @spec resolve_text(links(), String.t() | nil) :: links()
  def resolve_text(links, text), do: resolve(links, OnticWeb.Markdown.entity_keys(text))

  @doc "What a part names, from the page's links: hidden destinations stay distinct from unknown keys."
  @spec lookup(links() | nil, OnticWeb.Markdown.entity_kind() | :uuid, String.t()) ::
          entity() | :hidden | :away | :unknown
  def lookup(%{focus: focus} = links, kind, key), do: lookup(links, kind, key, focus)
  def lookup(links, kind, key), do: lookup(links, kind, key, DomainFocus.get())

  def focused(links, focus), do: Map.put(links, :focus, focus)

  def mentions?(%{vocab: vocab}, text) do
    Markdown.entity_keys(text) != [] or Markdown.mentions_slug?(text, vocab)
  end

  def lookup(nil, _, _, _), do: :unknown

  def lookup(links, :page, key, _focus), do: key |> PageLinks.place(links[:instance]) |> page()
  def lookup(%{named: true, known: known}, kind, key, focus), do: known(known, kind, key, focus)

  def lookup(%{instance: instance}, kind, key, _focus) do
    case kind do
      :project ->
        %{kind: :project, name: key, href: PageLinks.there(instance, "/projects/" <> key)}

      :chat ->
        page({:ok, PageLinks.there(instance, "/chat/" <> key)})

      :session ->
        page({:ok, PageLinks.there(instance, "/sessions/" <> key)})

      :agent ->
        page({:ok, PageLinks.there(instance, "/agents/" <> key)})

      _named_by_it ->
        :unknown
    end
  end

  def lookup(%{known: known}, kind, key, focus), do: known(known, kind, key, focus)

  defp known(known, kind, key, focus) do
    if entity = known[{kind, key}] do
      domain =
        case entity[:scope] do
          {domain, space_id} -> DomainFocus.project_domain(domain, space_id, focus)
          domain -> domain
        end

      if DomainFocus.matches?(domain, focus), do: entity, else: :hidden
    else
      :unknown
    end
  end

  @doc "Whether the session of `ctx` may read `entity`, by the rule of its tools (`Ontic.Tools.Context.sees?/3`)."
  @spec seen_by?(entity(), Ontic.Tools.Context.t()) :: boolean()
  def seen_by?(entity, ctx) do
    domain = with {domain, _space} <- entity[:scope], do: domain
    Ontic.Tools.Context.sees?(ctx, domain, entity[:project_id])
  end

  defp page({:ok, href}), do: %{kind: :page, name: href, href: href}
  defp page(:away), do: :away
  defp page(nil), do: :unknown

  defp scope(nil, domain, _space), do: domain
  defp scope(_, domain, space), do: {domain, space}

  # Keys by id read their threads, sessions and what those name a table at
  # a time, so a reply that names twenty sessions costs a few reads, not
  # twenty times as many. A slug reads on its own: only a link by hand
  # names one the vocabulary lacks.
  defp find(keys, repo) do
    {pulls, keys} = Enum.split_with(keys, &match?({:pull, _key}, &1))
    {cards, keys} = Enum.split_with(keys, &match?({:card, _ref}, &1))
    {commits, keys} = Enum.split_with(keys, &match?({:commit, _key}, &1))
    {builds, keys} = Enum.split_with(keys, &match?({:build, _version}, &1))
    {outside, keys} = Enum.split_with(keys, &match?({:outside, _key}, &1))
    {by_id, by_slug} = Enum.split_with(keys, &(id_of(&1) != nil))

    pulls
    |> Enum.map(&elem(&1, 1))
    |> pulls(repo)
    |> Map.merge(cards(cards))
    |> Map.merge(kind(:commit, CommitLinks.find(Enum.map(commits, &elem(&1, 1)), repo)))
    |> Map.merge(kind(:build, BuildLinks.find(Enum.map(builds, &elem(&1, 1)))))
    |> Map.merge(kind(:outside, OutsideLinks.find(Enum.map(outside, &elem(&1, 1)))))
    |> Map.merge(find_ids(by_id))
    |> Map.merge(Map.new(by_slug, &{&1, find_slug(&1)}))
  end

  defp id_of({kind, key}) when kind in [:uuid, :session, :chat] do
    case Ontic.UUID.cast_text(key) do
      {:ok, id} -> id
      :error -> nil
    end
  end

  defp id_of(_key), do: nil

  defp find_ids([]), do: %{}

  defp find_ids(keys) do
    ids = keys |> Enum.map(&id_of/1) |> Enum.uniq()
    threads = by_id(Thread, ids)
    sessions = by_id(Session, ids)

    threads =
      sessions
      |> Map.values()
      |> Enum.map(fn {s, _} -> s.thread_id end)
      |> Enum.reject(&(is_nil(&1) or Map.has_key?(threads, &1)))
      |> then(&Map.merge(threads, by_id(Thread, &1)))

    agent_ids =
      Enum.map(threads, fn {_, {thread, _, _}} -> thread.agent_id end) ++
        Enum.map(sessions, fn {_, {s, _}} -> s.agent_id end)

    refs =
      for {%Session{kind: :worker, ticket_ref: ref}, _} <- Map.values(sessions),
          ref,
          uniq: true do
        ref
      end

    found = %{
      threads: threads,
      agents: by_id(Agent, agent_ids),
      workers: workers(refs),
      newest: newest_chats(Map.keys(threads)),
      held: if(threads == %{}, do: %{}, else: Presence.held_counts())
    }

    Map.new(keys, fn {kind, _key} = key ->
      id = id_of(key)

      entity =
        case kind do
          :session ->
            session(sessions[id], found)

          _thread_or_any ->
            thread(threads[id], found) ||
              if(kind == :uuid or match?({%Session{kind: :helper}, _}, sessions[id]),
                do: session(sessions[id], found)
              )
        end

      {key, entity}
    end)
  end

  defp by_id(_schema, []), do: %{}

  defp by_id(Thread, ids) do
    query =
      from t in Thread,
        left_join: p in Project,
        on: p.id == t.project_id,
        left_join: d in ProfileDomain,
        on: d.harness == t.harness and d.profile == t.profile,
        where: t.id in ^ids,
        select: {t, coalesce(p.domain, own_domain(t, d)), p.space_id}

    Map.new(Repo.all(query), fn {t, domain, space} ->
      {t.id, {t, domain || :work, space}}
    end)
  end

  defp by_id(Session, ids) do
    query =
      from s in Session,
        left_join: p in Project,
        on: p.id == s.project_id,
        where: s.id in ^ids,
        select: {s, {coalesce(p.domain, s.domain), p.space_id}}

    Map.new(Repo.all(query), fn {s, scope} -> {s.id, {s, scope}} end)
  end

  defp by_id(schema, ids) do
    ids = ids |> Enum.reject(&is_nil/1) |> Enum.uniq()

    if ids == [],
      do: %{},
      else: Map.new(Repo.all(from r in schema, where: r.id in ^ids), &{&1.id, &1})
  end

  defp workers([]), do: %{}

  defp workers(refs),
    do: Map.new(Repo.all(from w in Worker, where: w.ticket_ref in ^refs), &{&1.ticket_ref, &1})

  # The newest chat session of each thread, any status.
  defp newest_chats([]), do: %{}

  defp newest_chats(thread_ids) do
    newest =
      from(s in Session, where: s.thread_id in ^thread_ids and s.kind == :chat)
      |> Repo.newest([:thread_id])

    Repo.all(from s in Session, where: s.id in subquery(newest))
    |> Map.new(&{&1.thread_id, &1})
  end

  defp find_slug({:project, slug}) do
    case Repo.get_by(Project, slug: slug) do
      nil -> nil
      p -> project(p)
    end
  end

  defp find_slug({:agent, slug}) do
    case agent_by_slug(slug) do
      nil -> nil
      a -> agent(a)
    end
  end

  defp find_slug({:chat, key}), do: agent_chat(key) || worker(key)
  defp find_slug(_key), do: nil

  defp project(p),
    do: %{
      scope: {p.domain, p.space_id},
      project_id: p.id,
      kind: :project,
      name: p.name,
      href: ~p"/projects/#{p.slug}"
    }

  defp agent(a),
    do: %{
      kind: :agent,
      name: a.name,
      href: ~p"/agents/#{a.slug}",
      mark: Icon.mark_for(a),
      project_id: a.project_id,
      scope: scope(a.project_id, a.domain, a.space_id)
    }

  defp thread(nil, _found), do: nil

  defp thread({thread, domain, space}, found) do
    agent = found.agents[thread.agent_id]

    %{
      kind: :thread,
      name: cut(Threads.label(thread, agent && agent.name)),
      scope: scope(thread.project_id, domain, space),
      project_id: thread.project_id,
      href: ~p"/chat/#{thread.id}",
      id: thread.id,
      mark: mark(agent),
      harness: thread.harness,
      presence: Presence.of(found.newest[thread.id], Map.get(found.held, {:thread, thread.id}, 0))
    }
  end

  defp agent_by_slug(slug) do
    # Agents.get/1 also finds the Operator under its old slug, which old replies link.
    slug = if agent = slug == "diagnose" && Ontic.Agents.get(slug), do: agent.slug, else: slug

    if agent = Repo.one(from a in agent_query(), where: a.slug == ^slug) do
      %{agent | kind: :chat}
    end
  end

  defp agent_chat(slug) do
    case agent_by_slug(slug) do
      nil ->
        nil

      agent ->
        session =
          newest(
            from s in Session,
              where: s.agent_id == ^agent.id and is_nil(s.thread_id) and s.kind == :chat
          )

        %{
          kind: :thread,
          name: cut(agent.name),
          href: ~p"/chat/#{agent.slug}",
          id: agent.slug,
          mark: Icon.mark_for(agent),
          project_id: agent.project_id,
          presence: Presence.of(session, Presence.waiting({:chat, agent.id}))
        }
        |> Map.put(:scope, scope(agent.project_id, agent.domain, agent.space_id))
    end
  end

  defp worker(ref) do
    case Repo.one(
           from w in Worker,
             left_join: p in Project,
             on: p.id == w.project_id,
             where: w.ticket_ref == ^ref,
             select: {w, p.domain, p.space_id}
         ) do
      nil ->
        nil

      {worker, project_domain, space} ->
        session = newest(from s in Session, where: s.kind == :worker and s.ticket_ref == ^ref)

        %{
          kind: :thread,
          scope:
            scope(
              worker.project_id,
              project_domain || worker.domain || (session && session.domain),
              space
            ),
          project_id: worker.project_id,
          name: cut(worker.title || ref),
          href: ~p"/chat/#{ref}",
          id: ref,
          mark: Icon.mark_for(worker),
          presence: Presence.of_worker(session, worker, Presence.waiting({:worker, ref}))
        }
    end
  end

  defp session(nil, _found), do: nil

  defp session({%Session{} = s, {domain, space}}, found) do
    agent = found.agents[s.agent_id]
    thread = s.thread_id && found.threads[s.thread_id]
    worker = s.kind == :worker && found.workers[s.ticket_ref]

    title =
      cond do
        s.kind == :helper -> s.title || Helpers.label(s)
        thread -> Threads.label(elem(thread, 0), agent && agent.name)
        worker -> worker.title || s.ticket_ref
        s.kind == :worker and is_binary(s.ticket_ref) -> s.ticket_ref
        agent -> agent.name
        true -> "Session"
      end

    %{
      kind: :session,
      name: cut(title),
      href: if(s.kind == :helper, do: ~p"/chat/#{s.id}", else: ~p"/sessions/#{s.id}"),
      scope: scope(s.project_id, domain, space),
      project_id: s.project_id,
      id: s.id,
      mark: if(worker, do: Icon.mark_for(worker), else: mark(agent)),
      harness: s.harness,
      presence: if(s.status != :ended, do: Presence.of(s)),
      ended_at: if(s.status == :ended, do: s.ended_at)
    }
  end

  defp newest(query),
    do: Repo.one(from s in query, order_by: [desc: s.inserted_at], limit: 1)

  defp mark(nil), do: :unknown
  defp mark(agent), do: Icon.mark_for(agent)

  # A chip's title stays one token wide, so a long thread title never runs
  # across the line.
  defp cut(title) do
    if String.length(title) > @title,
      do: String.slice(title, 0, @title - 1) <> "…",
      else: title
  end
end
