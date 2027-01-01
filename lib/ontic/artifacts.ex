defmodule Ontic.Artifacts do
  @moduledoc """
  Everything agents made that the owner can open again (ontic.artifacts): the
  rows of the Artifacts pane (`OnticWeb.ArtifactsDrawer`) and what each one
  previews as.

  A row comes from an `artifact` node of the ontology, which `Ontic.Turns`
  links at a turn's end with its provider, place, version and turn in its
  props, or from a part an older session showed with `thread.show_part`
  before parts were linked (`past_parts/2`), read from the harness's own
  storage. A node linked before artifacts kept their facts reads them from
  its path or URL (`facts/1`), and its turn from the publishing session.
  Old draft nodes stay out of the pane.

  A scope names whose artifacts: `{:thread, key}` with the thread's key
  (`{:chat, agent_id}`, `{:thread, id}`, `{:worker, ref}` or
  `{:session, id}`), `{:agent, agent}` for every session the agent ran, or
  `{:project, project}`.

  `library/1` reads every session's artifacts a page at a time, for the
  /artifacts page. Its filters and its order run in the database.

  Every list and count shows an artifact once, at its newest version, and no page an
  agent wrote only for itself (`Ontic.Artifacts.Versions`). A row with more than one
  version holds a row for each as `:versions`, itself among them, the newest first. The
  nodes stay as they were stored, and `get/2` still opens each one.
  """

  import Ecto.Query
  import Ontic.Repo.Dialect, only: [json_text: 2, matches: 2]

  alias Ontic.{Activity, Attachments, Harness, Repo, Spaces}
  alias Ontic.Agents
  alias Ontic.Agents.{Agent, Icon, Version}
  alias Ontic.Artifacts.{Cache, Capture, Exoterm, KeptInputs, Versions}
  alias Ontic.Domains.ProfileDomain
  alias Ontic.Fleet.Copies.Unpacked
  alias Ontic.Ontology.{Fact, Node}
  alias Ontic.Artifacts.Membership
  alias Ontic.Projects
  alias Ontic.Projects.Project
  alias Ontic.Sessions.{Session, Turn}
  alias Ontic.Threads.Thread
  alias Ontic.Workers.Worker

  @limit 2_000
  @library_page 48
  # More words than this narrow a search no further.
  @search_words 12
  @max_bytes 2 * 1024 * 1024
  @image_formats %{
    ".png" => "png",
    ".jpg" => "jpg",
    ".jpeg" => "jpg",
    ".gif" => "gif",
    ".webp" => "webp"
  }
  @image_exts Map.keys(@image_formats)
  @image_mimes %{
    "png" => "image/png",
    "jpg" => "image/jpeg",
    "gif" => "image/gif",
    "webp" => "image/webp"
  }
  @jpeg_sof [0xC0, 0xC1, 0xC2, 0xC3, 0xC5, 0xC6, 0xC7, 0xC9, 0xCA, 0xCB, 0xCD, 0xCE, 0xCF]
  # Older sessions read for parts, the newest first, and what each may take.
  @past_sessions 16
  @past_timeout to_timeout(second: 4)

  @keys ~w(provider content_type path url external_id title version summary
           thread_id session_id turn_seq call_id part_ref source last_published_at updated
           created_session_id created_turn_seq linked kept_from)a

  @filters [
    {"all", "All", nil},
    {"exoterm", "Exoterm", ["exoterm"]},
    {"claude", "Claude", ["claude_artifact"]},
    {"codex", "Codex sites", ["codex_site"]},
    {"widgets", "Widgets", ["widget", "chart"]},
    {"files", "Files", ["file", "field_note"]}
  ]

  # The library's kinds: the providers and the content types of each, nil for any.
  @kinds [
    {"page", "Pages", ~w(exoterm claude_artifact file), ~w(html markdown)},
    {"widget", "Widgets", ["widget"], nil},
    {"chart", "Charts", ["chart"], nil},
    {"image", "Images", nil, ["image"]},
    {"note", "Notes", ["field_note"], nil},
    {"site", "Sites", ["codex_site"], nil}
  ]

  @sources [
    {"exoterm", "Exoterm", ["exoterm"]},
    {"claude", "Claude", ["claude_artifact"]},
    {"codex", "Codex", ["codex_site"]},
    {"widgets", "Widgets", ["widget", "chart"]},
    {"disk", "On disk", ["file", "field_note"]}
  ]

  @type scope ::
          {:thread, {:chat | :thread | :worker | :session, String.t()}}
          | {:agent, Agent.t()}
          | {:project, Project.t()}

  @typedoc """
  The domains and spaces the library shows. A space also shows its domain's rows of no project.
  `{:opened, domain, project_ids}` shows `domain` to a linked machine with these projects of the
  other one. It is wider than what that machine may see, so it goes with `:keep`.
  """
  @type focus ::
          :all
          | {:domain, :work | :personal}
          | {:space, String.t()}
          | {:opened, :work | :personal, [String.t()]}

  @type cursor :: {String.t(), String.t(), :work | :personal}

  @type row :: %{
          required(:key) => String.t(),
          required(:name) => String.t(),
          required(:provider) => String.t(),
          required(:content_type) => String.t(),
          required(:at) => DateTime.t(),
          optional(atom()) => term()
        }

  @doc "The props an artifact's facts sit under, as a node stores them."
  @spec keys() :: [String.t()]
  def keys, do: Enum.map(@keys, &Atom.to_string/1)

  @doc "The provider filters: `{value, label}`, All first."
  @spec filters() :: [{String.t(), String.t()}]
  def filters, do: for({value, label, _providers} <- @filters, do: {value, label})

  @doc "The library's kinds: `{value, label}`."
  @spec kinds() :: [{String.t(), String.t()}]
  def kinds, do: for({value, label, _providers, _types} <- @kinds, do: {value, label})

  @doc "The library's sources: `{value, label}`."
  @spec sources() :: [{String.t(), String.t()}]
  def sources, do: for({value, label, _providers} <- @sources, do: {value, label})

  @doc "A row's kind in the library, or \"file\" or \"link\" for one of none."
  @spec kind(row()) :: String.t()
  def kind(row) do
    Enum.find_value(@kinds, if(row.provider == "link", do: "link", else: "file"), fn
      {value, _label, providers, types} ->
        (providers == nil or row.provider in providers) and
          (types == nil or row.content_type in types) and value
    end)
  end

  @doc "How a provider reads on its row."
  @spec label(String.t()) :: String.t()
  def label("exoterm"), do: "Exoterm"
  def label("claude_artifact"), do: "Claude"
  def label("codex_site"), do: "Codex site"
  def label("widget"), do: "Widget"
  def label("chart"), do: "Chart"
  def label("field_note"), do: "Field note"
  def label("link"), do: "Link"
  def label(_file), do: "File"

  @doc "An artifact node's facts from its props, the provider told from where it lives when it names none."
  @spec facts(map()) :: map()
  def facts(props) do
    facts = for key <- @keys, value = props[Atom.to_string(key)], into: %{}, do: {key, value}
    {provider, content_type} = told(facts)

    facts
    |> Map.put_new(:provider, provider)
    |> Map.put_new(:content_type, content_type)
    |> with_id()
  end

  @doc """
  The props a new artifact node is stored with: its provider, its content type
  and when it was published, which the library filters and sorts by, are always
  there. A held draft keeps its own.
  """
  @spec stored(map()) :: map()
  def stored(%{"hold" => _} = props), do: props

  def stored(props) do
    facts = facts(props)

    Map.merge(
      %{
        "provider" => facts.provider,
        "content_type" => facts.content_type,
        "last_published_at" => DateTime.to_iso8601(DateTime.utc_now())
      },
      props
    )
  end

  defp told(%{url: url} = facts) when is_binary(url) do
    uri = URI.parse(url)
    host = uri.host || ""

    cond do
      host == "claude.ai" -> {"claude_artifact", "html"}
      host =~ "exoterm" -> {"exoterm", "html"}
      true -> facts |> Map.delete(:url) |> told() |> elsewhere(facts)
    end
  end

  defp told(%{path: path}) when is_binary(path) do
    case String.downcase(Path.extname(path)) do
      ".md" -> {"field_note", "markdown"}
      ext when ext in [".html", ".htm"] -> {"file", "html"}
      ext when ext in @image_exts -> {"file", "image"}
      _other -> {"file", "file"}
    end
  end

  defp told(_facts), do: {"link", "file"}

  defp elsewhere(told, %{path: "/" <> _}), do: told
  defp elsewhere(_told, _facts), do: {"link", "file"}

  defp with_id(%{external_id: _} = facts), do: facts

  defp with_id(%{provider: provider, url: url} = facts)
       when provider in ["exoterm", "claude_artifact"] and is_binary(url) do
    case URI.parse(url).path do
      "/" <> _ = path when path != "/" -> Map.put(facts, :external_id, Path.basename(path))
      _none -> facts
    end
  end

  defp with_id(facts), do: facts

  ## Rows

  @doc """
  The scope's linked artifacts, the newest first, or those that `keep` leaves, as for
  `library/1`.
  """
  @spec list(scope(), ([Node.t()] -> [Node.t()]) | nil) :: [row()]
  def list(scope, keep \\ nil) do
    folded = scope |> scoped() |> folded(keep)

    nodes =
      Repo.all(
        from n in unfolded(scoped(scope), folded),
          order_by: [
            desc: fragment("coalesce(?->>'last_published_at', '')", n.props),
            desc: n.inserted_at
          ],
          limit: @limit
      )

    nodes = if keep, do: keep.(nodes), else: nodes
    nodes |> rows(:all, folded) |> newest()
  end

  # The rows of `nodes`, each with its versions, all read together.
  defp rows(nodes, focus, folded) do
    versions = Map.take(folded.versions, Enum.map(nodes, & &1.id))

    others =
      (versions |> Map.values() |> List.flatten() |> Enum.uniq()) -- Enum.map(nodes, & &1.id)

    others = if others == [], do: [], else: Repo.all(from n in active(), where: n.id in ^others)
    rows = (nodes ++ others) |> rows(focus) |> Map.new(&{&1.key, &1})

    for node <- nodes do
      row = rows["n-" <> node.id]
      # One put away since they were told apart is gone.
      case for id <- versions[node.id] || [], version = rows["n-" <> id], do: version do
        [_, _ | _] = versions -> Map.put(row, :versions, versions)
        _one_or_none -> row
      end
    end
  end

  defp rows(nodes, focus) do
    places = places(for n <- nodes, not is_map_key(n.props, "session_id"), do: n.id)

    nodes
    |> Enum.map(fn node ->
      facts = Map.merge(Map.get(places, node.id, %{}), facts(node.props))

      Map.merge(facts, %{
        key: "n-" <> node.id,
        domain: node.domain,
        project_id: node.project_id,
        name: bare(facts[:title] || node.name),
        at: made_at(node, facts)
      })
    end)
    |> with_threads(focus)
  end

  defp made_at(node, facts), do: time(facts[:last_published_at]) || node.inserted_at

  @doc "The row of `key` among `rows` and their versions, or nil. A version holds them all too."
  @spec find([row()], String.t()) :: row() | nil
  def find(rows, key) do
    Enum.find(rows, &(&1.key == key)) ||
      Enum.find_value(rows, fn row ->
        version = Enum.find(row[:versions] || [], &(&1.key == key))
        version && Map.put(version, :versions, row.versions)
      end)
  end

  @doc """
  The row that takes the place of `row`, read earlier, now that `rows` were read again, or nil
  while nothing newer is there. One read at its newest version goes on to the version made
  since, and an older version somebody chose stays.
  """
  @spec newer(row(), [row()]) :: row() | nil
  def newer(row, rows) do
    with %{} = now <- find(rows, row.key) do
      [first | _] = now[:versions] || [now]
      head? = hd(row[:versions] || [row]).key == row.key
      next = if head?, do: first, else: now
      if {next.key, next.at} != {row.key, row.at}, do: find(rows, next.key)
    end
  end

  @doc "The ids of the artifacts that a session of a project outside the query `projects` made too."
  @spec made_outside(Ecto.Queryable.t()) :: Ecto.Query.t()
  def made_outside(projects) do
    from m in Membership,
      where: not is_nil(m.project_id) and m.project_id not in subquery(projects),
      select: m.artifact_id
  end

  ## One tile for each artifact

  # What the artifacts of `query` fold to. Versions are told among these alone, and only once
  # `keep`, which is `library/1`'s, has left out what the reader may not see, so nothing
  # hidden stands for what shows or joins two artifacts.
  defp folded(query, keep \\ nil) do
    {scratch, items} = scratch(query)

    fold =
      items
      |> conversed()
      |> Versions.candidates()
      |> kept(keep)
      |> Enum.map(&Map.put(&1, :at, time(&1.last_published_at) || &1.born))
      |> Versions.fold()

    %{hidden: Enum.into(scratch, fold.hidden, & &1.id), versions: fold.versions}
  end

  # What `query` holds, the scratch pages first and then the rest.
  defp scratch(query) do
    {scratch, items} = query |> brief() |> Enum.split_with(&scratch?/1)
    linked = linked(scratch)
    {linked, scratch} = Enum.split_with(scratch, &(&1.id in linked))
    {scratch, linked ++ items}
  end

  defp kept(items, nil), do: items
  defp kept([], _keep), do: []

  defp kept(items, keep) do
    nodes =
      for item <- items do
        made = %{
          "session_id" => item.session_id,
          "created_session_id" => item.created_session_id
        }

        %Node{id: item.id, domain: item.domain, project_id: item.project_id, props: made}
      end

    seen = MapSet.new(keep.(nodes), & &1.id)
    Enum.filter(items, &(&1.id in seen))
  end

  # What the artifact `id` folds with: those its own conversation made.
  defp beside(query, id, keep \\ nil) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         [_] = item <- brief(where(query, [node: n], n.id == ^id)),
         [%{conversation: conversation}] when conversation != nil <- conversed(item) do
      made =
        from s in sessions({:thread, conversation}),
          join: m in Membership,
          on: m.session_id == s.id,
          select: m.artifact_id

      folded(where(query, [node: n], n.id == ^id or n.id in subquery(made)), keep)
    else
      _alone -> alone()
    end
  end

  defp alone, do: %{hidden: MapSet.new(), versions: %{}}

  defmacrop prop(props, key),
    do: quote(do: fragment(unquote("(?->>'#{key}')"), unquote(props)))

  # A session has its login's domain, but what it makes in a personal project is personal.
  defmacrop made_in(node, session) do
    quote do
      unquote(node).domain == unquote(session).domain or
        (unquote(node).domain == :personal and
           unquote(session).project_id in subquery(personal_projects()))
    end
  end

  # What tells versions and scratch apart of each node, and nothing else: a page folds the
  # whole library.
  defp brief(query) do
    Repo.all(
      from [node: n] in query,
        where: prop(n.props, "provider") != "link",
        select: %{
          id: n.id,
          name: n.name,
          domain: n.domain,
          project_id: n.project_id,
          born: n.inserted_at,
          provider: prop(n.props, "provider"),
          content_type: prop(n.props, "content_type"),
          path: prop(n.props, "path"),
          title: prop(n.props, "title"),
          version: prop(n.props, "version"),
          linked: prop(n.props, "linked"),
          sha256: fragment("(?->'source'->>'sha256')", n.props),
          session_id: prop(n.props, "session_id"),
          created_session_id: prop(n.props, "created_session_id"),
          last_published_at: prop(n.props, "last_published_at")
        }
    )
  end

  defp unfolded(query, folded) do
    hidden = MapSet.to_list(folded.hidden)
    if hidden == [], do: query, else: where(query, [node: n], n.id not in ^hidden)
  end

  # Only a turn writes for itself. A node an agent or a person linked by hand names none.
  defp scratch?(item),
    do: item.session_id != nil and item.linked == nil and Versions.scratch?(item)

  # The ids of those `items` that ontology.link_artifact related to something.
  defp linked([]), do: MapSet.new()

  defp linked(items) do
    ids = Enum.map(items, & &1.id)

    from(f in Fact,
      where: f.object_node_id in ^ids and f.predicate == "relates_to",
      distinct: true,
      select: f.object_node_id
    )
    |> Repo.all()
    |> MapSet.new()
  end

  # Each item with the conversation that first made it, or nil.
  defp conversed(items) do
    ids = for item <- items, id = maker(item), uniq: true, do: id

    conversations =
      Repo.all(
        from s in Session,
          where: s.id in ^ids,
          select: {s.id, map(s, [:kind, :thread_id, :ticket_ref, :agent_id])}
      )
      |> Map.new(fn {id, session} -> {id, conversation(id, session)} end)

    for item <- items, do: Map.put(item, :conversation, conversations[maker(item)])
  end

  defp maker(item), do: item.created_session_id || item.session_id

  # The thread a session is of, as `sessions/1` tells them.
  defp conversation(_id, %{thread_id: "" <> id}), do: {:thread, id}
  defp conversation(_id, %{kind: :worker, ticket_ref: "" <> ref}), do: {:worker, ref}
  defp conversation(_id, %{kind: :chat, agent_id: id}), do: {:chat, id}
  defp conversation(id, _session), do: {:session, id}

  @doc "A name as it shows. One that is a URL loses its query and fragment, which may hold a share token."
  @spec bare(String.t()) :: String.t()
  def bare("http" <> _ = name) do
    if String.starts_with?(name, ["http://", "https://"]),
      do: name |> String.split(["?", "#"], parts: 2) |> hd(),
      else: name
  end

  def bare(name), do: name

  @doc "How many rows `list/1` has for the scope."
  @spec count(scope()) :: non_neg_integer()
  def count(scope) do
    query = scoped(scope)
    query |> unfolded(folded(query)) |> Repo.aggregate(:count)
  end

  defp newest(rows), do: Enum.sort_by(rows, & &1.at, {:desc, DateTime})

  defp scoped(scope), do: where(active(), ^member(scope))

  defp active do
    from n in Node,
      as: :node,
      where: n.kind_key == "artifact" and is_nil(n.retired_at),
      where: fragment("?->'hold' IS NULL", n.props)
  end

  ## The library

  # nodes_active_artifacts_published_idx holds this same expression.
  defmacrop published(props),
    do: quote(do: fragment("coalesce(?->>'last_published_at', '')", unquote(props)))

  @doc """
  A page of every session's artifacts, the newest first, with `next_cursor` for the
  page after it, or nil at the end. `total` counts what the filters keep. A page read
  from a cursor leaves it nil.

    * `:focus` - whose rows show (`t:focus/0`), all by default
    * `:q` - every word is in the name, URL, path, summary, project, or in the
      name of a thread that made it
    * `:kind`, `:source` - a value of `kinds/0` or `sources/0`
    * `:project`, `:agent` - a slug or id, as the `{:project, _}` and `{:agent, _}` scopes
    * `:id` - the one node of that id, an older version and a scratch page too
    * `:versions` - false reads every node as an artifact of its own, for one asked by its
      `:id` whose versions nobody will see
    * `:keep` - a function that gets nodes and answers those to show, for a rule the
      database cannot ask. A page is filled up from the nodes after those it left out,
      the cursor names a node it kept, and `total` stays nil, so nothing tells of the rest.
    * `:limit`, `:cursor`
  """
  @spec library(keyword()) :: %{
          rows: [row()],
          next_cursor: cursor() | nil,
          total: non_neg_integer() | nil
        }
  def library(opts \\ []) do
    limit = Keyword.get(opts, :limit, @library_page)
    cursor = opts[:cursor]
    keep = opts[:keep]
    focus = Keyword.get(opts, :focus, :all)

    shown = visible(focus)

    # An address or a linked machine may still open an older version by its id.
    folded =
      cond do
        opts[:versions] == false -> alone()
        opts[:id] -> beside(shown, opts[:id], keep)
        true -> folded(shown, keep)
      end

    query =
      if(opts[:id], do: shown, else: unfolded(shown, folded))
      |> searched(opts[:q], focus)
      |> of_kind(opts[:kind])
      |> of_source(opts[:source])
      |> of_project(opts[:project])
      |> of_agent(opts[:agent], focus)
      |> of_id(opts[:id])

    found = read_library(query, cursor, limit + 1, keep || (& &1))
    nodes = Enum.take(found, limit)

    %{
      rows: rows(nodes, focus, folded),
      next_cursor: if(length(found) > limit, do: cursor(List.last(nodes))),
      total: if(cursor == nil and keep == nil, do: Repo.aggregate(query, :count))
    }
  end

  # At least `count` nodes, or all there are.
  defp read_library(query, cursor, count, keep) do
    nodes =
      Repo.all(
        from [node: n] in after_cursor(query, cursor),
          order_by: [desc: published(n.props), asc: n.name_key, asc: n.domain],
          limit: ^max(count, @library_page)
      )

    kept = keep.(nodes)

    if length(nodes) < max(count, @library_page) or length(kept) >= count,
      do: kept,
      else: kept ++ read_library(query, cursor(List.last(nodes)), count - length(kept), keep)
  end

  # No two standing artifacts of a domain share a name_key (nodes_unscoped_name_key).
  defp cursor(node), do: {node.props["last_published_at"] || "", node.name_key, node.domain}

  defp after_cursor(query, nil), do: query

  defp after_cursor(query, {at, name, domain}) do
    from [node: n] in query,
      where: published(n.props) <= ^at,
      where:
        published(n.props) < ^at or n.name_key > ^name or
          (n.name_key == ^name and n.domain > ^domain)
  end

  @doc """
  One artifact by its row's key, whatever the filters, or nil once it is gone. One
  `focus` hides still reads, whole. One it shows names no thread `focus` hides.
  `node_key/1` tells what else names one.
  """
  @spec get(String.t(), focus()) :: row() | nil
  def get(key, focus \\ :all)

  def get("n-" <> id, focus) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         %Node{} = node <- Repo.one(from n in active(), where: n.id == ^uuid) do
      shown? = Repo.exists?(from [node: n] in visible(focus), where: n.id == ^uuid)
      focus = if shown?, do: focus, else: :all
      hd(rows([node], focus, focus |> visible() |> beside(node.id)))
    else
      _none -> nil
    end
  end

  def get(key, focus) do
    if node = node_key(key), do: get(node, focus)
  end

  @doc """
  The row's key of the part `thread.show_part` answered as `p-...`, or nil until its turn has
  ended and once it is gone. A row's own key stays itself.
  """
  @spec node_key(String.t()) :: String.t() | nil
  def node_key("n-" <> _ = key), do: key

  def node_key("p-" <> _ = ref) do
    id =
      Repo.one(
        from n in active(),
          where: json_text(n.props, "part_ref") == ^ref,
          order_by: n.inserted_at,
          limit: 1,
          select: n.id
      )

    id && "n-" <> id
  end

  def node_key(_key), do: nil

  @doc "The projects and agents of `focus` with an artifact it shows, by name: `%{name: _, slug: _}`."
  @spec library_makers(focus()) :: %{projects: [map()], agents: [map()]}
  def library_makers(focus) do
    shown = visible(focus)
    # An older version has the makers of the newest, so only scratch has to go.
    {scratch, _kept} = shown |> where([node: n], prop(n.props, "provider") == "file") |> scratch()
    shown = unfolded(shown, %{hidden: MapSet.new(scratch, & &1.id)})

    made =
      from [node: n] in shown,
        join: m in Membership,
        on: m.artifact_id == n.id,
        left_join: s in Session,
        on: s.id == m.session_id,
        where: is_nil(m.session_id) or made_in(n, s)

    credited = where(made, [..., m, _s], is_nil(m.session_id))

    projects =
      from p in in_focus(from(p in Project, as: :project), focus),
        where:
          p.id in subquery(select(shown, [node: n], n.project_id)) or
            p.id in subquery(select(made, [..., s], s.project_id)) or
            p.id in subquery(select(credited, [..., m, _s], m.project_id)),
        order_by: p.name,
        select: %{name: p.name, slug: p.slug}

    agents =
      from a in Agent,
        where: a.id in subquery(agents_in(focus)),
        where:
          a.id in subquery(select(made, [..., s], s.agent_id)) or
            a.id in subquery(select(credited, [..., m, _s], m.agent_id)),
        order_by: a.name,
        select: %{name: a.name, slug: a.slug}

    %{projects: Repo.all(projects), agents: Repo.all(agents)}
  end

  # A node of one domain that names a project of the other shows under neither.
  defp visible(focus) do
    query = from n in active(), left_join: p in Project, as: :project, on: p.id == n.project_id

    case {focus, domain(focus)} do
      {_all, nil} ->
        query

      {{:opened, _domain, _projects}, domain} ->
        where(
          query,
          [node: n, project: p],
          n.domain == ^domain or is_nil(p.id) or p.domain != ^domain
        )

      {_narrower, domain} ->
        query |> where([node: n], n.domain == ^domain) |> in_focus(focus)
    end
  end

  defp in_focus(query, focus) do
    query =
      case domain(focus) do
        nil -> query
        domain -> where(query, [project: p], is_nil(p.id) or p.domain == ^domain)
      end

    case focus do
      {:space, id} -> where(query, [project: p], is_nil(p.id) or p.space_id == ^id)
      _domain -> query
    end
  end

  # The agents a focus names: by the project they are in or lead now, else by their
  # login, where one with no mark is work. Ontic's own show always. This is stricter than
  # OnticWeb.DomainFocus, which shows an agent of a work login under every focus.
  defp agents_in(:all), do: from(a in Agent, select: a.id)

  defp agents_in({:opened, domain, projects}) do
    leads = from p in Project, where: p.id in ^projects, select: p.lead_agent_id

    from a in Agent,
      where:
        a.id in subquery(agents_in({:domain, domain})) or a.project_id in ^projects or
          a.id in subquery(leads),
      select: a.id
  end

  defp agents_in(focus) do
    query =
      from a in Agent,
        left_join: p in Project,
        as: :project,
        on: p.id == a.project_id or (is_nil(a.project_id) and p.lead_agent_id == a.id),
        left_join: v in Version,
        on: v.agent_id == a.id and v.n == a.version,
        left_join: d in ProfileDomain,
        on: d.harness == v.harness and d.profile == v.profile,
        where:
          not is_nil(p.id) or a.slug in ^OnticWeb.DomainFocus.own_agents() or
            d.domain == ^domain(focus) or (is_nil(d.domain) and ^(domain(focus) == :work)),
        select: a.id

    in_focus(query, focus)
  end

  # The sessions whose thread a focus may name: the session, its project, its thread's
  # project and its agent are all of it now, wherever they were when it ran.
  defp sessions_in(:all), do: from(s in Session, select: s.id)

  defp sessions_in({:opened, domain, projects}) do
    from s in Session,
      where: s.id in subquery(sessions_in({:domain, domain})) or s.project_id in ^projects,
      select: s.id
  end

  defp sessions_in(focus) do
    threads =
      in_focus(
        from(t in Thread,
          left_join: p in Project,
          as: :project,
          on: p.id == t.project_id,
          select: t.id
        ),
        focus
      )

    query =
      from s in Session,
        left_join: p in Project,
        as: :project,
        on: p.id == s.project_id,
        where:
          s.domain == ^domain(focus) or (p.domain == :personal and p.domain == ^domain(focus)),
        where: s.agent_id in subquery(agents_in(focus)),
        where: is_nil(s.thread_id) or s.thread_id in subquery(threads),
        select: s.id

    in_focus(query, focus)
  end

  defp domain(:all), do: nil
  defp domain({:domain, domain}), do: domain
  defp domain({:opened, domain, _projects}), do: domain
  defp domain({:space, id}), do: Spaces.get(id).domain

  defp searched(query, q, focus) do
    (q || "")
    |> String.split()
    |> Enum.uniq()
    |> Enum.take(@search_words)
    |> Enum.reduce(query, fn word, query ->
      like = "%" <> String.replace(word, ["\\", "%", "_"], &("\\" <> &1)) <> "%"

      threads =
        from m in Membership,
          join: n in Node,
          on: n.id == m.artifact_id,
          join: s in Session,
          on: s.id == m.session_id,
          join: a in Agent,
          on: a.id == s.agent_id,
          left_join: t in Thread,
          on: t.id == s.thread_id,
          where: made_in(n, s) and s.id in subquery(sessions_in(focus)),
          where:
            matches(t.title, ^like) or matches(s.ticket_ref, ^like) or matches(a.name, ^like),
          select: m.artifact_id

      from [node: n, project: p] in query,
        where:
          matches(n.name, ^like) or matches(json_text(n.props, "title"), ^like) or
            matches(json_text(n.props, "url"), ^like) or
            matches(json_text(n.props, "path"), ^like) or
            matches(json_text(n.props, "summary"), ^like) or matches(p.name, ^like) or
            n.id in subquery(threads)
    end)
  end

  defp of_kind(query, kind) do
    case List.keyfind(@kinds, kind, 0) do
      {_value, _label, providers, types} -> query |> of_providers(providers) |> of_types(types)
      nil -> query
    end
  end

  defp of_source(query, source) do
    case List.keyfind(@sources, source, 0) do
      {_value, _label, providers} -> of_providers(query, providers)
      nil -> query
    end
  end

  defp of_providers(query, nil), do: query

  defp of_providers(query, providers),
    do: where(query, [node: n], json_text(n.props, "provider") in ^providers)

  defp of_types(query, nil), do: query

  defp of_types(query, types),
    do: where(query, [node: n], json_text(n.props, "content_type") in ^types)

  defp of_project(query, none) when none in [nil, ""], do: query

  defp of_project(query, ref),
    do: made_by(query, :project, Projects.get_by_id_or_slug(ref, as: :owner))

  # An agent the focus hides finds nothing, as one that is not here.
  defp of_agent(query, none, _focus) when none in [nil, ""], do: query

  defp of_agent(query, ref, focus) do
    agent = Agents.get(ref)
    seen? = agent && Repo.exists?(from a in agents_in(focus), where: a.id == ^agent.id)
    made_by(query, :agent, if(seen?, do: agent))
  end

  defp of_id(query, nil), do: query

  defp of_id(query, id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> where(query, [node: n], n.id == ^id)
      :error -> where(query, false)
    end
  end

  defp made_by(query, _kind, nil), do: where(query, false)
  defp made_by(query, kind, maker), do: where(query, ^member({kind, maker}))

  defp member(scope) do
    recorded =
      from s in sessions(scope),
        join: m in Membership,
        on: m.session_id == s.id,
        join: n in Node,
        on: n.id == m.artifact_id,
        where: made_in(n, s),
        select: m.artifact_id

    known = dynamic([n], n.id in subquery(recorded))

    case scope do
      {:project, project} ->
        credits =
          from m in Membership,
            where: is_nil(m.session_id) and m.project_id == ^project.id,
            select: m.artifact_id

        dynamic(
          [n],
          n.domain == ^project.domain and
            (n.project_id == ^project.id or n.id in subquery(credits) or ^known)
        )

      {:agent, agent} ->
        credits =
          from m in Membership,
            where: is_nil(m.session_id) and m.agent_id == ^agent.id,
            select: m.artifact_id

        agent_scope(agent, dynamic([n], n.id in subquery(credits) or ^known))

      {:thread, _} ->
        known
    end
  end

  defp agent_scope(%Agent{project_id: nil}, known), do: known

  defp agent_scope(agent, known) do
    domains = from p in Project, where: p.id == ^agent.project_id, select: p.domain
    dynamic([n], n.domain in subquery(domains) and ^known)
  end

  defp sessions({:thread, {:thread, id}}), do: from(s in Session, where: s.thread_id == ^id)

  defp sessions({:thread, {:chat, id}}),
    do: from(s in Session, where: s.agent_id == ^id and is_nil(s.thread_id) and s.kind == :chat)

  defp sessions({:thread, {:worker, ref}}),
    do: from(s in Session, where: s.kind == :worker and s.ticket_ref == ^ref)

  defp sessions({:thread, {:session, id}}), do: from(s in Session, where: s.id == ^id)
  defp sessions({:agent, %Agent{id: id}}), do: from(s in Session, where: s.agent_id == ^id)
  defp sessions({:project, %Project{id: id}}), do: from(s in Session, where: s.project_id == ^id)

  defp personal_projects, do: from(p in Project, where: p.domain == :personal, select: p.id)

  defp places([]), do: %{}

  defp places(ids) do
    Repo.all(
      from m in Membership,
        join: n in Node,
        on: n.id == m.artifact_id,
        join: s in Session,
        on: s.id == m.session_id,
        where: m.artifact_id in ^ids and made_in(n, s),
        order_by: [asc: s.inserted_at, asc_nulls_first: m.turn],
        select: {m.artifact_id, %{session_id: m.session_id, turn_seq: m.turn}}
    )
    |> Map.new()
  end

  # Each row's thread: its page and the name the owner knows it by. A thread the focus
  # hides is left out, and its row stands without one.
  defp with_threads(rows, focus \\ :all) do
    ids =
      rows
      |> Enum.flat_map(&[&1[:session_id], &1[:created_session_id]])
      |> Enum.filter(&is_binary/1)
      |> Enum.uniq()

    threads =
      Repo.all(
        from s in Session,
          join: a in Agent,
          on: a.id == s.agent_id,
          left_join: t in Thread,
          on: t.id == s.thread_id,
          left_join: w in Worker,
          on: s.kind == :worker and w.ticket_ref == s.ticket_ref,
          where: s.id in ^ids and s.id in subquery(sessions_in(focus)),
          select:
            {s.id,
             %{
               kind: s.kind,
               thread_id: s.thread_id,
               ref: s.ticket_ref,
               slug: a.slug,
               project_id: s.project_id,
               agent: a.name,
               archived: not is_nil(t.archived_at) or not is_nil(a.archived_at),
               title: t.title,
               harness: s.harness,
               icon: map(a, [:kind, :slug, :icon_shape, :icon_hue]),
               worker: map(w, [:icon_shape, :icon_hue])
             }}
      )
      |> Map.new(fn {id, session} ->
        {id,
         %{
           path: thread_path(id, session),
           name: thread_name(session),
           slug: session.slug,
           project_id: session.project_id,
           archived: session.archived,
           mark: thread_mark(session),
           harness: session.harness
         }}
      end)

    Enum.map(rows, fn row ->
      Map.merge(row, %{thread: threads[row[:session_id]], origin: origin(row, threads)})
    end)
  end

  # The turn that first made it, when that is known and a later one made it again.
  defp origin(%{created_session_id: id, created_turn_seq: seq} = row, threads)
       when {id, seq} != {row.session_id, row.turn_seq} do
    if thread = threads[id], do: %{thread: thread, session_id: id, turn_seq: seq}
  end

  defp origin(_row, _threads), do: nil

  defp thread_path(id, %{kind: :helper}), do: "/chat/" <> id
  defp thread_path(_id, %{kind: :worker, ref: "" <> ref}), do: "/chat/" <> ref
  defp thread_path(_id, %{thread_id: "" <> id}), do: "/chat/" <> id
  defp thread_path(_id, %{kind: :chat, slug: slug}), do: "/chat/" <> slug
  defp thread_path(id, _session), do: "/sessions/" <> id

  defp thread_name(%{kind: :worker, ref: "" <> ref}), do: ref
  defp thread_name(%{title: "" <> title}), do: title
  defp thread_name(%{agent: agent}), do: agent

  # The mark the sidebar draws for it.
  defp thread_mark(%{kind: :worker, worker: worker}), do: Icon.stored(worker || %{}) || :template
  defp thread_mark(%{icon: agent}), do: Icon.mark_for(agent)

  @doc "Where a row's turn opens in its thread, or nil when no thread made it."
  @spec turn_path(row() | map()) :: String.t() | nil
  def turn_path(%{thread: %{path: path}, session_id: id, turn_seq: seq}) when is_integer(seq) do
    if String.contains?(path, "/sessions/"),
      do: "#{path}#t-#{seq}",
      else: "#{path}?turn=#{seq}&session=#{id}"
  end

  def turn_path(%{thread: %{path: path}}), do: path
  def turn_path(_row), do: nil

  @doc "Whether a later turn made the row's artifact again, or its host counts more than one version."
  @spec updated?(row()) :: boolean()
  def updated?(%{updated: true}), do: true
  def updated?(%{version: n}) when is_integer(n), do: n > 1
  def updated?(_row), do: false

  ## Parts shown before they were linked

  @doc """
  The widgets and charts the scope's newest sessions showed that no row in
  `rows` holds yet. It reads each session's own storage, with a few
  seconds for each, so the pane asks for it off the page.
  """
  @spec past_parts(scope(), [row()]) :: [row()]
  def past_parts(scope, rows \\ []) do
    known = scope |> linked_parts() |> Enum.into(MapSet.new(rows, & &1[:part_ref]))

    sessions =
      Repo.all(
        from s in sessions(scope),
          left_join: p in Project,
          on: p.id == s.project_id,
          where: not is_nil(s.pointer) and s.kind != :eval,
          order_by: [desc: s.inserted_at],
          limit: @past_sessions,
          select: {s, p.domain}
      )

    sessions
    |> Task.async_stream(&past_session_parts/1,
      max_concurrency: 3,
      timeout: @past_timeout,
      on_timeout: :kill_task
    )
    |> Enum.flat_map(fn
      {:ok, {:ok, parts}} -> parts
      _missed -> []
    end)
    |> Enum.reject(&MapSet.member?(known, &1.part_ref))
    |> Enum.uniq_by(& &1.part_ref)
    |> with_threads()
    |> newest()
  end

  # Those a newer version stands for have a node too.
  defp linked_parts(scope) do
    Repo.all(
      from n in scoped(scope),
        where: not is_nil(json_text(n.props, "part_ref")),
        select: json_text(n.props, "part_ref")
    )
  end

  # As `made_in/2` tells a node's: what a personal project's session showed is personal.
  defp past_session_parts({session, project_domain}) do
    domain = if project_domain == :personal, do: :personal, else: session.domain

    with {:ok, parts} <- session_parts(session),
         do:
           {:ok,
            Enum.map(parts, &Map.merge(&1, %{domain: domain, project_id: session.project_id}))}
  end

  defp session_parts(session) do
    Cache.fetch({:parts, session.id, session.last_seq}, fn ->
      with {:ok, messages} <- Harness.module(session.harness).history(session.pointer) do
        parts =
          for m <- messages,
              tool <- Map.get(m, :tools, []),
              part <- part(tool),
              do: {m, tool, part}

        {:ok, if(parts == [], do: [], else: part_rows(parts, session))}
      end
    end)
  end

  defp part(%{name: name, call_id: id} = tool) do
    if String.ends_with?(name, ["show_part"]) do
      output = Map.get(tool, :output)
      input = Map.get(tool, :input) || %{}
      result = name |> Activity.call(input) |> Activity.result(input, output, :completed)

      Capture.from_call(%{name: name, call_id: id}, %{result: result}, %{
        input: input,
        output: output
      })
    else
      []
    end
  end

  defp part_rows(parts, session) do
    turns =
      Repo.all(
        from t in Turn,
          where: t.session_id == ^session.id and not is_nil(t.started_at),
          order_by: [desc: t.started_at],
          select: {t.seq, t.started_at}
      )

    for {message, tool, part} <- parts do
      at = time(tool[:ended_at]) || time(message[:at]) || session.inserted_at

      Map.merge(part, %{
        key: "p-" <> part.call_id,
        name: part[:title] || label(part.provider),
        session_id: session.id,
        at: at,
        turn_seq:
          Enum.find_value(turns, fn {seq, started} ->
            DateTime.compare(started, at) != :gt && seq
          end)
      })
    end
  end

  defp time(%DateTime{} = at), do: at

  defp time("" <> text) do
    case DateTime.from_iso8601(text) do
      {:ok, at, _offset} -> at
      _ -> nil
    end
  end

  defp time(_none), do: nil

  ## Search

  @doc """
  The rows every word of `query` finds in their title, place, summary,
  kind or thread, of one provider filter (`filters/0`).
  """
  @spec filter([row()], String.t(), String.t()) :: [row()]
  def filter(rows, query, filter \\ "all") do
    words = query |> String.downcase() |> String.split()
    {_value, _label, providers} = List.keyfind(@filters, filter, 0, hd(@filters))

    Enum.filter(rows, fn row ->
      (providers == nil or row.provider in providers) and
        (words == [] or
           (
             text = haystack(row)
             Enum.all?(words, &String.contains?(text, &1))
           ))
    end)
  end

  defp haystack(row) do
    [row.name, row[:url], row[:path], row[:summary], label(row.provider), row[:thread][:name]]
    |> Enum.filter(&is_binary/1)
    |> Enum.join("\n")
    |> String.downcase()
  end

  ## Previews

  @doc """
  What a row shows in the pane: `{:ok, preview}`, or `{:error, words}` for
  the owner.

    * `%{kind: :part, entry: entry}`: a widget or chart, as the thread's
      own entry, its content read through `stored_call`, a function of the
      session and the call id, or a widget's from its file once the program
      emptied that call;
    * `%{kind: :html | :markdown, source: text}`: an Exoterm page, or a file
      on this machine that can hold no credentials (`Ontic.Parts.Source`),
      with `:version` when Exoterm named one and `local?: true` for the
      file beside a page published elsewhere;
    * `%{kind: :image, src: path, width: w, height: h}`: a raster image on
      this machine (PNG, JPEG, GIF or WebP), validated through
      `Ontic.Parts.Source` and `Ontic.Attachments.inspect_image/1` and
      served by `GET /files/artifacts/:id`;
    * `%{kind: :none}`: nothing to draw, so the facts stand alone.
  """
  @spec preview(row(), (Session.t(), String.t() -> map() | nil)) ::
          {:ok, map()} | {:error, String.t()}
  def preview(
        %{provider: provider, part_ref: ref, call_id: call_id, session_id: id} = row,
        stored_call
      )
      when provider in ["widget", "chart"] do
    source =
      with %{"path" => path, "sha256" => sha} <- row[:source], do: %{path: path, sha256: sha}

    with %Session{} = session <- Repo.get(Session, id) |> Unpacked.file() do
      case call(session, call_id, stored_call) do
        %{input: %{} = input} when input != %{} ->
          {:ok, %{kind: :part, entry: %{ref: %{id: ref, source: source}, input: input}}}

        _emptied ->
          emptied(row, source, KeptInputs.read(id, call_id), Harness.label(session.harness))
      end
    else
      nil -> {:error, "Ontic no longer has the session that drew this."}
    end
  end

  def preview(%{provider: "exoterm", external_id: id} = row, _stored_call) do
    # One published through the CLI names no version, so its time tells two publishes apart.
    case Exoterm.read(id, row[:version] || row[:at]) do
      {:ok, page} ->
        sized(page.source, fn ->
          {:ok,
           %{kind: String.to_existing_atom(page.type), source: page.source, version: page.version}}
        end)

      {:error, words} ->
        {:error, words}
    end
  end

  def preview(%{provider: provider, path: "/" <> _ = path} = row, _stored_call) do
    hosted? = provider in Capture.hosted()

    case file(path, artifact_id(row)) do
      {:ok, %{kind: :none} = preview} -> {:ok, preview}
      {:ok, preview} -> {:ok, Map.put(preview, :local?, hosted?)}
      # The page lives on at its host, so its missing file is no failure.
      {:error, _words} when hosted? -> {:ok, %{kind: :none}}
      other -> other
    end
  end

  def preview(_row, _stored_call), do: {:ok, %{kind: :none}}

  # Antigravity empties the older calls of a long conversation. Ontic keeps what they
  # held (`KeptInputs`). Of a widget from before it did, the file it was drawn from is often
  # still there, and its SHA-256 tells whether it changed since. A chart's file holds its rows
  # alone, so it does not say how to draw them.
  defp emptied(%{provider: "widget", part_ref: ref} = row, %{path: path} = source, kept, program) do
    title = row[:title] || row[:name] || "Widget"
    input = kept || %{"kind" => "html", "spec" => %{"title" => title, "path" => path}}

    case Ontic.Parts.validate(input, Map.to_list(source)) do
      {:ok, part} ->
        # The call said whether it wears Ontic's look. Its use of the look's colors says so too.
        themed? =
          if kept, do: part.inherit_theme, else: part.html =~ ~r/var\(\s*--o-(?!safe-)/

        input = put_in(input, ["spec", "inherit_theme"], themed?)
        part = %{part | inherit_theme: themed?}

        {:ok,
         %{
           kind: :part,
           entry: %{ref: %{id: ref, source: source}, input: input, validation: {:ok, part}}
         }}

      {:error, %{code: "secret_path"}} ->
        {:error, "This file may hold credentials, so it stays closed."}

      {:error, %{code: "too_large"}} ->
        {:error, "This file is too large to show here."}

      {:error, %{code: "invalid_html"}} ->
        {:error, "#{path} no longer holds a page, so it can't be shown here."}

      {:error, _gone} ->
        {:error,
         "#{program} no longer keeps what this was drawn from, and its file can't be read: #{path}"}
    end
  end

  defp emptied(_row, _source, nil, program),
    do: {:error, "#{program} no longer keeps what this was drawn from."}

  defp emptied(%{part_ref: ref}, source, kept, _program),
    do: {:ok, %{kind: :part, entry: %{ref: %{id: ref, source: source}, input: kept}}}

  @doc """
  The widget or chart the thread of `session` showed as `ref`: its input and the options
  `Ontic.Parts.validate/2` takes, or why there is none, in words. One shown in the turn that
  still runs is read from the program's own record.
  """
  @spec shown_part(map(), String.t()) :: {:ok, map(), keyword()} | {:error, String.t()}
  def shown_part(session, ref) do
    scope = {:thread, thread_key(session)}
    named = &Enum.find(&1, fn row -> row[:part_ref] == ref end)
    rows = list(scope)

    with %{} = row <- named.(rows) || named.(past_parts(scope, rows)),
         {:ok, %{kind: :part, entry: %{ref: %{source: source}, input: input}}} <-
           preview(row, &OnticWeb.ThreadLive.Thread.stored_call/2) do
      {:ok, input, [path: source && source.path, sha256: source && source.sha256]}
    else
      nil -> {:error, "this thread showed no such part."}
      {:error, words} -> {:error, words}
    end
  end

  defp thread_key(%{thread_id: "" <> id}), do: {:thread, id}
  defp thread_key(%{kind: :worker, ticket_ref: "" <> ref}), do: {:worker, ref}
  defp thread_key(%{kind: :chat, agent_id: "" <> id}), do: {:chat, id}
  defp thread_key(%{id: id}), do: {:session, id}

  @doc """
  The validated raster image bytes and MIME type for an active, non-held
  artifact node id (`GET /files/artifacts/:id`). Any unknown, retired,
  held, non-artifact, missing, secret, invalid or oversized file returns
  `{:error, :not_found}`.
  """
  @spec read_image(String.t()) ::
          {:ok,
           %{
             bytes: binary(),
             mime: String.t(),
             width: pos_integer(),
             height: pos_integer(),
             sha256: String.t()
           }}
          | {:error, :not_found}
  def read_image(id) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         %Node{props: %{"path" => "/" <> _ = path}} <- standing(uuid),
         {:ok, image} <- read_image_file(path) do
      {:ok, image}
    else
      _other -> {:error, :not_found}
    end
  end

  @doc "The artifact node `uuid` while it stands: not put away, and no hold's receipt."
  @spec standing(Ecto.UUID.t()) :: Node.t() | nil
  def standing(uuid), do: Repo.one(from n in active(), where: n.id == ^uuid)

  defp artifact_id(%{id: "" <> id}), do: valid_uuid(id)
  defp artifact_id(%{key: "n-" <> id}), do: valid_uuid(id)
  defp artifact_id(_row), do: nil

  defp valid_uuid(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> uuid
      :error -> nil
    end
  end

  defp image_href(id, sha256), do: "/files/artifacts/#{id}?v=#{String.slice(sha256, 0, 12)}"

  @doc "The call `call_id` of `session` with all it was asked, live or as its harness stored it, or nil."
  @spec call(Session.t(), String.t(), (Session.t(), String.t() -> map() | nil)) :: map() | nil
  def call(session, call_id, stored_call),
    do: live_call(session, call_id) || stored_call.(session, call_id)

  # A live session still holds the call; one that cut its content does not
  # hold all of it.
  defp live_call(session, call_id) do
    case Ontic.Runtime.Session.call_detail(session.id, call_id) do
      %{input: input} = call -> if(cut?(input), do: nil, else: call)
      _none -> nil
    end
  end

  # The call cache keeps 64 KB of each text.
  @doc "Whether `input`, a part's call out of the live session, lost the end of its HTML there."
  @spec cut?(map()) :: boolean()
  def cut?(%{"spec" => %{"html" => "" <> html}}), do: byte_size(html) >= 64 * 1024 - 4
  def cut?(_input), do: false

  @doc "Whether the file at `path` is one of those that open here: a page, a note or a picture."
  @spec opens?(Path.t()) :: boolean()
  def opens?(path), do: path |> Path.extname() |> String.downcase() |> file_spec() != nil

  defp file(path, node_id) do
    ext = String.downcase(Path.extname(path))

    case file_spec(ext) do
      nil ->
        {:ok, %{kind: :none}}

      {:image, _spec} when is_nil(node_id) ->
        {:ok, %{kind: :none}}

      {:image, _spec} ->
        with {:ok, %{width: width, height: height, sha256: sha256}} <- read_image_file(path) do
          {:ok, %{kind: :image, src: image_href(node_id, sha256), width: width, height: height}}
        end

      {kind, spec} ->
        with {:ok, bytes, _source} <- read_source(path, ext, spec) do
          text(bytes, kind)
        end
    end
  end

  defp read_image_file(path) do
    ext = String.downcase(Path.extname(path))

    case file_spec(ext) do
      {:image, spec} ->
        with {:ok, bytes, %{sha256: sha256}} <- read_source(path, ext, spec),
             {:ok, %{mime: mime, width: width, height: height}} <- validate_image(bytes, ext) do
          {:ok, %{bytes: bytes, mime: mime, width: width, height: height, sha256: sha256}}
        end

      _other ->
        {:error, "This file is not a supported image, so it can't be shown here."}
    end
  end

  defp read_source(path, ext, spec) do
    Unpacked.at(path)

    case Ontic.Parts.Source.read(path, [],
           exts: [ext],
           kind: spec.kind,
           max: spec.max,
           field: "/path",
           too_large: spec.too_large
         ) do
      {:ok, bytes, source} ->
        {:ok, bytes, source}

      {:error, %{code: "secret_path"}} ->
        {:error, "This file may hold credentials, so it stays closed."}

      {:error, %{code: "too_large", message: words}} ->
        {:error, words}

      {:error, _gone} ->
        {:error, "This file is no longer where the agent wrote it."}
    end
  end

  defp file_spec(ext) when ext in [".html", ".htm"],
    do:
      {:html,
       %{kind: "a page", max: @max_bytes, too_large: "This file is too large to show here."}}

  defp file_spec(ext) when ext in [".md", ".markdown"],
    do:
      {:markdown,
       %{kind: "a page", max: @max_bytes, too_large: "This file is too large to show here."}}

  defp file_spec(ext) when ext in @image_exts,
    do:
      {:image,
       %{
         kind: "an image",
         max: Attachments.max_bytes(),
         too_large: "This image is too large to show here."
       }}

  defp file_spec(_other), do: nil

  defp text(text, kind) do
    if String.valid?(text) and not String.contains?(text, <<0>>),
      do: {:ok, %{kind: kind, source: text}},
      else: {:error, "This file is not text, so it can't be shown here."}
  end

  defp validate_image(bytes, ext) do
    expected = Map.fetch!(@image_formats, ext)

    case Attachments.inspect_image(bytes) do
      {:ok, ^expected, width, height} when is_map_key(@image_mimes, expected) ->
        if complete_image?(expected, bytes) do
          {:ok, %{mime: Map.fetch!(@image_mimes, expected), width: width, height: height}}
        else
          {:error, "This file is not a supported image, so it can't be shown here."}
        end

      {:error, :dimensions} ->
        {:error, "This image is too wide or tall to show here."}

      _other ->
        {:error, "This file is not a supported image, so it can't be shown here."}
    end
  end

  defp complete_image?("png", <<137, "PNG\r\n", 26, 10, rest::binary>>),
    do: png_chunks(rest, false)

  defp complete_image?("jpg", <<0xFF, 0xD8, rest::binary>>),
    do: jpeg_segments(rest, false, false)

  defp complete_image?(
         "gif",
         <<"GIF", ver::binary-size(3), _w::little-16, _h::little-16, packed, _bg, _aspect,
           rest::binary>>
       )
       when ver in ["87a", "89a"] do
    case gif_skip_table(rest, packed) do
      {:ok, rest} -> gif_blocks(rest, false)
      :error -> false
    end
  end

  defp complete_image?("webp", <<"RIFF", size::little-32, "WEBP", rest::binary>>)
       when size == byte_size(rest) + 4,
       do: webp_chunks(rest, false, true)

  defp complete_image?(_format, _bytes), do: false

  defp png_chunks(<<0::32, "IEND", crc::32>>, true),
    do: :erlang.crc32("IEND") == crc

  defp png_chunks(
         <<len::32, type::binary-size(4), data::binary-size(len), crc::32, rest::binary>>,
         has_idat?
       )
       when type != "IEND" do
    if :erlang.crc32([type, data]) == crc do
      png_chunks(rest, has_idat? or (type == "IDAT" and len > 0))
    else
      false
    end
  end

  defp png_chunks(_other, _has_idat?), do: false

  defp jpeg_segments(<<0xFF, rest::binary>>, sof?, sos?),
    do: jpeg_marker(rest, sof?, sos?)

  defp jpeg_segments(_other, _sof?, _sos?), do: false

  defp jpeg_marker(<<0xFF, rest::binary>>, sof?, sos?),
    do: jpeg_marker(rest, sof?, sos?)

  defp jpeg_marker(<<marker, rest::binary>>, sof?, sos?),
    do: jpeg_marker_body(marker, rest, sof?, sos?)

  defp jpeg_marker(<<>>, _sof?, _sos?), do: false

  # Accept trailing MPF/HDR gain-map bytes after the primary image's EOI once SOF and SOS ran.
  defp jpeg_marker_body(0xD9, _trailing, sof?, sos?), do: sof? and sos?

  defp jpeg_marker_body(marker, rest, sof?, sos?)
       when marker in 0xD0..0xD7 or marker == 0x01,
       do: jpeg_segments(rest, sof?, sos?)

  # Require a valid SOS header (1..4 distinct component selectors, length == 6 + 2 * ns)
  # and at least 1 byte of scan data (ITU-T T.81 §B.2.3).
  defp jpeg_marker_body(
         0xDA,
         <<size::16, ns, comps::binary-size(2 * ns), _spectral::binary-size(3), rest::binary>>,
         sof?,
         _sos?
       )
       when ns in 1..4 and size == 6 + 2 * ns do
    if jpeg_distinct_selectors?(comps), do: jpeg_scan(rest, sof?, false), else: false
  end

  defp jpeg_marker_body(
         marker,
         <<size::16, _payload::binary-size(size - 2), rest::binary>>,
         sof?,
         sos?
       )
       when marker not in [0x00, 0xD8, 0xD9, 0xDA] and size >= 2 do
    jpeg_segments(rest, sof? or marker in @jpeg_sof, sos?)
  end

  defp jpeg_marker_body(_marker, _rest, _sof?, _sos?), do: false

  defp jpeg_distinct_selectors?(comps) do
    selectors = for <<cs, _tables <- comps>>, do: cs
    length(selectors) == length(Enum.uniq(selectors))
  end

  defp jpeg_scan(rest, sof?, scan_data?) do
    case :binary.match(rest, <<0xFF>>) do
      {at, 1} ->
        after_ff = binary_part(rest, at + 1, byte_size(rest) - at - 1)
        jpeg_after_ff(after_ff, sof?, scan_data? or at > 0)

      :nomatch ->
        false
    end
  end

  defp jpeg_after_ff(<<0x00, rest::binary>>, sof?, _scan_data?),
    do: jpeg_scan(rest, sof?, true)

  defp jpeg_after_ff(<<0xFF, rest::binary>>, sof?, scan_data?),
    do: jpeg_after_ff(rest, sof?, scan_data?)

  defp jpeg_after_ff(<<marker, rest::binary>>, sof?, scan_data?) when marker in 0xD0..0xD7,
    do: jpeg_scan(rest, sof?, scan_data?)

  defp jpeg_after_ff(<<marker, rest::binary>>, sof?, true),
    do: jpeg_marker_body(marker, rest, sof?, true)

  defp jpeg_after_ff(_other, _sof?, _scan_data?), do: false

  defp gif_skip_table(rest, packed) do
    if Bitwise.band(packed, 0x80) != 0 do
      size = 3 * Bitwise.bsl(1, Bitwise.band(packed, 0x07) + 1)

      if byte_size(rest) >= size,
        do: {:ok, binary_part(rest, size, byte_size(rest) - size)},
        else: :error
    else
      {:ok, rest}
    end
  end

  defp gif_blocks(<<0x3B>>, has_frame?), do: has_frame?

  defp gif_blocks(
         <<0x2C, _left::little-16, _top::little-16, w::little-16, h::little-16, packed,
           rest::binary>>,
         _has_frame?
       )
       when w > 0 and h > 0 do
    with {:ok, rest} <- gif_skip_table(rest, packed),
         <<lzw_min, sub::binary>> when lzw_min in 2..12 <- rest,
         {:ok, next} <- gif_sub_blocks(sub, false) do
      gif_blocks(next, true)
    else
      _other -> false
    end
  end

  defp gif_blocks(<<0x21, _label, sub::binary>>, has_frame?) do
    case gif_sub_blocks(sub, true) do
      {:ok, next} -> gif_blocks(next, has_frame?)
      :error -> false
    end
  end

  defp gif_blocks(_other, _has_frame?), do: false

  defp gif_sub_blocks(<<0, rest::binary>>, allow_empty?) do
    if allow_empty?, do: {:ok, rest}, else: :error
  end

  defp gif_sub_blocks(<<len, _data::binary-size(len), rest::binary>>, _allow_empty?) when len > 0,
    do: gif_sub_blocks(rest, true)

  defp gif_sub_blocks(_other, _allow_empty?), do: :error

  defp webp_chunks(<<>>, has_image?, _allow_anmf?), do: has_image?

  defp webp_chunks(
         <<fourcc::binary-size(4), len::little-32, payload::binary-size(len), rest::binary>>,
         has_image?,
         allow_anmf?
       ) do
    with {:ok, next} <- webp_pad(rest, len),
         {:ok, chunk_has_image?} <- webp_chunk(fourcc, payload, allow_anmf?) do
      webp_chunks(next, has_image? or chunk_has_image?, allow_anmf?)
    else
      :error -> false
    end
  end

  defp webp_chunks(_other, _has_image?, _allow_anmf?), do: false

  defp webp_pad(rest, len) when rem(len, 2) == 0, do: {:ok, rest}
  defp webp_pad(<<_pad, rest::binary>>, _len), do: {:ok, rest}
  defp webp_pad(<<>>, _len), do: :error

  defp webp_chunk(
         "VP8 ",
         <<_tag::24, 0x9D, 0x01, 0x2A, _w::little-16, _h::little-16, data::binary>>,
         _allow_anmf?
       )
       when byte_size(data) > 0,
       do: {:ok, true}

  defp webp_chunk("VP8 ", _bad, _allow_anmf?), do: :error

  defp webp_chunk("VP8L", <<0x2F, _header::32, data::binary>>, _allow_anmf?)
       when byte_size(data) > 0,
       do: {:ok, true}

  defp webp_chunk("VP8L", _bad, _allow_anmf?), do: :error

  defp webp_chunk("ANMF", <<_frame_header::binary-size(16), sub::binary>>, true) do
    if webp_chunks(sub, false, false), do: {:ok, true}, else: :error
  end

  defp webp_chunk("ANMF", _bad, _allow_anmf?), do: :error
  defp webp_chunk(_fourcc, _payload, _allow_anmf?), do: {:ok, false}

  defp sized(source, fun) do
    if byte_size(source) <= @max_bytes,
      do: fun.(),
      else: {:error, "This page is too large to show here. Open it instead."}
  end
end
