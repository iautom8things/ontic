defmodule OnticWeb.ThreadLive.RemoteNames do
  @moduledoc """
  The projects, agents, threads and sessions that a message or a source of a linked thread names
  (ontic.web.threads.req.entity_links), both ends of it.

  The machine that runs the thread looks them up as its own page does (`OnticWeb.Entities`) and
  sends what each is called and how it stands. A link that serves one domain gets no name of the
  other, and such an id or slug reads there as one that nobody knows. The machine the owner looks
  from opens each on that machine's page here.

  The pull requests and the decision cards that a message names go the same way
  (ontic.web.threads.req.linked_refs), with the state they have as the message goes out. So do the
  commits and the builds, and the looking machine builds the address of each itself. The Jira
  issues, Slack messages and Sentry errors go along too (ontic.web.threads.req.outside_links). The
  looking machine checks their addresses, and adds what it knows itself of the others.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.Agents.Presence
  alias Ontic.{Attention, Holds, Repo}
  alias Ontic.Fleet.Remote, as: Fleet
  alias Ontic.Holds.Hold
  alias Ontic.Projects.Shared
  alias Ontic.Search.PullRequests
  alias Ontic.Sessions.Session
  alias OnticWeb.Peer.Scope
  alias OnticWeb.{BuildLinks, CardLinks, CommitLinks, DomainFocus, Entities, Markdown}
  alias OnticWeb.{OutsideLinks, PullLinks}

  @kinds ~w(project agent chat session uuid)a
  @refs ~w(pull card commit build outside)a
  @shown ~w(project agent thread session)a
  @harnesses ~w(claude codex antigravity grok)a
  @domains ~w(work personal)a
  @services ~w(jira slack sentry)a

  ## The machine that runs the thread

  @doc """
  `entries` as JSON with the `"names"` in each message of the agent, as far as `focus` reaches,
  what the asking key serves. `known` keeps what was looked up, so a message that grows word by
  word asks for each name once. What a ref names is read again when the message is done, since
  its state changes. `known.repo` is the repo that the number of a pull request alone means.
  """
  @spec put([map()], DomainFocus.focus() | :none, map()) :: {[map()], map()}
  def put(entries, focus, known) do
    texts = for %{"type" => "agent", "text" => "" <> text} <- entries, do: text

    if texts == [] or focus == :none do
      {Enum.map(entries, &named(&1, [])), known}
    else
      links = known[:names] || Entities.in_repo(Entities.load(), known[:repo])
      links = Entities.resolve(links, Enum.flat_map(texts, &named_keys/1))
      refs = refs(entries, links, focus, known)

      entries =
        for entry <- entries do
          said = for key <- ref_keys(entry, links), ref = refs[key], do: ref
          named(entry, json(links, keys(entry["text"], links), focus) ++ said)
        end

      {entries, Map.merge(known, %{names: links, refs: refs})}
    end
  end

  defp named(%{"type" => "agent"} = entry, names), do: Map.put(entry, "names", names)
  defp named(entry, _names), do: entry

  defp keys(nil, _links), do: []

  defp keys(text, %{vocab: vocab}) do
    slugs = for slug <- Markdown.slugs(text, vocab), do: {vocab[slug], slug}
    Enum.uniq(named_keys(text) ++ slugs)
  end

  defp named_keys(text),
    do: for({kind, _} = key when kind in @kinds <- Markdown.entity_keys(text), do: key)

  # A card that the text also gives to another machine is left out whole: the page that reads it
  # may not know that machine.
  defp ref_keys(%{"type" => "agent", "text" => "" <> text}, %{vocab: vocab}) do
    keys = for {kind, _} = key when kind in @refs <- Markdown.entity_keys(text), do: key
    keys -- for ref <- CardLinks.away(text, vocab), do: {:card, ref}
  end

  defp ref_keys(_entry, _links), do: []

  # What each ref names, as JSON, or nil for one that nobody knows or that the link may not see.
  defp refs(entries, links, focus, known) do
    said = known[:refs] || %{}

    keys =
      for entry <- entries,
          key <- ref_keys(entry, links),
          entry["done"] or not is_map_key(said, key),
          uniq: true,
          do: key

    if keys == [],
      do: said,
      else: Map.merge(said, look_up(keys, Entities.resolve(%{links | known: %{}}, keys), focus))
  end

  defp look_up(keys, links, focus) do
    found = for {_, %{}} = known <- links.known, do: known, into: %{}
    all = for {key, _ref} <- found, do: key

    seen =
      for {kind, key} = ref <- all, Entities.lookup(links, kind, key, focus) != :hidden, do: ref

    opened = opened(all -- seen, found, focus)
    threads = threads(seen ++ opened)

    Map.new(keys, fn key ->
      ref = if key in seen or key in opened, do: ref_json(key, found[key], threads)
      # A thing of an opened project shows under every focus there, as its thread does.
      {key,
       if(ref && key in seen, do: Map.put(ref, "domain", domain(found[key].scope)), else: ref)}
    end)
  end

  # Those of a project that the owner opened to a link for the other domain.
  defp opened([], _found, _focus), do: []

  defp opened(keys, found, only) do
    shared = Shared.with_link(only)
    repos = for {_id, %{repo_key: "" <> repo}} <- shared.projects, do: String.downcase(repo)

    pulls =
      for {kind, _} = key when kind in [:pull, :commit] <- keys,
          String.downcase(found[key].repo) in repos,
          do: key

    refs = for {:card, ref} <- keys, do: ref

    rows =
      if refs == [] or shared.projects == %{},
        do: [],
        else: Attention.rows_of(Repo.all(from h in Hold, where: h.ref in ^refs))

    pulls ++ for row <- Scope.opened_rows(rows, shared), do: {:card, row.data.hold.ref}
  end

  # The thread that asked each card, where it opens.
  defp threads(keys) do
    case for({:card, ref} <- keys, do: ref) do
      [] ->
        %{}

      refs ->
        query =
          from h in Hold, join: s in Session, on: s.id == h.session_id, where: h.ref in ^refs

        for {ref, session} <- Repo.all(from [h, s] in query, select: {h.ref, s}),
            slug = Holds.thread_slug(session),
            into: %{},
            do: {ref, slug}
    end
  end

  defp ref_json(_key, nil, _threads), do: nil

  defp ref_json({:pull, key}, pull, _threads) do
    pull
    |> Map.take(~w(name title number state repo)a)
    |> Map.new(fn {field, value} -> {to_string(field), value} end)
    |> Map.merge(%{
      "kind" => :pull,
      "key" => key,
      "since" => pull.since && pull.since.at,
      "lasts" => pull.since && pull.since.lasts?
    })
  end

  defp ref_json({:commit, key}, commit, _threads) do
    %{
      "kind" => :commit,
      "key" => key,
      "name" => commit.name,
      "sha" => commit.sha,
      "repo" => commit.repo
    }
  end

  defp ref_json({:build, version}, _build, _threads), do: %{"kind" => :build, "key" => version}

  defp ref_json({:outside, key}, thing, _threads) do
    thing
    |> Map.take(~w(service name who at count href)a)
    |> Map.new(fn {field, value} -> {to_string(field), value} end)
    |> Map.merge(%{"kind" => :outside, "key" => key})
  end

  defp ref_json({:card, ref}, card, threads) do
    if slug = threads[ref],
      do: %{
        "kind" => :card,
        "key" => ref,
        "name" => card.name,
        "title" => card.title,
        "state" => card.state,
        "thread" => slug
      }
  end

  @doc "Those of the `names` in a message that go along with a thread of an opened project."
  @spec opened_names([map()]) :: [map()]
  def opened_names(names), do: for(%{"kind" => kind} = name when kind in @refs <- names, do: name)

  @doc "What `keys` name, as JSON, as far as `focus` reaches."
  @spec of([Entities.key()], DomainFocus.focus() | :none) :: [map()]
  def of(keys, focus) when keys == [] or focus == :none, do: []
  def of(keys, focus), do: Entities.none() |> Entities.resolve(keys) |> json(keys, focus)

  defp json(links, keys, focus) do
    for {kind, key} when kind in @kinds <- keys,
        %{} = entity <- [Entities.lookup(links, kind, key, focus)] do
      Map.reject(
        %{
          "kind" => kind,
          "key" => key,
          "as" => entity.kind,
          "name" => entity.name,
          "path" => entity.href,
          "id" => entity[:id],
          "domain" => domain(entity[:scope]),
          "mark" => mark_json(entity[:mark]),
          "harness" => entity[:harness],
          "presence" => entity[:presence],
          "ended_at" => entity[:ended_at]
        },
        fn {_field, value} -> value == nil end
      )
    end
  end

  defp domain({domain, _space}), do: domain
  defp domain(domain), do: domain

  defp mark_json(%{shape: shape, hue: hue}), do: %{"shape" => shape, "hue" => hue}
  defp mark_json(:harness), do: "harness"
  defp mark_json(_tile), do: nil

  ## The machine the owner looks from

  @doc """
  The names `instance` sent with each of `rows`, in their order, as `Entities.linked/2` takes
  them: nil from an Ontic that sends none yet.
  """
  @spec read([map()], String.t()) :: [map() | nil]
  def read(rows, instance) do
    for row <- rows do
      with names when is_list(names) <- row["names"] do
        known = for name <- names, entity = entity(name, instance), into: %{}, do: entity
        known = Map.merge(outside_here(row, known), known)
        vocab = for {{kind, slug}, _} <- known, kind in [:project, :agent], do: {slug, kind}
        %{named: true, vocab: Map.new(vocab), known: known}
      else
        _older -> nil
      end
    end
  end

  # The login of another service can be on the looking machine alone, and then only that one has
  # the events. It is asked once a message is done.
  defp outside_here(%{"done" => true, "text" => "" <> text}, known) do
    keys =
      for {:outside, key} = ref <- Markdown.entity_keys(text), ref not in Map.keys(known), do: key

    for {key, %{} = thing} <- OutsideLinks.find(keys), into: %{}, do: {{:outside, key}, thing}
  end

  defp outside_here(_row, _known), do: %{}

  @doc "The names of several messages as one, or nil when no message came with any."
  @spec merge([map() | nil]) :: map() | nil
  def merge(names) do
    names
    |> Enum.reject(&is_nil/1)
    |> Enum.reduce(nil, fn
      one, nil ->
        one

      one, all ->
        %{all | vocab: Map.merge(all.vocab, one.vocab), known: Map.merge(all.known, one.known)}
    end)
  end

  defp entity(%{"kind" => "pull"} = json, instance) do
    with %{"key" => "" <> key, "name" => "" <> name, "repo" => "" <> repo} <- json,
         %{"number" => n, "state" => state} when is_integer(n) <- json,
         true <- state == nil or is_binary(state),
         "" <> github <- PullLinks.github("#{repo}##{n}"),
         ^n <- number(github) do
      {{:pull, key},
       %{
         kind: :pull,
         name: PullLinks.cut(name),
         title: if(is_binary(json["title"]), do: json["title"]),
         number: n,
         state: state,
         since: since(state, time(json["since"]), json["lasts"] == true),
         href: watched(instance, repo, n) || github,
         scope: atom(json["domain"], @domains)
       }}
    else
      _unreadable -> nil
    end
  end

  defp entity(%{"kind" => "card"} = json, instance) do
    with %{"key" => "" <> ref, "name" => "" <> name, "thread" => "" <> slug} <- json,
         [^ref] <- CardLinks.keys(ref),
         {:chat, slug} <- Markdown.internal("/chat/" <> slug),
         "" <> state <- json["state"] do
      {{:card, ref},
       %{
         kind: :card,
         name: PullLinks.cut(name),
         title: if(is_binary(json["title"]), do: json["title"], else: name),
         state: PullLinks.cut(state),
         href: Fleet.thread_path(instance, slug) <> "?" <> URI.encode_query(item: ref),
         scope: atom(json["domain"], @domains)
       }}
    else
      _unreadable -> nil
    end
  end

  defp entity(%{"kind" => "commit"} = json, _instance) do
    with %{"key" => "" <> key, "name" => "" <> name} <- json,
         %{"repo" => "" <> repo, "sha" => "" <> sha} <- json,
         true <- String.starts_with?(sha, key),
         "" <> href <- CommitLinks.github(repo, sha) do
      {{:commit, key},
       %{
         kind: :commit,
         name: name,
         sha: sha,
         repo: repo,
         href: href,
         scope: atom(json["domain"], @domains)
       }}
    else
      _unreadable -> nil
    end
  end

  # Builds are the same everywhere, and this machine's update page has to know this one.
  defp entity(%{"kind" => "build", "key" => "" <> version}, _instance) do
    if build = BuildLinks.find([version])[version], do: {{:build, version}, build}
  end

  defp entity(%{"kind" => "outside"} = json, _instance) do
    with %{"key" => "" <> key, "name" => "" <> name, "href" => "" <> href} <- json,
         [^key] <- OutsideLinks.keys(key),
         service when service != nil <- atom(json["service"], @services),
         "" <> href <- OutsideLinks.address(service, href) do
      {{:outside, key},
       %{
         kind: :outside,
         service: service,
         name: PullLinks.cut(name),
         who: if(is_binary(json["who"]), do: PullLinks.cut(json["who"])),
         at: time(json["at"]),
         count: if(is_integer(json["count"]), do: json["count"]),
         href: href,
         scope: atom(json["domain"], @domains)
       }}
    else
      _unreadable -> nil
    end
  end

  defp entity(%{"key" => "" <> key, "name" => "" <> name, "path" => "" <> path} = json, instance) do
    kind = atom(json["kind"], @kinds)
    as = atom(json["as"], @shown)
    href = href(Markdown.internal(path), instance)

    if kind && as && href do
      {{kind, key},
       %{
         kind: as,
         name: name,
         href: href,
         id: if(is_binary(json["id"]), do: json["id"]),
         scope: atom(json["domain"], @domains),
         mark: Fleet.mark_of(json["mark"]) || :unknown,
         harness: atom(json["harness"], @harnesses),
         presence: atom(json["presence"], Presence.values()),
         ended_at: time(json["ended_at"])
       }}
    end
  end

  defp entity(_unreadable, _instance), do: nil

  defp number(github) do
    case PullLinks.key(github) do
      nil -> nil
      key -> key |> String.split("#") |> List.last() |> String.to_integer()
    end
  end

  # The PRs page here has it as long as that machine's last snapshot lists it.
  defp watched(instance, repo, number) do
    peer = Ontic.Fleet.Store.get(instance)
    key = {String.downcase(repo), number}

    Enum.find_value(if(peer, do: Fleet.pr_watches([peer]), else: []), fn group ->
      if {String.downcase(group.repo_slug), group.pr_number} == key,
        do: PullRequests.path(group.status, "#{repo} ##{number}", hd(group.watches).id)
    end)
  end

  defp href({:project, slug}, instance), do: Fleet.project_path(instance, slug)
  defp href({:agent, slug}, instance), do: Fleet.agent_path(instance, slug)
  defp href({:chat, slug}, instance), do: Fleet.thread_path(instance, slug)
  defp href({:session, id}, instance), do: Fleet.session_path(instance, id)
  defp href(_none, _instance), do: nil

  defp atom(word, known), do: Enum.find(known, &(Atom.to_string(&1) == word))

  # An older Ontic names no time.
  defp since(state, at, _lasts?) when state == nil or at == nil, do: nil
  defp since(state, at, lasts?), do: %{word: String.capitalize(state), at: at, lasts?: lasts?}

  defp time("" <> text) do
    case DateTime.from_iso8601(text) do
      {:ok, at, _offset} -> at
      _unreadable -> nil
    end
  end

  defp time(_none), do: nil
end
