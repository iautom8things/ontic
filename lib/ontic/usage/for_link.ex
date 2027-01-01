defmodule Ontic.Usage.ForLink do
  @moduledoc """
  The use of this machine as a linked one may know it (ontic.usage.linked), for
  `Ontic.Usage.Linked` there: its entries, the sessions they belong to and the pull requests of
  those, a page at a time. Only what this machine counted itself, never what it has from others.

  A link for one domain gets a session only when its project and its login are both of that
  domain. A link for both gets all, and a session that is not of one domain alone says none.
  No title, no path and no text of a conversation is in it.
  """
  import Ecto.Query
  import Ontic.Repo.Dialect, only: [one_of: 2]

  alias Ontic.{Domains, Instances, Repo}
  alias Ontic.Projects.Project
  alias Ontic.Sessions.{Session, Turn}
  alias Ontic.Usage.{Entry, WorkLinks}
  alias Ontic.Workers.Worker
  alias OnticWeb.Peer.Scope

  @most 500
  @entry ~w(id bucket_at harness source_session_id profile domain account_key model tier band
            assumed filled turns input output cache_read cache_write cache_write_5m
            cache_write_1h thinking reported_usd updated_at)a

  @typedoc "Where a page ends, and the next one goes on."
  @type mark :: %{at: DateTime.t() | nil, link: Ecto.UUID.t() | nil}

  @doc """
  The page after `mark` for a link with `domains`. `more` says that another one follows, and the
  `mark` in the answer goes on from there, also past rows that the link may not know.
  """
  @spec page(mark(), [Domains.domain()]) :: map()
  def page(mark, domains) do
    entries = entries(mark)
    all_links = links(mark)
    ends = workers_on(for l <- all_links, l.session_id == nil, do: l)

    known =
      known(
        Enum.map(entries ++ all_links, & &1.session_id) ++ List.flatten(Map.values(ends)),
        domains
      )

    links =
      for l <- all_links, id = told(l, known, ends) do
        l
        |> Map.take([:id, :repo_slug, :pr_number, :event, :title, :at])
        |> Map.put(:session_id, id)
      end

    told = for e <- entries, told?(e, known, domains), do: Map.take(e, [:session_id | @entry])
    used = MapSet.new(told ++ links, & &1.session_id)

    Map.merge(who(domains), %{
      entries: told,
      links: links,
      sessions: sessions(for {id, one} <- known, id in used, do: one),
      mark: next(mark, entries, all_links),
      more: length(entries) >= @most or length(all_links) == @most
    })
  end

  @doc """
  Whether a machine that read to `mark` has all that was used here, with every turn that ended
  counted.
  """
  @spec read?(mark()) :: boolean()
  def read?(%{at: at, link: link}) do
    last =
      Repo.one(
        from e in Entry,
          where: is_nil(e.machine),
          order_by: [desc: e.updated_at],
          limit: 1,
          select: e.updated_at
      )

    uncounted = from t in Turn, where: is_nil(t.usage_counted) and not is_nil(t.ended_at)
    links = Repo.all(from l in WorkLinks, select: l.id)

    (last == nil or (at != nil and DateTime.compare(at, last) != :lt)) and
      (links == [] or (link != nil and link >= Enum.max(links))) and not Repo.exists?(uncounted)
  end

  @doc "Which install this is, and the domains that the link has here."
  @spec who([Domains.domain()]) :: map()
  def who(domains), do: %{machine: Instances.local!().id, domains: domains}

  defp next(mark, entries, links) do
    mark = if last = List.last(entries), do: %{mark | at: last.updated_at}, else: mark
    if last = List.last(links), do: %{mark | link: last.id}, else: mark
  end

  # The use of a session that was deleted says too little for a link with one domain.
  defp told?(%{session_id: nil}, _known, domains), do: match?([_, _], domains)
  defp told?(entry, known, _domains), do: is_map_key(known, entry.session_id)

  # The end of a pull request names no session, so it goes with the first one that worked on it.
  defp told(%{session_id: nil} = link, known, ends),
    do: Enum.find(ends[{link.repo_slug, link.pr_number}] || [], &is_map_key(known, &1))

  defp told(link, known, _ends), do: if(is_map_key(known, link.session_id), do: link.session_id)

  # A page ends with all rows of its last moment, so the next one can go on after it.
  defp entries(%{at: at}) do
    own = from e in Entry, where: is_nil(e.machine)
    new = if at, do: where(own, [e], e.updated_at > ^at), else: own
    page = Repo.all(from e in new, order_by: e.updated_at, limit: @most)

    if length(page) == @most do
      last = List.last(page).updated_at
      page = Enum.reject(page, &(&1.updated_at == last))
      page ++ Repo.all(from e in own, where: e.updated_at == ^last)
    else
      page
    end
  end

  # The log has no time of saving but the one in its ids. It is short, so it is sorted here.
  defp links(%{link: id}) do
    new = if id, do: from(l in WorkLinks, where: l.id > ^id), else: WorkLinks
    new |> Repo.all() |> Enum.sort_by(& &1.id) |> Enum.take(@most)
  end

  defp workers_on([]), do: %{}

  defp workers_on(ends) do
    numbers = ends |> Enum.map(& &1.pr_number) |> Enum.uniq()

    Repo.all(
      from l in WorkLinks,
        where: not is_nil(l.session_id) and l.pr_number in ^numbers,
        order_by: l.at,
        select: {{l.repo_slug, l.pr_number}, l.session_id}
    )
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  defp sessions(known) do
    refs = for %{session: %{ticket_ref: "" <> _ = ref}} <- known, uniq: true, do: ref

    workers =
      Map.new(
        Repo.all(from w in Worker, where: one_of(w.ticket_ref, ^refs)),
        &{&1.ticket_ref, &1}
      )

    ids =
      for %{session: s} <- known, id = project_id(s, workers), uniq: true, do: id

    projects = Map.new(Repo.all(from p in Project, where: one_of(p.id, ^ids)), &{&1.id, &1})

    for %{session: session, domain: domain} <- known do
      project = projects[project_id(session, workers)]

      %{
        id: session.id,
        domain: domain,
        kind: session.kind,
        parent_session_id: session.parent_session_id,
        ticket_ref: ticket(session.ticket_ref, workers[session.ticket_ref]),
        project_slug: project && project.slug,
        project_name: project && project.name,
        repo_key: project && project.repo_key
      }
    end
  end

  defp project_id(session, workers),
    do: session.project_id || with(%{project_id: id} <- workers[session.ticket_ref], do: id)

  # A worker that started on a prompt has a made-up ref.
  defp ticket(_ref, %{mode: :prompt}), do: nil
  defp ticket(ref, _worker), do: ref

  # The sessions of `ids` that the link may know, each with the one domain it is of, or nil.
  defp known(ids, domains) do
    ids = ids |> Enum.reject(&is_nil/1) |> Enum.uniq()
    sessions = Repo.all(from s in Session, where: one_of(s.id, ^ids))
    theirs = Scope.session_domains(sessions)

    logins = for s <- sessions, uniq: true, do: {s.harness, s.profile}
    logins = Map.new(logins, &{&1, Domains.domain_of(&1)})

    for s <- sessions,
        domain <- [
          if([theirs[s.id], logins[{s.harness, s.profile}]] == [s.domain, s.domain], do: s.domain)
        ],
        match?([_, _], domains) or (domain != nil and domain in domains),
        into: %{},
        do: {s.id, %{session: s, domain: domain}}
  end
end
